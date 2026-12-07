///|
/// An operation failed because of malformed data, I/O, a limit, or misuse.
pub(all) suberror CdbError {
  InvalidData(String)
  Io(String)
  LimitExceeded(String)
  InvalidState(String)
}

///|
/// Describes the failure without including key or value bytes.
pub fn CdbError::message(self : CdbError) -> String {
  match self {
    InvalidData(detail) => "invalid CDB data: \{detail}"
    Io(detail) => "I/O error: \{detail}"
    LimitExceeded(detail) => "limit exceeded: \{detail}"
    InvalidState(detail) => "invalid state: \{detail}"
  }
}

///|
let bucket_count : Int32 = 256

///|
let pair_size : Int32 = 8

///|
let header_size : Int32 = 2048

///|
let max_file_size : UInt64 = 0xFFFFFFFFUL

///|
fn read_u32(bytes : Bytes, offset : Int32) -> UInt32 {
  bytes[offset].to_uint() |
  (bytes[offset + 1].to_uint() << 8) |
  (bytes[offset + 2].to_uint() << 16) |
  (bytes[offset + 3].to_uint() << 24)
}

///|
fn u32_byte(word : UInt32, byte_index : Int32) -> Byte {
  (word >> (byte_index * 8)).to_byte()
}

///|
fn encode_pair(left : UInt32, right : UInt32) -> Bytes {
  Bytes::makei(pair_size, index => {
    if index < 4 {
      u32_byte(left, index)
    } else {
      u32_byte(right, index - 4)
    }
  })
}

///|
fn decode_pair(bytes : Bytes, offset~ : Int32 = 0) -> (UInt32, UInt32) {
  (read_u32(bytes, offset), read_u32(bytes, offset + 4))
}

///|
fn hash_key(key : BytesView) -> UInt32 {
  let mut hash = 5381U
  for byte in key {
    hash = (hash * 33U) ^ byte.to_uint()
  }
  hash
}

///|
fn range_end(start : UInt64, length : UInt64, limit : UInt64) -> UInt64? {
  if start > limit || length > limit - start {
    None
  } else {
    Some(start + length)
  }
}

///|
fn checked_u32(value : UInt64) -> UInt32 raise CdbError {
  if value > max_file_size {
    raise LimitExceeded("CDB32 offset or length")
  }
  value.to_uint()
}
