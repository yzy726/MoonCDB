///|
fn byte_chunks(
  bytes : Bytes,
  chunk_size : Int32,
) -> (Int32) -> Bytes raise @mooncdb.CdbError {
  let mut offset = 0
  requested => {
    let count = (bytes.length() - offset).min(requested.min(chunk_size))
    let chunk = bytes[offset:offset + count].to_owned()
    offset += count
    chunk
  }
}

///|
test "frame: empty stream is a single LF" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"\n", 1))
  assert_true(frame.next() is None)
  assert_true(frame.next() is None)
}

///|
test "frame: zero-length key and value" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+0,0:->\n\n", 3))
  guard frame.next() is Some(record) else { fail("missing frame") }
  assert_eq((record.key, record.value), (b"", b""))
  assert_true(frame.next() is None)
}

///|
test "frame: the declared lengths protect all binary delimiters" {
  let data = b"+6,4:\x00\n,:\xff-->-\x00>\n\n+1,1:a->v\n\n"
  let frame = @mooncdb.FrameReader::new(byte_chunks(data, 1))
  guard frame.next() is Some(first) else { fail("missing binary frame") }
  assert_eq((first.key, first.value), (b"\x00\n,:\xff-", b"-\x00>\n"))
  guard frame.next() is Some(second) else { fail("missing second frame") }
  assert_eq((second.key, second.value), (b"a", b"v"))
  assert_true(frame.next() is None)
}

///|
test "frame: writer emits canonical lengths and boundaries" {
  let output = @mooncdb.MemoryOutput::new()
  let mut offset = 0UL
  let write = fn(view : BytesView) -> Unit raise @mooncdb.CdbError {
    output.write_at(offset, view)
    offset += view.length().to_uint64()
  }
  @mooncdb.write_frame(write, b"\x00\xff"[:], b"\n->\x00"[:])
  @mooncdb.write_frame_end(write)
  assert_eq(output.bytes(), b"+2,4:\x00\xff->\n->\x00\n\n")
}

///|
test "invalid frame: lengths are limited before reading payload" {
  let limits = { ..@mooncdb.BuildLimits::default(), max_key_bytes: 1, }
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+2,0:", 1), limits~)
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
}

///|
test "invalid frame: a source obeys the requested read size" {
  let frame = @mooncdb.FrameReader::new(_ => Bytes::make(65537, b'\x00'))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
}

///|
test "invalid frame: terminator missing" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: missing first length" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+,:->\n\n", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: invalid first length" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+x,1:a->v\n\n", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: signed length" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+-1,0:->\n\n", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: oversized decimal length" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+4294967296,0:", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(LimitExceeded(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: truncated payload" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+4,1:a", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: missing arrow" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+1,1:a=>v\n\n", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: CRLF outside payload" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+1,1:a->v\r\n\n", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: trailing bytes" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"\ntrailing", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}

///|
test "invalid frame: invalid second length" {
  let frame = @mooncdb.FrameReader::new(byte_chunks(b"+1,x:a->v\n\n", 2))
  let result = Ok(frame.next()) catch { error => Err(error) }
  assert_true(result is Err(InvalidData(_)))
  assert_true(frame.next() is None)
}
