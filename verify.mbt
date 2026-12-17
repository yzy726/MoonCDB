///|
/// Resource limits for full database verification.
pub(all) struct VerifyLimits {
  max_file_bytes : UInt64
  max_key_bytes : Int32
  max_value_bytes : Int32
  max_records : Int32
  max_index_bytes : UInt64
  max_read_bytes : UInt64
}

///|
/// Default verification limits supporting databases up to the CDB32 limit
/// with a 64 MiB auxiliary index budget.
pub fn VerifyLimits::default() -> VerifyLimits {
  let read = ReadLimits::default()
  {
    max_file_bytes: max_file_size,
    max_key_bytes: read.max_key_bytes,
    max_value_bytes: read.max_value_bytes,
    max_records: 2000000,
    max_index_bytes: 67108864UL,
    max_read_bytes: max_file_size,
  }
}

///|
/// Summary metrics returned by full database verification.
pub(all) struct VerifyStats {
  records : Int32
  file_bytes : UInt64
  data_bytes : UInt64
  index_bytes : UInt64
  total_slots : UInt64
  occupied_slots : UInt64
  non_empty_buckets : Int32
  max_bucket_slots : UInt32
  max_bucket_records : Int32
  max_probe_length : UInt32
  total_probe_steps : UInt64
}

///|
/// Diagnostic bucket and probe statistics for a database.
pub(all) struct DbStats {
  file_bytes : UInt64
  data_bytes : UInt64
  index_bytes : UInt64
  total_slots : UInt64
  occupied_slots : UInt64
  non_empty_buckets : Int32
  min_non_empty_bucket_slots : UInt32
  max_bucket_slots : UInt32
  max_bucket_occupied : UInt32
  max_probe_length : UInt32
  total_probe_steps : UInt64
}

///|
fn hash_key_stream(
  source : &ReadAt,
  budget : ReadBudget,
  offset : UInt64,
  length : UInt32,
) -> UInt32 raise CdbError {
  let mut hash = 5381U
  let mut remaining = length.to_uint64()
  let mut pos = offset
  while remaining > 0UL {
    let count = if remaining > transfer_size.to_uint64() {
      transfer_size
    } else {
      remaining.to_int()
    }
    let chunk = budget.read(source, pos, count)
    for byte in chunk {
      hash = (hash * 33U) ^ byte.to_uint()
    }
    pos += count.to_uint64()
    remaining -= count.to_uint64()
  }
  hash
}

///|
fn find_record_by_position(
  records : Array[IndexItem],
  position : UInt32,
) -> Int32? {
  let mut low = 0
  let mut high = records.length()
  while low < high {
    let mid = low + (high - low) / 2
    let current = records[mid].position
    if current == position {
      return Some(mid)
    } else if current < position {
      low = mid + 1
    } else {
      high = mid
    }
  }
  None
}

