///|
/// Per-bucket temporary storage for 8-byte (hash, position) index entries.
/// Implementations may back buckets with temporary files under an open-handle
/// budget or in-memory buffers for portable testing.
pub(open) trait SpoolStore {
  fn append_bucket(Self, Int32, BytesView) -> Unit raise CdbError
  fn read_bucket(Self, Int32, UInt64, Int32) -> Bytes raise CdbError
  fn bucket_bytes(Self, Int32) -> UInt64 raise CdbError
  fn cleanup(Self) -> Unit
}

///|
/// An in-memory SpoolStore implementation for portable tests and small builds.
struct MemorySpool {
  buckets : FixedArray[Array[Byte]]
  max_bytes : UInt64
  mut used_bytes : UInt64
  mut peak_bytes : UInt64
  mut cleaned : Bool
}

///|
/// Creates an in-memory spool store with an optional byte limit.
pub fn MemorySpool::new(max_bytes~ : UInt64 = 67108864UL) -> MemorySpool {
  {
    buckets: FixedArray::makei(bucket_count, _ => []),
    max_bytes,
    used_bytes: 0UL,
    peak_bytes: 0UL,
    cleaned: false,
  }
}

///|
/// Returns the peak temporary bytes stored in this memory spool.
pub fn MemorySpool::peak_bytes(self : MemorySpool) -> UInt64 {
  self.peak_bytes
}

///|
/// Returns whether cleanup has been invoked.
pub fn MemorySpool::is_cleaned(self : MemorySpool) -> Bool {
  self.cleaned
}

///|
pub impl SpoolStore for MemorySpool with fn append_bucket(self, bucket, bytes) {
  if bucket < 0 || bucket >= bucket_count {
    raise InvalidState("invalid spool bucket \{bucket}")
  }
  guard range_end(self.used_bytes, bytes.length().to_uint64(), self.max_bytes)
    is Some(next_used) else {
    raise LimitExceeded("spool bytes at bucket \{bucket}")
  }
  let target = self.buckets[bucket]
  for byte in bytes {
    target.push(byte)
  }
  self.used_bytes = next_used
  if next_used > self.peak_bytes {
    self.peak_bytes = next_used
  }
}

///|
pub impl SpoolStore for MemorySpool with fn read_bucket(
  self,
  bucket,
  offset,
  length,
) {
  if bucket < 0 || bucket >= bucket_count {
    raise InvalidState("invalid spool bucket \{bucket}")
  }
  if length < 0 {
    raise Io("negative spool read length")
  }
  let data = self.buckets[bucket]
  let total = data.length()
  if offset >= total.to_uint64() {
    return b""
  }
  let start = offset.to_int()
  let count = length.min(total - start)
  Bytes::makei(count, i => data[start + i])
}

///|
pub impl SpoolStore for MemorySpool with fn bucket_bytes(self, bucket) {
  if bucket < 0 || bucket >= bucket_count {
    raise InvalidState("invalid spool bucket \{bucket}")
  }
  self.buckets[bucket].length().to_uint64()
}

///|
pub impl SpoolStore for MemorySpool with fn cleanup(self) {
  for bucket in self.buckets {
    bucket.clear()
  }
  self.used_bytes = 0UL
  self.cleaned = true
}

///|
pub extend MemorySpool with SpoolStore::{
  append_bucket,
  read_bucket,
  bucket_bytes,
  cleanup,
}

///|
/// Resource limits for a bounded, bucket-spooled CDB32 build.
pub(all) struct SpoolBuildLimits {
  max_file_bytes : UInt64
  max_key_bytes : Int32
  max_value_bytes : Int32
  max_records : Int32
  max_index_bytes : UInt64
  max_spool_bytes : UInt64
  max_index_probes : UInt64
}

///|
/// Default limits for bounded large-table builds: 4 MiB working index memory
/// and 128 MiB temporary spool space.
pub fn SpoolBuildLimits::default() -> SpoolBuildLimits {
  let read = ReadLimits::default()
  {
    max_file_bytes: max_file_size,
    max_key_bytes: read.max_key_bytes,
    max_value_bytes: read.max_value_bytes,
    max_records: 16000000,
    max_index_bytes: 4194304UL,
    max_spool_bytes: 134217728UL,
    max_index_probes: 268435456UL,
  }
}

///|
/// Statistics for a completed spooled CDB32 build.
pub(all) struct SpoolBuildStats {
  records : Int32
  bytes : UInt64
  slots : UInt64
  buckets : Int32
  max_bucket_slots : Int32
  spooled_bytes : UInt64
  peak_index_bytes : UInt64
}

///|
/// A bounded-memory builder that spools (hash, position) index entries per
/// bucket and builds one bucket table at a time during finish.
struct SpoolBuilder {
  output : &WriteAt
  spool : &SpoolStore
  limits : SpoolBuildLimits
  buffers : FixedArray[Array[IndexItem]]
  bucket_counts : FixedArray[Int32]
  mut buffered_items : Int32
  mut spooled_bytes : UInt64
  mut peak_index_bytes : UInt64
  mut offset : UInt64
  mut count : Int32
  mut largest_bucket : Int32
  mut index_probes : UInt64
  mut active : Bool
}

