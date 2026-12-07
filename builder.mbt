///|
/// Resource limits for a build. Index bytes are the logical size of the
/// retained hash/offset pairs plus the largest temporary bucket table.
pub(all) struct BuildLimits {
  max_file_bytes : UInt64
  max_key_bytes : Int32
  max_value_bytes : Int32
  max_records : Int32
  max_index_bytes : UInt64
  max_index_probes : UInt64
}

///|
/// Uses the reader's default key and value limits, with a 64 MiB index budget.
pub fn BuildLimits::default() -> BuildLimits {
  let read = ReadLimits::default()
  {
    max_file_bytes: max_file_size,
    max_key_bytes: read.max_key_bytes,
    max_value_bytes: read.max_value_bytes,
    max_records: 2000000,
    max_index_bytes: 67108864UL,
    max_index_probes: 67108864UL,
  }
}

///|
/// Statistics for a successfully completed CDB file.
pub(all) struct BuildStats {
  records : Int32
  bytes : UInt64
  slots : UInt64
  buckets : Int32
  max_bucket_slots : Int32
}

///|
priv struct IndexItem {
  hash : UInt32
  position : UInt32
}

///|
/// A single-use builder that writes record bytes as they arrive.
struct Builder {
  output : &WriteAt
  limits : BuildLimits
  index : FixedArray[Array[IndexItem]]
  mut offset : UInt64
  mut count : Int32
  mut largest_bucket : Int32
  mut index_probes : UInt64
  mut active : Bool
}

///|
/// Reserves a header on an empty, exclusively owned output.
pub fn Builder::new(
  output : &WriteAt,
  limits~ : BuildLimits = BuildLimits::default(),
) -> Builder raise CdbError {
  if limits.max_key_bytes < 0 ||
    limits.max_value_bytes < 0 ||
    limits.max_records < 0 {
    raise InvalidState("negative build limit")
  }
  if limits.max_file_bytes < header_size.to_uint64() {
    raise LimitExceeded("file bytes for CDB header")
  }
  if output.size() != 0UL {
    raise InvalidState("builder output must be empty")
  }
  output.write_at(0UL, Bytes::make(header_size, b'\x00')[:])
  {
    output,
    limits,
    index: FixedArray::makei(bucket_count, _ => []),
    offset: header_size.to_uint64(),
    count: 0,
    largest_bucket: 0,
    index_probes: 0UL,
    active: true,
  }
}

///|
/// Appends a record, retaining only the hash and record offset for indexing.
/// An I/O failure closes the builder and invalidates its unfinished output.
pub fn Builder::add(
  self : Builder,
  key : BytesView,
  value : BytesView,
) -> Unit raise CdbError {
  self.require_active()
  let limits = self.limits
  let key_size = key.length()
  let value_size = value.length()
  if key_size > limits.max_key_bytes {
    raise LimitExceeded("build key bytes")
  }
  if value_size > limits.max_value_bytes {
    raise LimitExceeded("build value bytes")
  }
  if self.count == limits.max_records {
    raise LimitExceeded("build records")
  }
  let file_limit = max_file_size.min(limits.max_file_bytes)
  let key_offset = self.offset + pair_size.to_uint64()
  let value_offset = key_offset + key_size.to_uint64()
  let record_bytes = pair_size.to_uint64() +
    key_size.to_uint64() +
    value_size.to_uint64()
  let next_count = self.count + 1
  let table_bytes = next_count.to_uint64() * 16UL
  guard range_end(self.offset, record_bytes, file_limit) is Some(next_offset) &&
    range_end(next_offset, table_bytes, file_limit) is Some(_) else {
    raise LimitExceeded("file bytes including index")
  }
  let hash = hash_key(key)
  let entries = self.index[(hash & 255U).reinterpret_as_int()]
  let largest = self.largest_bucket.max(entries.length() + 1)
  let logical_index_bytes = next_count.to_uint64() * 8UL +
    largest.to_uint64() * 16UL
  if logical_index_bytes > limits.max_index_bytes {
    raise LimitExceeded("logical index bytes")
  }
  let position = checked_u32(self.offset)
  let header = encode_pair(
    checked_u32(key_size.to_uint64()),
    checked_u32(value_size.to_uint64()),
  )
  errdefer {
    self.active = false
  }
  self.output.write_at(self.offset, header[:])
  write_chunks(self.output, key_offset, key)
  write_chunks(self.output, value_offset, value)
  entries.push({ hash, position, })
  self.offset = next_offset
  self.count = next_count
  self.largest_bucket = largest
}

