///|
/// The resource limits for opening and reading a database.
/// The read budget applies to each cursor and excludes the fixed header.
pub(all) struct ReadLimits {
  max_file_bytes : UInt64
  max_key_bytes : Int32
  max_value_bytes : Int32
  max_probes : UInt32
  max_matches : UInt32
  max_read_bytes : UInt64
}

///|
/// Limits a key to 16 MiB, a value to 64 MiB, and cursor reads to 512 MiB.
pub fn ReadLimits::default() -> ReadLimits {
  {
    max_file_bytes: max_file_size,
    max_key_bytes: 16777216,
    max_value_bytes: 67108864,
    max_probes: 1048576U,
    max_matches: 1048576U,
    max_read_bytes: 536870912UL,
  }
}

///|
priv struct Bucket {
  offset : UInt64
  slots : UInt32
}

///|
/// A reader tied to an opened byte snapshot and its validated header.
struct Reader {
  source : &ReadAt
  buckets : FixedArray[Bucket]
  data_end : UInt64
  limits : ReadLimits
}

///|
/// Opens a database with one 2,048-byte read. Records are checked on access.
pub fn Reader::open(
  source : &ReadAt,
  limits~ : ReadLimits = ReadLimits::default(),
) -> Reader raise CdbError {
  if limits.max_key_bytes < 0 || limits.max_value_bytes < 0 {
    raise InvalidState("negative key or value limit")
  }
  let size = source.size()
  if size > max_file_size.min(limits.max_file_bytes) {
    raise LimitExceeded("file bytes")
  }
  let data_start = header_size.to_uint64()
  if size < data_start {
    raise InvalidData("truncated header")
  }
  let header = read_exact(source, 0UL, header_size)
  let intervals : Array[(UInt64, UInt64, Int32)] = []
  let buckets = FixedArray::makei(bucket_count, number => {
    let (position, slots) = decode_pair(header, offset=number * pair_size)
    let offset = position.to_uint64()
    if slots != 0U {
      let bytes = slots.to_uint64() * pair_size.to_uint64()
      guard offset >= data_start && range_end(offset, bytes, size) is Some(end) else {
        raise InvalidData("table outside file at bucket \{number}")
      }
      intervals.push((offset, end, number))
    }
    { offset, slots, }
  })
  intervals.sort_by_key(interval => interval.0)
  let first_table = if intervals.is_empty() { size } else { intervals[0].0 }
  // DJB and TinyCDB put the data end in the first offset even for an empty
  // bucket. A layout with zeroed empty offsets can use the first actual table.
  let data_end = if buckets[0].offset == 0UL {
    first_table
  } else {
    buckets[0].offset
  }
  if data_end < data_start || data_end > first_table {
    raise InvalidData("invalid end of record area in bucket 0")
  }
  let mut last_end = data_end
  for interval in intervals {
    let (offset, end, number) = interval
    if offset < last_end {
      raise InvalidData("overlapping table at bucket \{number}")
    }
    last_end = end
  }
  for number, bucket in buckets {
    if bucket.slots == 0U &&
      bucket.offset != 0UL &&
      (bucket.offset < data_end || bucket.offset > size) {
      raise InvalidData("invalid empty table offset at bucket \{number}")
    }
  }
  { source, buckets, data_end, limits, }
}

///|
/// Opens an in-memory database with the same checks as a file source.
pub fn Reader::from_bytes(
  bytes : Bytes,
  limits~ : ReadLimits = ReadLimits::default(),
) -> Reader raise CdbError {
  Reader::open(MemorySource::new(bytes), limits~)
}

///|
priv struct ReadBudget {
  limit : UInt64
  mut used : UInt64
}

///|
fn ReadBudget::read(
  self : ReadBudget,
  source : &ReadAt,
  offset : UInt64,
  length : Int32,
) -> Bytes raise CdbError {
  guard range_end(self.used, length.to_uint64(), self.limit) is Some(total) else {
    raise LimitExceeded("cursor read bytes at offset \{offset}")
  }
  self.used = total
  if length <= transfer_size {
    return read_exact(source, offset, length)
  }
  let mut chunk = b""
  Bytes::makei(length, index => {
    let in_chunk = index % transfer_size
    if in_chunk == 0 {
      let count = transfer_size.min(length - index)
      chunk = read_exact(source, offset + index.to_uint64(), count)
    }
    chunk[in_chunk]
  })
}

///|
priv struct RecordBounds {
  key_offset : UInt64
  key_length : UInt32
  value_offset : UInt64
  value_length : UInt32
  end : UInt64
}

