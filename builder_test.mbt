///|
fn build_pairs(pairs : Array[(Bytes, Bytes)]) -> Bytes raise @mooncdb.CdbError {
  @mooncdb.build_bytes(
    pairs.iter().map(pair => { key: pair.0, value: pair.1, }),
  )
}

///|
test "builder: canonical empty file is exactly one header" {
  let bytes = build_pairs([])
  assert_eq(bytes.length(), 2048)
  assert_eq(bytes[:8].to_owned(), b"\x00\x08\x00\x00\x00\x00\x00\x00")
  assert_eq(bytes[2040:].to_owned(), bytes[:8].to_owned())
  assert_eq(@mooncdb.Reader::from_bytes(bytes).get(b""[:]), None)
}

///|
test "builder: one-record output uses the CDB slot formula" {
  let bytes = build_pairs([(b"a", b"v")])
  assert_eq(bytes.length(), 2074)
  assert_eq(bytes[1568:1576].to_owned(), b"\x0a\x08\x00\x00\x02\x00\x00\x00")
  assert_eq(bytes[2048:2058].to_owned(), b"\x01\x00\x00\x00\x01\x00\x00\x00av")
  assert_eq(
    bytes[2058:].to_owned(),
    b"\x00\x00\x00\x00\x00\x00\x00\x00\xc4\xb5\x02\x00\x00\x08\x00\x00",
  )
}

///|
test "builder: empty key and empty value can be queried" {
  let reader = @mooncdb.Reader::from_bytes(build_pairs([(b"", b"")]))
  assert_eq(reader.get(b""[:]), Some(b""))
}

///|
test "builder: a binary key and value survive byte for byte" {
  let reader = @mooncdb.Reader::from_bytes(
    build_pairs([(b"\x00\n\xff", b"\xff->\x00\n")]),
  )
  assert_eq(reader.get(b"\x00\n\xff"[:]), Some(b"\xff->\x00\n"))
}

///|
test "builder: duplicate ordering and multiplicity survive collisions" {
  let bytes = build_pairs([
    (b"(a", b"X"),
    (b")@", b"Y"),
    (b"(a", b"Z"),
    (b"(a", b"X"),
  ])
  let reader = @mooncdb.Reader::from_bytes(bytes)
  let cursor = reader.get_all(b"(a"[:])
  assert_eq(cursor.next(), Some(b"X"))
  assert_eq(cursor.next(), Some(b"Z"))
  assert_eq(cursor.next(), Some(b"X"))
  assert_eq(cursor.next(), None)
  assert_eq(reader.get(b")@"[:]), Some(b"Y"))
}

///|
test "builder: physical order is independent of bucket order" {
  let pairs = [(b"b", b"2"), (b"a", b"1"), (b"b", b"3")]
  let cursor = @mooncdb.Reader::from_bytes(build_pairs(pairs)).records()
  for pair in pairs {
    guard cursor.next() is Some(record) else { fail("missing record") }
    assert_eq((record.key, record.value), pair)
  }
  assert_true(cursor.next() is None)
}

///|
test "builder: deterministic bytes for the same input" {
  let pairs = [(b"\xff", b"a"), (b"alpha", b""), (b"\xff", b"z")]
  assert_eq(build_pairs(pairs), build_pairs(pairs))
}

///|
test "builder: stats reflect the completed file" {
  let sink = @mooncdb.MemoryOutput::new()
  let builder = @mooncdb.Builder::new(sink)
  builder.add(b"b"[:], b"2"[:])
  builder.add(b"a"[:], b"1"[:])
  builder.add(b"b"[:], b"3"[:])
  let stats = builder.finish()
  assert_eq(stats.records, 3)
  assert_eq(stats.bytes, sink.bytes().length().to_uint64())
  assert_eq(stats.slots, 6UL)
  assert_eq(stats.buckets, 2)
  assert_eq(stats.max_bucket_slots, 4)
}