///|
fn Builder::require_active(self : Builder) -> Unit raise CdbError {
  if !self.active {
    raise InvalidState("builder is closed")
  }
}

///|
fn write_chunks(
  output : &WriteAt,
  offset : UInt64,
  bytes : BytesView,
) -> Unit raise CdbError {
  let mut start = 0
  while start < bytes.length() {
    let count = (bytes.length() - start).min(transfer_size)
    output.write_at(offset + start.to_uint64(), bytes[start:start + count])
    start += count
  }
}

///|
/// Writes all bucket tables and backfills the header. Call exactly once.
pub fn Builder::finish(self : Builder) -> BuildStats raise CdbError {
  self.require_active()
  self.active = false
  let directory = FixedArray::make(bucket_count, (0U, 0U))
  let mut buckets = 0
  for number, entries in self.index {
    let slots = checked_u32(entries.length().to_uint64() * 2UL)
    directory[number] = (checked_u32(self.offset), slots)
    if slots != 0U {
      self.write_bucket(entries, slots)
      entries.clear()
      buckets += 1
    }
  }
  let header = Bytes::makei(header_size, index => {
    let (position, slots) = directory[index / pair_size]
    let word = if index % pair_size < 4 { position } else { slots }
    u32_byte(word, index % 4)
  })
  self.output.write_at(0UL, header[:])
  {
    records: self.count,
    bytes: self.offset,
    slots: self.count.to_uint64() * 2UL,
    buckets,
    max_bucket_slots: self.largest_bucket * 2,
  }
}

///|
fn Builder::write_bucket(
  self : Builder,
  entries : Array[IndexItem],
  slots : UInt32,
) -> Unit raise CdbError {
  // The file size was preflighted before each add. Eight bytes per slot
  // guarantees a slot count below the signed array-length limit.
  let count = slots.reinterpret_as_int()
  let hashes = FixedArray::make(count, 0U)
  let positions = FixedArray::make(count, 0U)
  for entry in entries {
    let mut slot = ((entry.hash >> 8) % slots).reinterpret_as_int()
    while true {
      if self.index_probes == self.limits.max_index_probes {
        raise LimitExceeded("index probes")
      }
      self.index_probes += 1UL
      if positions[slot] == 0U {
        break
      }
      slot = (slot + 1) % count
    }
    hashes[slot] = entry.hash
    positions[slot] = entry.position
  }
  let mut start = 0
  while start < count {
    let slots_to_write = (count - start).min(transfer_size / pair_size)
    let bytes = Bytes::makei(slots_to_write * pair_size, index => {
      let slot = start + index / pair_size
      let word = if index % pair_size < 4 {
        hashes[slot]
      } else {
        positions[slot]
      }
      u32_byte(word, index % 4)
    })
    self.output.write_at(self.offset, bytes[:])
    self.offset += bytes.length().to_uint64()
    start += slots_to_write
  }
}

///|
/// Builds a database from an iterator of records on a fresh output.
pub fn build(
  records : Iter[Record],
  output : &WriteAt,
  limits~ : BuildLimits = BuildLimits::default(),
) -> BuildStats raise CdbError {
  let builder = Builder::new(output, limits~)
  for record in records {
    builder.add(record.key[:], record.value[:])
  }
  builder.finish()
}

///|
/// Builds an in-memory database subject to the memory output limit.
pub fn build_bytes(
  records : Iter[Record],
  limits~ : BuildLimits = BuildLimits::default(),
) -> Bytes raise CdbError {
  let output = MemoryOutput::new()
  ignore(build(records, output, limits~))
  output.bytes()
}