///|
/// Scan a table once. A probe either stays past the last empty slot or
/// wraps across a contiguous suffix and prefix. For wrapped probes, defer
/// the suffix check until we have seen the last slot of the table.
fn scan_bucket_slots(
  source : &ReadAt,
  budget : ReadBudget,
  bucket : Bucket,
  bucket_idx : Int32,
  records : Array[IndexItem]?,
) -> (UInt32, UInt32, UInt64) raise CdbError {
  let count = bucket.slots.reinterpret_as_int()
  let seen = FixedArray::make(
    match records {
      Some(expected) => expected.length()
      None => 0
    },
    false,
  )
  let mut occupied = 0U
  let mut longest = 0U
  let mut total = 0UL
  let mut last_empty = -1
  let mut required_suffix = count
  let mut start = 0
  while start < count {
    let batch = (count - start).min(transfer_size / pair_size)
    let offset = bucket.offset + start.to_uint64() * pair_size.to_uint64()
    let raw = budget.read(source, offset, batch * pair_size)
    for i in 0..<batch {
      let (hash, pos) = decode_pair(raw, offset=i * pair_size)
      let slot_idx = start + i
      if pos == 0U {
        last_empty = slot_idx
        continue
      }
      occupied += 1U
      let home = ((hash >> 8) % bucket.slots).reinterpret_as_int()
      if records is Some(expected) {
        if (hash & 255U).reinterpret_as_int() != bucket_idx {
          raise InvalidData(
            "slot hash bucket mismatch at bucket \{bucket_idx} slot \{slot_idx}",
          )
        }
        guard find_record_by_position(expected, pos) is Some(rec_idx) else {
          raise InvalidData(
            "slot references invalid record offset \{pos} at bucket \{bucket_idx} slot \{slot_idx}",
          )
        }
        if expected[rec_idx].hash != hash {
          raise InvalidData(
            "slot hash does not match key at offset \{pos} in bucket \{bucket_idx}",
          )
        }
        if seen[rec_idx] {
          raise InvalidData(
            "duplicate index reference to record at offset \{pos} in bucket \{bucket_idx}",
          )
        }
        seen[rec_idx] = true

        if (home <= slot_idx && last_empty >= home) ||
          (home > slot_idx && last_empty >= 0) {
          raise InvalidData(
            "unreachable slot \{slot_idx} in bucket \{bucket_idx}",
          )
        }
        if home > slot_idx {
          required_suffix = required_suffix.min(home)
        }
      }
      let distance = if home <= slot_idx {
        slot_idx - home + 1
      } else {
        count - home + slot_idx + 1
      }
      longest = longest.max(distance.reinterpret_as_uint())
      total += distance.to_uint64()
    }
    start += batch
  }
  if records is Some(expected) {
    if last_empty >= required_suffix {
      raise InvalidData("unreachable wrapped probe in bucket \{bucket_idx}")
    }
    for i in 0..<expected.length() {
      if !seen[i] {
        raise InvalidData(
          "unindexed record at offset \{expected[i].position} in bucket \{bucket_idx}",
        )
      }
    }
  }
  (occupied, longest, total)
}

///|
/// Performs full database consistency verification: header, bucket intervals,
/// sequential record boundaries, key hashes, slot references, duplicate/missing
/// index entries, and linear probe reachability.
pub fn verify(
  source : &ReadAt,
  limits~ : VerifyLimits = VerifyLimits::default(),
) -> VerifyStats raise CdbError {
  if limits.max_key_bytes < 0 ||
    limits.max_value_bytes < 0 ||
    limits.max_records < 0 {
    raise InvalidState("negative verify limit")
  }
  let read_limits : ReadLimits = {
    ..ReadLimits::default(),
    max_file_bytes: limits.max_file_bytes,
    max_key_bytes: limits.max_key_bytes,
    max_value_bytes: limits.max_value_bytes,
    max_read_bytes: limits.max_read_bytes,
  }
  let reader = Reader::open(source, limits=read_limits)
  let file_bytes = source.size()
  let data_start = header_size.to_uint64()
  let budget : ReadBudget = { limit: limits.max_read_bytes, used: 0UL, }
  let expected_by_bucket : FixedArray[Array[IndexItem]] = FixedArray::makei(
    bucket_count,
    _ => [],
  )
  // Pass 1: Scan all records in the data area sequentially.
  let mut offset = data_start
  let mut record_count = 0
  while offset < reader.data_end {
    if record_count == limits.max_records {
      raise LimitExceeded("verify records")
    }
    let key_offset = reader.record_header_end(offset)
    let record = reader.record_bounds(budget, offset, key_offset)
    if record.key_length > limits.max_key_bytes.reinterpret_as_uint() {
      raise LimitExceeded("verify key bytes at offset \{record.key_offset}")
    }
    if record.value_length > limits.max_value_bytes.reinterpret_as_uint() {
      raise LimitExceeded("verify value bytes at offset \{record.value_offset}")
    }
    let next_count = record_count + 1
    let aux_bytes = next_count.to_uint64() * 12UL
    if aux_bytes > limits.max_index_bytes {
      raise LimitExceeded("verify auxiliary index bytes")
    }
    let hash = hash_key_stream(
      source,
      budget,
      record.key_offset,
      record.key_length,
    )
    let bucket_idx = (hash & 255U).reinterpret_as_int()
    expected_by_bucket[bucket_idx].push({ hash, position: checked_u32(offset), })
    record_count = next_count
    offset = record.end
  }
  // Pass 2: Cross-verify every bucket table against scanned data records.
  let mut total_slots = 0UL
  let mut occupied_slots = 0UL
  let mut non_empty_buckets = 0
  let mut max_bucket_slots = 0U
  let mut max_bucket_records = 0
  let mut max_probe_length = 0U
  let mut total_probe_steps = 0UL
  for bucket_idx in 0..<bucket_count {
    let bucket = reader.buckets[bucket_idx]
    let expected = expected_by_bucket[bucket_idx]
    let expected_len = expected.length()
    if expected_len > max_bucket_records {
      max_bucket_records = expected_len
    }
    if bucket.slots == 0U {
      if expected_len > 0 {
        raise InvalidData(
          "unindexed record at offset \{expected[0].position} in empty bucket \{bucket_idx}",
        )
      }
      continue
    }
    non_empty_buckets += 1
    total_slots += bucket.slots.to_uint64()
    if bucket.slots > max_bucket_slots {
      max_bucket_slots = bucket.slots
    }
    let (occupied, longest, steps) = scan_bucket_slots(
      source,
      budget,
      bucket,
      bucket_idx,
      Some(expected),
    )
    occupied_slots += occupied.to_uint64()
    max_probe_length = max_probe_length.max(longest)
    total_probe_steps += steps
    expected.clear()
  }
  {
    records: record_count,
    file_bytes,
    data_bytes: reader.data_end - data_start,
    index_bytes: total_slots * pair_size.to_uint64(),
    total_slots,
    occupied_slots,
    non_empty_buckets,
    max_bucket_slots,
    max_bucket_records,
    max_probe_length,
    total_probe_steps,
  }
}