///|
/// Reserves the 2,048-byte header on an empty output and binds a spool store.
pub fn SpoolBuilder::new(
  output : &WriteAt,
  spool : &SpoolStore,
  limits~ : SpoolBuildLimits = SpoolBuildLimits::default(),
) -> SpoolBuilder raise CdbError {
  if limits.max_key_bytes < 0 ||
    limits.max_value_bytes < 0 ||
    limits.max_records < 0 {
    raise InvalidState("negative spool build limit")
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
    spool,
    limits,
    buffers: FixedArray::makei(bucket_count, _ => []),
    bucket_counts: FixedArray::make(bucket_count, 0),
    buffered_items: 0,
    spooled_bytes: 0UL,
    peak_index_bytes: 0UL,
    offset: header_size.to_uint64(),
    count: 0,
    largest_bucket: 0,
    index_probes: 0UL,
    active: true,
  }
}

///|
fn SpoolBuilder::require_active(self : SpoolBuilder) -> Unit raise CdbError {
  if !self.active {
    raise InvalidState("spool builder is closed")
  }
}

///|
fn SpoolBuilder::flush_bucket(
  self : SpoolBuilder,
  bucket : Int32,
) -> Unit raise CdbError {
  let items = self.buffers[bucket]
  let count = items.length()
  if count == 0 {
    return
  }
  let byte_len = count.to_uint64() * pair_size.to_uint64()
  guard range_end(self.spooled_bytes, byte_len, self.limits.max_spool_bytes)
    is Some(next_spooled) else {
    raise LimitExceeded(
      "spool bytes at bucket \{bucket} (\{self.spooled_bytes + byte_len} > \{self.limits.max_spool_bytes})",
    )
  }
  let encoded = Bytes::makei(count * pair_size, index => {
    let item = items[index / pair_size]
    let word = if index % pair_size < 4 { item.hash } else { item.position }
    u32_byte(word, index % 4)
  })
  self.spool.append_bucket(bucket, encoded[:])
  self.spooled_bytes = next_spooled
  self.buffered_items -= count
  items.clear()
}

///|
fn SpoolBuilder::buffer_budget_bytes(self : SpoolBuilder) -> UInt64 {
  let quarter = self.limits.max_index_bytes / 4UL
  if quarter > 2097152UL {
    2097152UL
  } else {
    quarter
  }
}

///|
/// Appends a record to the output and buffers or spools its 8-byte index entry.
pub fn SpoolBuilder::add(
  self : SpoolBuilder,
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
  let bucket = (hash & 255U).reinterpret_as_int()
  let next_bucket_count = self.bucket_counts[bucket] + 1
  // During finish, one bucket's hash table requires 2 * count * 8 = count * 16 bytes.
  let bucket_table_bytes = next_bucket_count.to_uint64() * 16UL
  if bucket_table_bytes > limits.max_index_bytes {
    raise LimitExceeded(
      "bucket \{bucket} index bytes (\{bucket_table_bytes} > \{limits.max_index_bytes})",
    )
  }
  let position = checked_u32(self.offset)
  let header = encode_pair(
    checked_u32(key_size.to_uint64()),
    checked_u32(value_size.to_uint64()),
  )
  errdefer {
    self.active = false
    self.spool.cleanup()
  }
  self.output.write_at(self.offset, header[:])
  write_chunks(self.output, key_offset, key)
  write_chunks(self.output, value_offset, value)
  self.buffers[bucket].push({ hash, position, })
  self.bucket_counts[bucket] = next_bucket_count
  self.buffered_items += 1
  self.offset = next_offset
  self.count = next_count
  if next_bucket_count > self.largest_bucket {
    self.largest_bucket = next_bucket_count
  }
  let current_buffer_bytes = self.buffered_items.to_uint64() *
    pair_size.to_uint64()
  if current_buffer_bytes > self.peak_index_bytes {
    self.peak_index_bytes = current_buffer_bytes
  }
  // Spill the bucket if its local buffer is large or total buffers exceed budget.
  let budget = self.buffer_budget_bytes()
  if self.buffers[bucket].length() >= 256 || current_buffer_bytes > budget {
    if self.buffers[bucket].length() >= 256 || budget == 0UL {
      self.flush_bucket(bucket)
    } else {
      // Flush the largest buffered bucket to keep total buffered memory bounded.
      let mut best_bucket = bucket
      let mut best_len = self.buffers[bucket].length()
      for b in 0..<bucket_count {
        let len = self.buffers[b].length()
        if len > best_len {
          best_len = len
          best_bucket = b
        }
      }
      self.flush_bucket(best_bucket)
    }
  }
}