///|
test "invalid: builder requires a fresh empty output" {
  let sink = @mooncdb.MemoryOutput::new()
  sink.write_at(0UL, b"existing"[:])
  let result = Ok(@mooncdb.Builder::new(sink)) catch { error => Err(error) }
  assert_true(result is Err(InvalidState(_)))
  assert_eq(sink.bytes(), b"existing")
}

///|
test "invalid: file cap must already fit the fixed header" {
  let sink = @mooncdb.MemoryOutput::new()
  let limits = { ..@mooncdb.BuildLimits::default(), max_file_bytes: 2047UL, }
  let result = Ok(@mooncdb.Builder::new(sink, limits~)) catch {
    error => Err(error)
  }
  assert_true(result is Err(LimitExceeded(_)))
  assert_eq(sink.size(), 0UL)
}

///|
test "invalid: output cap includes hash slots before writing a record" {
  let sink = @mooncdb.MemoryOutput::new()
  let limits = { ..@mooncdb.BuildLimits::default(), max_file_bytes: 2073UL, }
  let builder = @mooncdb.Builder::new(sink, limits~)
  let result = Ok(builder.add(b"a"[:], b"v"[:])) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  assert_eq(builder.finish().records, 0)
  assert_eq(sink.size(), 2048UL)
}

///|
test "invalid: index cap includes the largest bucket work area" {
  let sink = @mooncdb.MemoryOutput::new()
  let limits = { ..@mooncdb.BuildLimits::default(), max_index_bytes: 23UL, }
  let builder = @mooncdb.Builder::new(sink, limits~)
  let result = Ok(builder.add(b"a"[:], b"v"[:])) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  assert_eq(sink.size(), 2048UL)
}

///|
test "invalid: oversized value rejected before writing, builder can continue" {
  let limits = { ..@mooncdb.BuildLimits::default(), max_value_bytes: 0, }
  let sink = @mooncdb.MemoryOutput::new()
  let builder = @mooncdb.Builder::new(sink, limits~)
  let result = Ok(builder.add(b"a"[:], b"v"[:])) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  builder.add(b"a"[:], b""[:])
  assert_eq(builder.finish().records, 1)
}

///|
test "invalid: adding through a finished builder fails" {
  let sink = @mooncdb.MemoryOutput::new()
  let builder = @mooncdb.Builder::new(sink)
  ignore(builder.finish())
  let result = Ok(builder.add(b"a"[:], b"v"[:])) catch { error => Err(error) }
  assert_true(result is Err(InvalidState(_)))
}

///|
test "invalid: index construction has a probe budget" {
  let sink = @mooncdb.MemoryOutput::new()
  let limits = { ..@mooncdb.BuildLimits::default(), max_index_probes: 1UL, }
  let builder = @mooncdb.Builder::new(sink, limits~)
  builder.add(b"(a"[:], b"X"[:])
  builder.add(b")@"[:], b"Y"[:])
  let result = Ok(builder.finish()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  let result = Ok(builder.finish()) catch { error => Err(error) }
  assert_true(result is Err(InvalidState(_)))
}

///|
struct FailingOutput {
  storage : @mooncdb.MemoryOutput
}

///|
impl @mooncdb.WriteAt for FailingOutput with fn size(self) {
  self.storage.size()
}

///|
impl @mooncdb.WriteAt for FailingOutput with fn write_at(self, offset, bytes) {
  if offset >= 2056UL {
    raise Io("injected failure")
  }
  self.storage.write_at(offset, bytes)
}

///|
test "invalid: an I/O failure makes a partially written builder unusable" {
  let output = { storage: @mooncdb.MemoryOutput::new(), }
  let builder = @mooncdb.Builder::new(output)
  let result = Ok(builder.add(b"a"[:], b"v"[:])) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
  assert_eq(output.storage.size(), 2056UL)
  let result = Ok(builder.finish()) catch { error => Err(error) }
  assert_true(result is Err(InvalidState(_)))
}
