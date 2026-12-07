///|
test "records retain physical order even when the probe order wraps" {
  let cursor = @MoonCDB.Reader::from_bytes(colliding_cdb()).records()
  guard cursor.next() is Some(first) else { fail("missing first record") }
  guard cursor.next() is Some(second) else { fail("missing second record") }
  guard cursor.next() is Some(third) else { fail("missing third record") }
  assert_eq((first.key, first.value), (b"(a", b"X"))
  assert_eq((second.key, second.value), (b")@", b"Y"))
  assert_eq((third.key, third.value), (b"(a", b"Z"))
  assert_true(cursor.next() is None)
}

///|
test "records stop at the first header entry before padding or hash slots" {
  let bytes = raw_cdb(
    b"\x00\x00\x00\x00\x00\x00\x00\x00padding",
    [(0, 2056U, 0U)],
    b"",
  )
  let cursor = @MoonCDB.Reader::from_bytes(bytes).records()
  guard cursor.next() is Some(record) else { fail("missing empty record") }
  assert_eq((record.key, record.value), (b"", b""))
  assert_true(cursor.next() is None)
}

///|
test "records perform no I/O on an empty database after open" {
  let source = {
    bytes: Bytes::make(2048, b'\x00'),
    reads: [],
    reported_size: 2048UL,
  }
  let cursor = @MoonCDB.Reader::open(source).records()
  assert_true(cursor.next() is None)
  assert_true(cursor.next() is None)
  assert_eq(source.reads, [(0UL, 2048)])
}

///|
test "records preserve non-UTF8, NUL, and LF bytes" {
  let bytes = raw_cdb(
    b"\x02\x00\x00\x00\x03\x00\x00\x00\x00\xff:\n\x00",
    [],
    b"",
  )
  let cursor = @MoonCDB.Reader::from_bytes(bytes).records()
  guard cursor.next() is Some(record) else { fail("missing binary record") }
  assert_eq((record.key, record.value), (b"\x00\xff", b":\n\x00"))
}

///|
test "records cap the length of each read for a large value" {
  let value_length = 65541
  let bytes = Bytes::makei(2056 + value_length, index => {
    match index {
      2052 => b'\x05'
      2054 => b'\x01'
      index if index >= 2056 => b'\xff'
      _ => b'\x00'
    }
  })
  let source = { bytes, reads: [], reported_size: bytes.length().to_uint64(), }
  let cursor = @MoonCDB.Reader::open(source).records()
  guard cursor.next() is Some(record) else { fail("missing large record") }
  assert_eq(record.value, Bytes::make(value_length, b'\xff'))
  assert_eq(source.reads, [
    (0UL, 2048),
    (2048UL, 8),
    (2056UL, 65536),
    (67592UL, 5),
  ])
}

///|
test "invalid: record header crosses physical end of data" {
  let bytes = raw_cdb(b"\x00", [], b"")
  let cursor = @MoonCDB.Reader::from_bytes(bytes).records()
  let result = Ok(cursor.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(cursor.next() is None)
}

///|
test "invalid: short source read inside recorded size is an I/O error" {
  let source = {
    bytes: Bytes::make(2048, b'\x00'),
    reads: [],
    reported_size: 2056UL,
  }
  let cursor = @MoonCDB.Reader::open(source).records()
  let result = Ok(cursor.next()) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
}

///|
test "invalid: scan applies the key allocation limit" {
  let limits = { ..@MoonCDB.ReadLimits::default(), max_key_bytes: 1, }
  let cursor = @MoonCDB.Reader::from_bytes(colliding_cdb(), limits~).records()
  let result = Ok(cursor.next()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
}

///|
test "invalid: scan applies the value allocation limit" {
  let limits = { ..@MoonCDB.ReadLimits::default(), max_value_bytes: 0, }
  let cursor = @MoonCDB.Reader::from_bytes(colliding_cdb(), limits~).records()
  let result = Ok(cursor.next()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
}

///|
test "invalid: scan tracks cumulative read bytes across records" {
  let limits = { ..@MoonCDB.ReadLimits::default(), max_read_bytes: 18UL, }
  let cursor = @MoonCDB.Reader::from_bytes(colliding_cdb(), limits~).records()
  assert_true(cursor.next() is Some(_))
  let result = Ok(cursor.next()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
}