///|
fn SpoolBuilder::insert_slot(
  self : SpoolBuilder,
  hashes : FixedArray[UInt32],
  positions : FixedArray[UInt32],
  slots : UInt32,
  hash : UInt32,
  position : UInt32,
) -> Unit raise CdbError {
  let count = slots.reinterpret_as_int()
  let mut slot = ((hash >> 8) % slots).reinterpret_as_int()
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
  hashes[slot] = hash
  positions[slot] = position
}

///|
fn SpoolBuilder::write_spooled_bucket(
  self : SpoolBuilder,
  bucket : Int32,
  slots : UInt32,
) -> Unit raise CdbError {
  let count = slots.reinterpret_as_int()
  let table_bytes = slots.to_uint64() * pair_size.to_uint64()
  // Pending entries from this and later buckets are still live while we
  // allocate the table. Spill only as many tails as needed to fit both.
  let available = self.limits.max_index_bytes - table_bytes
  for b in bucket..<bucket_count {
    if self.buffered_items.to_uint64() * pair_size.to_uint64() <= available {
      break
    }
    self.flush_bucket(b)
  }
  let spooled_len = self.spool.bucket_bytes(bucket)
  let spilled = self.bucket_counts[bucket] - self.buffers[bucket].length()
  if spooled_len != spilled.to_uint64() * pair_size.to_uint64() {
    raise Io("corrupt spool length for bucket \{bucket}")
  }
  let current_mem = table_bytes +
    self.buffered_items.to_uint64() * pair_size.to_uint64()
  if current_mem > self.peak_index_bytes {
    self.peak_index_bytes = current_mem
  }
  let hashes = FixedArray::make(count, 0U)
  let positions = FixedArray::make(count, 0U)
  // First replay any entries spooled to storage for this bucket.
  let mut read_offset = 0UL
  while read_offset < spooled_len {
    let remaining = spooled_len - read_offset
    let chunk_size = if remaining > transfer_size.to_uint64() {
      transfer_size
    } else {
      remaining.to_int()
    }
    let raw = self.spool.read_bucket(bucket, read_offset, chunk_size)
    if raw.length() != chunk_size {
      raise Io("incomplete spool read for bucket \{bucket} at \{read_offset}")
    }
    let pairs = chunk_size / pair_size
    for i in 0..<pairs {
      let (h, p) = decode_pair(raw, offset=i * pair_size)
      if (h & 255U).reinterpret_as_int() != bucket ||
        p.to_uint64() < header_size.to_uint64() ||
        p.to_uint64() >= self.offset {
        raise Io("invalid spool entry for bucket \{bucket}")
      }
      self.insert_slot(hashes, positions, slots, h, p)
    }
    read_offset += chunk_size.to_uint64()
  }
  // Then replay remaining in-memory buffered entries for this bucket.
  let remaining_items = self.buffers[bucket]
  for item in remaining_items {
    self.insert_slot(hashes, positions, slots, item.hash, item.position)
  }
  self.buffered_items -= remaining_items.length()
  remaining_items.clear()
  // Stream the finished bucket table to the CDB output.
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
/// Builds each bucket table from spooled entries, backfills the 2,048-byte
/// header, and cleans up temporary spool storage.
pub fn SpoolBuilder::finish(
  self : SpoolBuilder,
) -> SpoolBuildStats raise CdbError {
  self.require_active()
  self.active = false
  errdefer self.spool.cleanup()
  let directory = FixedArray::make(bucket_count, (0U, 0U))
  let mut buckets = 0
  for number in 0..<bucket_count {
    let bucket_total = self.bucket_counts[number]
    let slots = checked_u32(bucket_total.to_uint64() * 2UL)
    directory[number] = (checked_u32(self.offset), slots)
    if slots != 0U {
      self.write_spooled_bucket(number, slots)
      buckets += 1
    }
  }
  let header = Bytes::makei(header_size, index => {
    let (position, slots) = directory[index / pair_size]
    let word = if index % pair_size < 4 { position } else { slots }
    u32_byte(word, index % 4)
  })
  self.output.write_at(0UL, header[:])
  self.spool.cleanup()
  {
    records: self.count,
    bytes: self.offset,
    slots: self.count.to_uint64() * 2UL,
    buckets,
    max_bucket_slots: self.largest_bucket * 2,
    spooled_bytes: self.spooled_bytes,
    peak_index_bytes: self.peak_index_bytes,
  }
}

///|
/// Releases spool resources without finishing the database.
pub fn SpoolBuilder::abort(self : SpoolBuilder) -> Unit {
  self.active = false
  self.spool.cleanup()
}

///|
/// Builds a database from an iterator of records using a bounded spool store.
pub fn build_spooled(
  records : Iter[Record],
  output : &WriteAt,
  spool : &SpoolStore,
  limits~ : SpoolBuildLimits = SpoolBuildLimits::default(),
) -> SpoolBuildStats raise CdbError {
  errdefer spool.cleanup()
  let builder = SpoolBuilder::new(output, spool, limits~)
  for record in records {
    builder.add(record.key[:], record.value[:])
  }
  builder.finish()
}
