///|
/// A streaming parser for the binary-safe cdbmake length frame format.
struct FrameReader {
  read : (Int32) -> Bytes raise CdbError
  limits : BuildLimits
  mut buffer : Bytes
  mut index : Int32
  mut offset : UInt64
  mut closed : Bool
}

///|
/// Creates a parser from a sequential byte callback. Empty reads signal EOF.
/// The callback may return fewer bytes, but cannot exceed the request.
pub fn FrameReader::new(
  read : (Int32) -> Bytes raise CdbError,
  limits~ : BuildLimits = BuildLimits::default(),
) -> FrameReader raise CdbError {
  if limits.max_key_bytes < 0 || limits.max_value_bytes < 0 {
    raise InvalidState("negative frame field limit")
  }
  { read, limits, buffer: b"", index: 0, offset: 0UL, closed: false, }
}

///|
fn FrameReader::fill(self : FrameReader) -> Bool raise CdbError {
  if self.index == self.buffer.length() {
    let chunk = (self.read)(transfer_size)
    if chunk.length() > transfer_size {
      raise Io("frame source exceeded requested read size")
    }
    self.buffer = chunk
    self.index = 0
  }
  !self.buffer.is_empty()
}

///|
fn FrameReader::byte(self : FrameReader) -> Byte? raise CdbError {
  if !self.fill() {
    return None
  }
  let byte = self.buffer[self.index]
  self.index += 1
  self.offset += 1UL
  Some(byte)
}

///|
fn FrameReader::invalid(self : FrameReader, detail : String) -> CdbError {
  InvalidData("cdbmake offset \{self.offset}: \{detail}")
}

///|
fn FrameReader::expect(
  self : FrameReader,
  byte : Byte,
  detail : String,
) -> Unit raise CdbError {
  if self.byte() != Some(byte) {
    raise self.invalid(detail)
  }
}

///|
fn FrameReader::length(
  self : FrameReader,
  delimiter : Byte,
  limit : Int32,
  field : String,
) -> Int32 raise CdbError {
  let mut count = 0
  let mut has_digit = false
  while self.byte() is Some(byte) {
    if byte == delimiter && has_digit {
      return count
    }
    if byte < b'0' || byte > b'9' {
      break
    }
    has_digit = true
    let next = count.to_int64() * 10L + (byte.to_int() - 48).to_int64()
    if next > limit.to_int64() {
      raise LimitExceeded("cdbmake \{field} bytes at offset \{self.offset}")
    }
    count = next.to_int()
  }
  raise self.invalid("invalid \{field} length")
}

///|
fn FrameReader::payload(
  self : FrameReader,
  length : Int32,
) -> Bytes raise CdbError {
  let output = @buffer.Buffer(size_hint=length.min(transfer_size))
  let mut remaining = length
  while remaining > 0 {
    if !self.fill() {
      raise self.invalid("truncated payload")
    }
    let count = (self.buffer.length() - self.index).min(remaining)
    output.write_bytes(self.buffer[self.index:self.index + count])
    self.index += count
    self.offset += count.to_uint64()
    remaining -= count
  }
  output.to_bytes()
}

///|
/// Reads one record. A blank line followed by EOF completes the stream.
/// Malformed input, I/O errors and exceeded limits close the parser.
pub fn FrameReader::next(self : FrameReader) -> Record? raise CdbError {
  if self.closed {
    return None
  }
  errdefer {
    self.closed = true
  }
  match self.byte() {
    Some(b'\n') => {
      if self.byte() is Some(_) {
        raise self.invalid("bytes after stream terminator")
      }
      self.closed = true
      None
    }
    Some(b'+') => {
      let key_length = self.length(b',', self.limits.max_key_bytes, "key")
      let value_length = self.length(b':', self.limits.max_value_bytes, "value")
      let key = self.payload(key_length)
      self.expect(b'-', "missing record arrow")
      self.expect(b'>', "missing record arrow")
      let value = self.payload(value_length)
      self.expect(b'\n', "missing record newline")
      Some({ key, value, })
    }
    _ => raise self.invalid("expected record or stream terminator")
  }
}

///|
fn frame_payload(
  write : (BytesView) -> Unit raise CdbError,
  bytes : BytesView,
) -> Unit raise CdbError {
  let mut start = 0
  while start < bytes.length() {
    let count = (bytes.length() - start).min(transfer_size)
    write(bytes[start:start + count])
    start += count
  }
}

///|
/// Writes a canonical frame, using lengths to preserve arbitrary byte fields.
pub fn write_frame(
  write : (BytesView) -> Unit raise CdbError,
  key : BytesView,
  value : BytesView,
) -> Unit raise CdbError {
  let header = @utf8.encode("+\{key.length()},\{value.length()}:")
  write(header[:])
  frame_payload(write, key)
  write(b"->"[:])
  frame_payload(write, value)
  write(b"\n"[:])
}

///|
/// Writes the blank line that terminates a complete frame stream.
pub fn write_frame_end(
  write : (BytesView) -> Unit raise CdbError,
) -> Unit raise CdbError {
  write(b"\n"[:])
}
