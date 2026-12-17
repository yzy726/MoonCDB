///|
fn hex_nibble(value : Int32) -> Byte {
  if value < 10 {
    (b'0'.to_int() + value).to_byte()
  } else {
    (b'a'.to_int() + value - 10).to_byte()
  }
}

///|
fn parse_hex_nibble(byte : Byte) -> Int32 raise CdbError {
  if byte >= b'0' && byte <= b'9' {
    byte.to_int() - b'0'.to_int()
  } else if byte >= b'a' && byte <= b'f' {
    byte.to_int() - b'a'.to_int() + 10
  } else if byte >= b'A' && byte <= b'F' {
    byte.to_int() - b'A'.to_int() + 10
  } else {
    raise InvalidData("invalid hex digit")
  }
}

///|
/// Encodes raw bytes as lowercase ASCII hexadecimal.
pub fn encode_hex(bytes : BytesView) -> String {
  @utf8.decode_lossy(hex_bytes(bytes)[:])
}

///|
fn hex_bytes(bytes : BytesView) -> Bytes {
  Bytes::makei(bytes.length() * 2, index => {
    let byte = bytes[index / 2].to_int()
    if index % 2 == 0 {
      hex_nibble(byte >> 4)
    } else {
      hex_nibble(byte & 0x0F)
    }
  })
}

///|
/// Decodes an even-length ASCII hexadecimal string into raw bytes.
pub fn decode_hex(
  text : StringView,
  max_bytes~ : Int32 = 67108864,
) -> Bytes raise CdbError {
  if max_bytes < 0 {
    raise InvalidState("negative hex byte limit")
  }
  let raw = @utf8.encode(text)
  if raw.length() % 2 != 0 {
    raise InvalidData("odd number of hex digits")
  }
  let out_len = raw.length() / 2
  if out_len > max_bytes {
    raise LimitExceeded("decoded hex bytes")
  }
  Bytes::makei(out_len, index => {
    let high = parse_hex_nibble(raw[index * 2])
    let low = parse_hex_nibble(raw[index * 2 + 1])
    ((high << 4) | low).to_byte()
  })
}

///|
/// Streaming parser for JSONL binary records.
/// Each non-empty line is a JSON object with either `key_hex` or `key` (UTF-8)
/// and either `value_hex` or `value` (UTF-8).
struct JsonlReader {
  read : (Int32) -> Bytes raise CdbError
  limits : BuildLimits
  mut buffer : Bytes
  mut index : Int32
  mut line_number : UInt64
  mut closed : Bool
}

///|
/// Creates a streaming JSONL record reader from a sequential byte callback.
pub fn JsonlReader::new(
  read : (Int32) -> Bytes raise CdbError,
  limits~ : BuildLimits = BuildLimits::default(),
) -> JsonlReader raise CdbError {
  if limits.max_key_bytes < 0 || limits.max_value_bytes < 0 {
    raise InvalidState("negative JSONL field limit")
  }
  { read, limits, buffer: b"", index: 0, line_number: 0UL, closed: false, }
}

///|
fn JsonlReader::fill(self : JsonlReader) -> Bool raise CdbError {
  if self.index == self.buffer.length() {
    let chunk = (self.read)(transfer_size)
    if chunk.length() > transfer_size {
      raise Io("JSONL source exceeded requested read size")
    }
    self.buffer = chunk
    self.index = 0
  }
  !self.buffer.is_empty()
}

///|
fn JsonlReader::read_line(self : JsonlReader) -> Bytes? raise CdbError {
  let max_line : UInt64 = (
      self.limits.max_key_bytes.to_uint64() +
      self.limits.max_value_bytes.to_uint64()
    ) *
    2UL +
    4096UL
  let out = @buffer.Buffer(size_hint=256)
  let mut saw_any = false
  let mut length = 0UL
  while true {
    if !self.fill() {
      if !saw_any {
        return None
      }
      return Some(out.to_bytes())
    }
    saw_any = true
    let start = self.index
    let mut end = start
    let mut found_nl = false
    while end < self.buffer.length() {
      if self.buffer[end] == b'\n' {
        found_nl = true
        break
      }
      end += 1
    }
    let slice_len = end - start
    length += slice_len.to_uint64()
    if length > max_line {
      raise LimitExceeded("JSONL line bytes at line \{self.line_number + 1UL}")
    }
    if slice_len > 0 {
      out.write_bytes(self.buffer[start:end])
    }
    if found_nl {
      self.index = end + 1
      return Some(out.to_bytes())
    } else {
      self.index = end
    }
  }
  None
}

