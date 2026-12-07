///|
fn raw_cdb(
  records : Bytes,
  buckets : Array[(Int32, UInt32, UInt32)],
  tables : Bytes,
) -> Bytes {
  Bytes::makei(2048 + records.length() + tables.length(), index => {
    if index < 2048 {
      for bucket in buckets {
        let (number, offset, slots) = bucket
        if number == index / 8 {
          let field = if index % 8 < 4 { offset } else { slots }
          break (field >> (index % 4 * 8)).to_byte()
        }
      } nobreak {
        b'\x00'
      }
    } else if index < 2048 + records.length() {
      records[index - 2048]
    } else {
      tables[index - 2048 - records.length()]
    }
  })
}

///|
fn colliding_cdb() -> Bytes {
  // The independent CDB hash for both "(a" and ")@" is 0x0059674c.
  // Start at slot 3 and wrap to slots 0 and 1 before the empty slot.
  raw_cdb(
    b"\x02\x00\x00\x00\x01\x00\x00\x00(aX\x02\x00\x00\x00\x01\x00\x00\x00)@Y\x02\x00\x00\x00\x01\x00\x00\x00(aZ",
    [(76, 2081U, 4U)],
    b"\x4c\x67\x59\x00\x0b\x08\x00\x00\x4c\x67\x59\x00\x16\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x4c\x67\x59\x00\x00\x08\x00\x00",
  )
}

///|
struct MeasuredSource {
  bytes : Bytes
  reads : Array[(UInt64, Int32)]
  reported_size : UInt64
}

///|
impl @mooncdb.ReadAt for MeasuredSource with fn size(self) {
  self.reported_size
}

///|
impl @mooncdb.ReadAt for MeasuredSource with fn read_at(self, offset, count) {
  self.reads.push((offset, count))
  let storage : &@mooncdb.ReadAt = @mooncdb.MemorySource::new(self.bytes)
  storage.read_at(offset, count)
}

///|
test "open performs one header read and no record reads" {
  let bytes = colliding_cdb()
  let source = { bytes, reads: [], reported_size: bytes.length().to_uint64(), }
  ignore(@mooncdb.Reader::open(source))
  assert_eq(source.reads, [(0UL, 2048)])
}

///|
test "empty database accepts zeroed empty bucket offsets" {
  let reader = @mooncdb.Reader::from_bytes(Bytes::make(2048, b'\x00'))
  assert_eq(reader.get(b"missing"[:]), None)
}

///|
test "empty database accepts the TinyCDB end-of-data marker" {
  let reader = @mooncdb.Reader::from_bytes(raw_cdb(b"", [(0, 2048U, 0U)], b""))
  assert_eq(reader.get(b""[:]), None)
}

///|
test "empty bucket needs no probes" {
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb())
  let cursor = reader.get_all(b"a"[:])
  assert_eq(cursor.next(), None)
  assert_eq(cursor.probes(), 0U)
}

///|
test "lookup checks full key bytes and wraps around" {
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb())
  let cursor = reader.get_all(b")@"[:])
  assert_eq(cursor.next(), Some(b"Y"))
  assert_eq(cursor.probes(), 2U)
  assert_eq(cursor.next(), None)
}

///|
test "get returns the first matching value in probe order" {
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb())
  assert_eq(reader.get(b"(a"[:]), Some(b"X"))
}

///|
test "get_all streams repeated values until an empty slot" {
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb())
  let cursor = reader.get_all(b"(a"[:])
  assert_eq(cursor.next(), Some(b"X"))
  assert_eq(cursor.next(), Some(b"Z"))
  assert_eq(cursor.next(), None)
  assert_eq(cursor.probes(), 4U)
}

///|
test "invalid: file shorter than fixed header" {
  let result = Ok(@mooncdb.Reader::from_bytes(b"short")) catch {
    error => Err(error)
  }
  assert_true(result is Err(InvalidData(_)))
}

///|
test "invalid: short read of an otherwise in-range header is I/O" {
  let source = { bytes: b"", reads: [], reported_size: 2048UL, }
  let result = Ok(@mooncdb.Reader::open(source)) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
}

///|
test "invalid: file length exceeds CDB32 without reading any bytes" {
  let source = { bytes: b"", reads: [], reported_size: 0x100000000UL, }
  let result = Ok(@mooncdb.Reader::open(source)) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  assert_eq(source.reads, [])
}

///|
test "invalid: bucket table cannot point into the header" {
  let bytes = raw_cdb(b"", [(2, 2040U, 1U)], b"")
  let result = Ok(@mooncdb.Reader::from_bytes(bytes)) catch {
    error => Err(error)
  }
  assert_true(result is Err(InvalidData(_)))
}

///|
test "invalid: oversized slot count does not wrap" {
  let bytes = raw_cdb(b"", [(2, 2048U, 0xFFFFFFFFU)], b"")
  let result = Ok(@mooncdb.Reader::from_bytes(bytes)) catch {
    error => Err(error)
  }
  assert_true(result is Err(InvalidData(_)))
}

///|
test "invalid: overlapping buckets are rejected at open" {
  let bytes = raw_cdb(
    b"",
    [(2, 2048U, 2U), (3, 2056U, 1U)],
    Bytes::make(16, b'\x00'),
  )
  let result = Ok(@mooncdb.Reader::from_bytes(bytes)) catch {
    error => Err(error)
  }
  assert_true(result is Err(InvalidData(_)))
}

///|
test "invalid: visited slot points outside the record area" {
  let bytes = raw_cdb(
    b"",
    [(196, 2048U, 1U)],
    b"\xc4\xb5\x02\x00\x01\x08\x00\x00",
  )
  let reader = @mooncdb.Reader::from_bytes(bytes)
  let result = Ok(reader.get(b"a"[:])) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
}

///|
test "invalid: accessed record has a length that would wrap a 32-bit sum" {
  let bytes = raw_cdb(
    b"\x01\x00\x00\x00\xff\xff\xff\xffa",
    [(196, 2057U, 1U)],
    b"\xc4\xb5\x02\x00\x00\x08\x00\x00",
  )
  let reader = @mooncdb.Reader::from_bytes(bytes)
  let result = Ok(reader.get(b"a"[:])) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
}

///|
test "invalid: oversized lookup key is rejected before probing" {
  let limits = { ..@mooncdb.ReadLimits::default(), max_key_bytes: 1, }
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb(), limits~)
  let result = Ok(reader.get(b"(a"[:])) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
}

///|
test "invalid: lookup enforces a probe budget across calls" {
  let limits = { ..@mooncdb.ReadLimits::default(), max_probes: 1U, }
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb(), limits~)
  let cursor = reader.get_all(b"(a"[:])
  assert_eq(cursor.next(), Some(b"X"))
  let result = Ok(cursor.next()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  assert_eq(cursor.next(), None)
}

///|
test "invalid: lookup enforces cumulative byte budget" {
  let limits = { ..@mooncdb.ReadLimits::default(), max_read_bytes: 18UL, }
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb(), limits~)
  let result = Ok(reader.get(b"(a"[:])) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
}

///|
test "invalid: match count and value size have independent limits" {
  let limits = { ..@mooncdb.ReadLimits::default(), max_matches: 1U, }
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb(), limits~)
  let cursor = reader.get_all(b"(a"[:])
  assert_eq(cursor.next(), Some(b"X"))
  let result = Ok(cursor.next()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  let limits = { ..limits, max_value_bytes: 0, }
  let reader = @mooncdb.Reader::from_bytes(colliding_cdb(), limits~)
  let result = Ok(reader.get(b"(a"[:])) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
}