///|
fn Reader::record_header_end(
  self : Reader,
  position : UInt64,
) -> UInt64 raise CdbError {
  guard position >= header_size.to_uint64() &&
    range_end(position, pair_size.to_uint64(), self.data_end) is Some(end) else {
    raise InvalidData("record header outside record area at offset \{position}")
  }
  end
}

///|
fn Reader::record_bounds(
  self : Reader,
  budget : ReadBudget,
  position : UInt64,
  key_offset : UInt64,
) -> RecordBounds raise CdbError {
  let (key_length, value_length) = decode_pair(
    budget.read(self.source, position, pair_size),
  )
  guard range_end(key_offset, key_length.to_uint64(), self.data_end)
    is Some(value_offset) &&
    range_end(value_offset, value_length.to_uint64(), self.data_end)
    is Some(end) else {
    raise InvalidData("record extends past data area at offset \{position}")
  }
  { key_offset, key_length, value_offset, value_length, end, }
}

///|
fn Reader::key_matches(
  self : Reader,
  budget : ReadBudget,
  record : RecordBounds,
  key : BytesView,
) -> Bool raise CdbError {
  if record.key_length != key.length().reinterpret_as_uint() {
    return false
  }
  let mut start = 0
  while start < key.length() {
    let count = transfer_size.min(key.length() - start)
    let actual = budget.read(
      self.source,
      record.key_offset + start.to_uint64(),
      count,
    )
    if actual[:] != key[start:start + count] {
      return false
    }
    start += count
  }
  true
}

///|
/// A fallible cursor over the values for one byte key, in probe order.
struct Matches {
  reader : Reader
  key : BytesView
  hash : UInt32
  bucket : Bucket
  budget : ReadBudget
  mut slot : UInt32
  mut visited : UInt32
  mut returned : UInt32
  mut done : Bool
}

///|
/// Finds the first matching value, or returns None for a missing key.
pub fn Reader::get(self : Reader, key : BytesView) -> Bytes? raise CdbError {
  self.get_all(key).next()
}

///|
/// Starts a bounded traversal without reading any slots yet.
pub fn Reader::get_all(
  self : Reader,
  key : BytesView,
) -> Matches raise CdbError {
  if key.length() > self.limits.max_key_bytes {
    raise LimitExceeded("lookup key bytes")
  }
  let hash = hash_key(key)
  let bucket = self.buckets[(hash & 255U).reinterpret_as_int()]
  let slot = if bucket.slots == 0U { 0U } else { (hash >> 8) % bucket.slots }
  {
    reader: self,
    key,
    hash,
    bucket,
    budget: { limit: self.limits.max_read_bytes, used: 0UL, },
    slot,
    visited: 0U,
    returned: 0U,
    done: false,
  }
}

///|
/// Returns the number of slots read so far, including an empty terminating slot.
pub fn Matches::probes(self : Matches) -> UInt32 {
  self.visited
}

///|
/// Returns one matching value. An error exhausts this cursor.
pub fn Matches::next(self : Matches) -> Bytes? raise CdbError {
  if self.done {
    return None
  }
  errdefer {
    self.done = true
  }
  self.advance()
}

///|
fn Matches::advance(self : Matches) -> Bytes? raise CdbError {
  let reader = self.reader
  let bucket = self.bucket
  while self.visited < bucket.slots {
    if self.visited == reader.limits.max_probes {
      raise LimitExceeded("lookup probes")
    }
    let offset = bucket.offset + self.slot.to_uint64() * pair_size.to_uint64()
    let (hash, position) = decode_pair(
      self.budget.read(reader.source, offset, pair_size),
    )
    self.visited += 1U
    self.slot = (self.slot + 1U) % bucket.slots
    if position == 0U {
      break
    }
    let position = position.to_uint64()
    let key_offset = reader.record_header_end(position)
    if hash == self.hash {
      let record = reader.record_bounds(self.budget, position, key_offset)
      if reader.key_matches(self.budget, record, self.key) {
        if self.returned == reader.limits.max_matches {
          raise LimitExceeded("matching values")
        }
        if record.value_length >
          reader.limits.max_value_bytes.reinterpret_as_uint() {
          raise LimitExceeded("value bytes at offset \{record.value_offset}")
        }
        let value = self.budget.read(
          reader.source,
          record.value_offset,
          record.value_length.reinterpret_as_int(),
        )
        self.returned += 1U
        return Some(value)
      }
    }
  }
  self.done = true
  None
}