///|
fn is_json_ws(byte : Byte) -> Bool {
  byte == b' ' || byte == b'\t' || byte == b'\r' || byte == b'\n'
}

///|
fn skip_ws(line : Bytes, pos : Int32) -> Int32 {
  let mut i = pos
  while i < line.length() && is_json_ws(line[i]) {
    i += 1
  }
  i
}

///|
fn unicode_unit(
  line : Bytes,
  start : Int32,
  line_no : UInt64,
) -> Int32 raise CdbError {
  if line.length() - start < 4 {
    raise InvalidData("JSONL line \{line_no}: truncated \\u escape")
  }
  (parse_hex_nibble(line[start]) << 12) |
  (parse_hex_nibble(line[start + 1]) << 8) |
  (parse_hex_nibble(line[start + 2]) << 4) |
  parse_hex_nibble(line[start + 3])
}

///|
fn parse_json_string(
  line : Bytes,
  pos : Int32,
  line_no : UInt64,
  max_bytes : Int32,
) -> (Bytes, Int32) raise CdbError {
  if pos >= line.length() || line[pos] != b'"' {
    raise InvalidData("JSONL line \{line_no}: expected '\"'")
  }
  let out = @buffer.Buffer(size_hint=64)
  let mut i = pos + 1
  let mut written = 0
  let mut raw_non_ascii = false
  while i < line.length() {
    let b = line[i]
    if b == b'"' {
      let bytes = out.to_bytes()
      if raw_non_ascii {
        ignore(@utf8.decode(bytes[:])) catch {
          _ => raise InvalidData("JSONL line \{line_no}: invalid UTF-8")
        }
      }
      return (bytes, i + 1)
    }
    if b == b'\\' {
      i += 1
      if i >= line.length() {
        raise InvalidData("JSONL line \{line_no}: truncated escape")
      }
      let esc = line[i]
      i += 1
      if esc == b'u' {
        let first = unicode_unit(line, i, line_no)
        i += 4
        let cp = if first >= 0xd800 && first <= 0xdbff {
          if line.length() - i < 6 || line[i] != b'\\' || line[i + 1] != b'u' {
            raise InvalidData("JSONL line \{line_no}: missing low surrogate")
          }
          let second = unicode_unit(line, i + 2, line_no)
          if second < 0xdc00 || second > 0xdfff {
            raise InvalidData("JSONL line \{line_no}: invalid low surrogate")
          }
          i += 6
          0x10000 + ((first - 0xd800) << 10) + (second - 0xdc00)
        } else if first >= 0xdc00 && first <= 0xdfff {
          raise InvalidData("JSONL line \{line_no}: unpaired low surrogate")
        } else {
          first
        }
        let encoded = @utf8.encode(cp.unsafe_to_char().to_string()[:])
        if encoded.length() > max_bytes - written {
          raise LimitExceeded("JSONL field bytes at line \{line_no}")
        }
        written += encoded.length()
        out.write_bytes(encoded[:])
        continue
      }
      let decoded = match esc {
        b'"' | b'\\' | b'/' => esc
        b'b' => b'\x08'
        b'f' => b'\x0c'
        b'n' => b'\n'
        b'r' => b'\r'
        b't' => b'\t'
        _ => raise InvalidData("JSONL line \{line_no}: invalid escape")
      }
      if written >= max_bytes {
        raise LimitExceeded("JSONL field bytes at line \{line_no}")
      }
      written += 1
      out.write_byte(decoded)
    } else if b < b'\x20' {
      raise InvalidData("JSONL line \{line_no}: unescaped control byte")
    } else {
      written += 1
      if written > max_bytes {
        raise LimitExceeded("JSONL field bytes at line \{line_no}")
      }
      if b >= b'\x80' {
        raw_non_ascii = true
      }
      out.write_byte(b)
      i += 1
    }
  }
  raise InvalidData("JSONL line \{line_no}: unterminated string")
}