///|
/// Verifies an in-memory database snapshot.
pub fn verify_bytes(
  bytes : Bytes,
  limits~ : VerifyLimits = VerifyLimits::default(),
) -> VerifyStats raise CdbError {
  verify(MemorySource::new(bytes), limits~)
}

///|
/// Computes bucket occupancy, index overhead, and probe-distance statistics
/// by reading the header and hash tables without scanning the data region.
pub fn stats(
  source : &ReadAt,
  limits~ : ReadLimits = ReadLimits::default(),
) -> DbStats raise CdbError {
  let reader = Reader::open(source, limits~)
  let file_bytes = source.size()
  let data_start = header_size.to_uint64()
  let budget : ReadBudget = { limit: limits.max_read_bytes, used: 0UL, }
  let mut total_slots = 0UL
  let mut occupied_slots = 0UL
  let mut non_empty_buckets = 0
  let mut min_non_empty_bucket_slots = 0U
  let mut max_bucket_slots = 0U
  let mut max_bucket_occupied = 0U
  let mut max_probe_length = 0U
  let mut total_probe_steps = 0UL
  for bucket_idx in 0..<bucket_count {
    let bucket = reader.buckets[bucket_idx]
    if bucket.slots == 0U {
      continue
    }
    non_empty_buckets += 1
    total_slots += bucket.slots.to_uint64()
    if min_non_empty_bucket_slots == 0U ||
      bucket.slots < min_non_empty_bucket_slots {
      min_non_empty_bucket_slots = bucket.slots
    }
    if bucket.slots > max_bucket_slots {
      max_bucket_slots = bucket.slots
    }
    let (bucket_occ, longest, steps) = scan_bucket_slots(
      source,
      budget,
      bucket,
      bucket_idx,
      None,
    )
    occupied_slots += bucket_occ.to_uint64()
    max_probe_length = max_probe_length.max(longest)
    total_probe_steps += steps
    if bucket_occ > max_bucket_occupied {
      max_bucket_occupied = bucket_occ
    }
  }
  {
    file_bytes,
    data_bytes: reader.data_end - data_start,
    index_bytes: total_slots * pair_size.to_uint64(),
    total_slots,
    occupied_slots,
    non_empty_buckets,
    min_non_empty_bucket_slots,
    max_bucket_slots,
    max_bucket_occupied,
    max_probe_length,
    total_probe_steps,
  }
}

///|
/// Computes bucket and probe statistics for an in-memory database.
pub fn stats_bytes(
  bytes : Bytes,
  limits~ : ReadLimits = ReadLimits::default(),
) -> DbStats raise CdbError {
  stats(MemorySource::new(bytes), limits~)
}
