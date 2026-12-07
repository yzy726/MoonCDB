///|
test "memory source reads only the requested byte range" {
  let input : &@mooncdb.ReadAt = @mooncdb.MemorySource::new(b"012345")
  assert_eq(input.size(), 6UL)
  assert_eq(input.read_at(2UL, 3), b"234")
}

///|
test "memory source returns a short read at EOF" {
  let input : &@mooncdb.ReadAt = @mooncdb.MemorySource::new(b"abcd")
  assert_eq(input.read_at(3UL, 50), b"d")
}

///|
test "memory source handles a wide offset beyond EOF" {
  let input : &@mooncdb.ReadAt = @mooncdb.MemorySource::new(b"a")
  assert_eq(input.read_at(0xFFFFFFFFFFFFFFFFUL, 8), b"")
}

///|
test "memory source rejects a negative read length" {
  let input : &@mooncdb.ReadAt = @mooncdb.MemorySource::new(b"a")
  let result = Ok(input.read_at(0UL, -1)) catch { error => Err(error) }
  assert_true(result is Err(@mooncdb.Io(_)))
}

///|
test "memory output supports append and overwriting the header" {
  let sink = @mooncdb.MemoryOutput::new()
  let output : &@mooncdb.WriteAt = sink
  output.write_at(0UL, b"0000"[:])
  output.write_at(4UL, b"record"[:])
  output.write_at(0UL, b"head"[:])
  assert_eq(output.size(), 10UL)
  assert_eq(sink.bytes(), b"headrecord")
}

///|
test "memory output rejects writing a gap" {
  let sink = @mooncdb.MemoryOutput::new()
  let output : &@mooncdb.WriteAt = sink
  let result = Ok(output.write_at(1UL, b"x"[:])) catch { error => Err(error) }
  assert_true(result is Err(@mooncdb.Io(_)))
  assert_eq(sink.bytes(), b"")
}

///|
test "memory output stays intact when a write exceeds the limit" {
  let sink = @mooncdb.MemoryOutput::new(max_bytes=3)
  let output : &@mooncdb.WriteAt = sink
  output.write_at(0UL, b"abc"[:])
  let result = Ok(output.write_at(2UL, b"xy"[:])) catch { error => Err(error) }
  assert_true(result is Err(@mooncdb.LimitExceeded(_)))
  assert_eq(sink.bytes(), b"abc")
}

///|
test "memory output owns the returned snapshot" {
  let sink = @mooncdb.MemoryOutput::new()
  let output : &@mooncdb.WriteAt = sink
  output.write_at(0UL, b"before"[:])
  let snapshot = sink.bytes()
  output.write_at(0UL, b"after!"[:])
  assert_eq(snapshot, b"before")
  assert_eq(sink.bytes(), b"after!")
}