///|
fn decode_hex_bytes(
  raw : Bytes,
  line_no : UInt64,
  max_bytes : Int32,
) -> Bytes raise CdbError {
  if raw.length() % 2 != 0 {
    raise InvalidData("JSONL line \{line_no}: odd number of hex digits")
  }
  let out_len = raw.length() / 2
  if out_len > max_bytes {
    raise LimitExceeded("JSONL hex field bytes at line \{line_no}")
  }
  Bytes::makei(out_len, index => {
    let high = parse_hex_nibble(raw[index * 2])
    let low = parse_hex_nibble(raw[index * 2 + 1])
    ((high << 4) | low).to_byte()
  })
}

///|
fn parse_jsonl_object(
  line : Bytes,
  line_no : UInt64,
  max_key_bytes : Int32,
  max_value_bytes : Int32,
  require_value : Bool,
) -> (Bytes, Bytes?) raise CdbError {
  let mut pos = skip_ws(line, 0)
  if pos >= line.length() || line[pos] != b'{' {
    raise InvalidData("JSONL line \{line_no}: expected '{'")
  }
  pos = skip_ws(line, pos + 1)
  let mut key : Bytes? = None
  let mut value : Bytes? = None
  let mut first = true
  while pos < line.length() && line[pos] != b'}' {
    if !first {
      if line[pos] != b',' {
        raise InvalidData("JSONL line \{line_no}: expected ',' or '}'")
      }
      pos = skip_ws(line, pos + 1)
    }
    first = false
    let (field_bytes, after_name) = parse_json_string(line, pos, line_no, 64)
    pos = skip_ws(line, after_name)
    if pos >= line.length() || line[pos] != b':' {
      raise InvalidData("JSONL line \{line_no}: expected ':'")
    }
    pos = skip_ws(line, pos + 1)
    if field_bytes == b"key_hex" {
      if key is Some(_) {
        raise InvalidData("JSONL line \{line_no}: duplicate key field")
      }
      let hex_limit = if max_key_bytes > 1073741823 {
        2147483647
      } else {
        max_key_bytes * 2
      }
      let (hex_bytes, next_pos) = parse_json_string(
        line, pos, line_no, hex_limit,
      )
      key = Some(decode_hex_bytes(hex_bytes, line_no, max_key_bytes))
      pos = skip_ws(line, next_pos)
    } else if field_bytes == b"key" {
      if key is Some(_) {
        raise InvalidData("JSONL line \{line_no}: duplicate key field")
      }
      let (raw_key, next_pos) = parse_json_string(
        line, pos, line_no, max_key_bytes,
      )
      key = Some(raw_key)
      pos = skip_ws(line, next_pos)
    } else if field_bytes == b"value_hex" {
      if value is Some(_) {
        raise InvalidData("JSONL line \{line_no}: duplicate value field")
      }
      let hex_limit = if max_value_bytes > 1073741823 {
        2147483647
      } else {
        max_value_bytes * 2
      }
      let (hex_bytes, next_pos) = parse_json_string(
        line, pos, line_no, hex_limit,
      )
      value = Some(decode_hex_bytes(hex_bytes, line_no, max_value_bytes))
      pos = skip_ws(line, next_pos)
    } else if field_bytes == b"value" {
      if value is Some(_) {
        raise InvalidData("JSONL line \{line_no}: duplicate value field")
      }
      let (raw_val, next_pos) = parse_json_string(
        line, pos, line_no, max_value_bytes,
      )
      value = Some(raw_val)
      pos = skip_ws(line, next_pos)
    } else {
      raise InvalidData("JSONL line \{line_no}: unknown field")
    }
  }
  if pos >= line.length() || line[pos] != b'}' {
    raise InvalidData("JSONL line \{line_no}: expected '}'")
  }
  pos = skip_ws(line, pos + 1)
  if pos != line.length() {
    raise InvalidData("JSONL line \{line_no}: trailing bytes after object")
  }
  guard key is Some(k) else {
    raise InvalidData("JSONL line \{line_no}: missing key or key_hex")
  }
  if require_value && value is None {
    raise InvalidData("JSONL line \{line_no}: missing value or value_hex")
  }
  (k, value)
}

///|
/// Reads the next JSONL record. Skips blank lines and returns None at EOF.
pub fn JsonlReader::next(self : JsonlReader) -> Record? raise CdbError {
  if self.closed {
    return None
  }
  errdefer {
    self.closed = true
  }
  while self.read_line() is Some(line) {
    self.line_number += 1UL
    if skip_ws(line, 0) == line.length() {
      continue
    }
    let (key, maybe_value) = parse_jsonl_object(
      line,
      self.line_number,
      self.limits.max_key_bytes,
      self.limits.max_value_bytes,
      true,
    )
    match maybe_value {
      Some(value) => return Some({ key, value, })
      None => raise InvalidData("JSONL line \{self.line_number}: missing value")
    }
  }
  self.closed = true
  None
}

///|
/// Reads the next JSONL key entry for batch queries (`{"key_hex":...}` or `{"key":...}`).
pub fn JsonlReader::next_key(self : JsonlReader) -> Bytes? raise CdbError {
  if self.closed {
    return None
  }
  errdefer {
    self.closed = true
  }
  while self.read_line() is Some(line) {
    self.line_number += 1UL
    if skip_ws(line, 0) == line.length() {
      continue
    }
    let (key, _) = parse_jsonl_object(
      line,
      self.line_number,
      self.limits.max_key_bytes,
      self.limits.max_value_bytes,
      false,
    )
    return Some(key)
  }
  self.closed = true
  None
}

///|
fn write_hex_chunks(
  write : (BytesView) -> Unit raise CdbError,
  bytes : BytesView,
) -> Unit raise CdbError {
  let mut start = 0
  while start < bytes.length() {
    let end = start + (bytes.length() - start).min(transfer_size / 2)
    write(hex_bytes(bytes[start:end])[:])
    start = end
  }
}

///|
/// Writes a binary-safe JSONL record using lowercase hex fields.
pub fn write_jsonl_record(
  write : (BytesView) -> Unit raise CdbError,
  key : BytesView,
  value : BytesView,
) -> Unit raise CdbError {
  write(b"{\"key_hex\":\""[:])
  write_hex_chunks(write, key)
  write(b"\",\"value_hex\":\""[:])
  write_hex_chunks(write, value)
  write(b"\"}\n"[:])
}

///|
/// Result status for a single key in a batch lookup.
pub(all) enum BatchStatus {
  Hit(Array[Bytes])
  Miss
}

///|
/// Per-key result returned by batch lookup.
pub(all) struct BatchResult {
  key : Bytes
  status : BatchStatus
  probes : UInt32
}

///|
/// Looks up a single key and packages its status, values, and probe count.
pub fn Reader::lookup_batch_item(
  self : Reader,
  key : Bytes,
  all~ : Bool = false,
) -> BatchResult raise CdbError {
  let cursor = self.get_all(key[:])
  guard cursor.next() is Some(first) else {
    return { key, status: Miss, probes: cursor.probes(), }
  }
  let values : Array[Bytes] = [first]
  if all {
    while cursor.next() is Some(next_value) {
      values.push(next_value)
    }
  }
  { key, status: Hit(values), probes: cursor.probes(), }
}

///|
/// Executes batch queries in input order, returning each key's status and values.
pub fn Reader::get_batch(
  self : Reader,
  keys : Iter[Bytes],
  all~ : Bool = false,
) -> Array[BatchResult] raise CdbError {
  let results : Array[BatchResult] = []
  for key in keys {
    results.push(self.lookup_batch_item(key, all~))
  }
  results
}

///|
/// Writes a batch lookup result as one JSONL line.
pub fn write_batch_result_jsonl(
  write : (BytesView) -> Unit raise CdbError,
  result : BatchResult,
  all~ : Bool = false,
) -> Unit raise CdbError {
  if result.status is Hit([]) {
    raise InvalidState("a batch hit must include at least one value")
  }
  write(b"{\"key_hex\":\""[:])
  write_hex_chunks(write, result.key[:])
  let status = if result.status is Miss { "miss" } else { "hit" }
  write(
    @utf8.encode("\",\"status\":\"\{status}\",\"probes\":\{result.probes}")[:],
  )
  if all {
    write(b",\"values_hex\":["[:])
    if result.status is Hit(values) {
      for i, v in values {
        if i > 0 {
          write(b","[:])
        }
        write(b"\""[:])
        write_hex_chunks(write, v[:])
        write(b"\""[:])
      }
    }
    write(b"]"[:])
  } else if result.status is Hit(values) {
    write(b",\"value_hex\":\""[:])
    write_hex_chunks(write, values[0][:])
    write(b"\""[:])
  }
  write(b"}\n"[:])
}
