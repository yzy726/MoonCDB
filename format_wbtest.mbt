///|
test "word: little endian on an unaligned offset" {
  assert_eq(read_u32(b"\xAA\xCD\xAB\x34\x12\xBB", 1), 0x1234ABCDU)
}

///|
test "word: decodes all bits without sign extension" {
  assert_eq(read_u32(b"\xFF\xFF\xFF\xFF", 0), 0xFFFFFFFFU)
}

///|
test "pair: encodes a 32-bit position and count" {
  assert_eq(encode_pair(2048U, 2U), b"\x00\x08\x00\x00\x02\x00\x00\x00")
}

///|
test "pair: decodes a record header with empty value" {
  assert_eq(decode_pair(b"\x01\x00\x00\x00\x00\x00\x00\x00"), (1U, 0U))
}

///|
test "pair: roundtrips unsigned word boundaries" {
  assert_eq(
    decode_pair(encode_pair(0x80000000U, 0xFFFFFFFFU)),
    (0x80000000U, 0xFFFFFFFFU),
  )
}

///|
test "hash: empty key uses the CDB seed" {
  assert_eq(hash_key(b""[:]), 5381U)
}

///|
test "hash: a NUL is a key byte" {
  assert_eq(hash_key(b"\x00"[:]), 177573U)
}

///|
test "hash: wraps and treats high-bit bytes as unsigned" {
  assert_eq(hash_key(b"abc\x00\xFFdef"[:]), 0x2FC6C97DU)
}

///|
test "range: allows an exclusive end at the limit" {
  assert_eq(range_end(2048UL, 8UL, 2056UL), Some(2056UL))
}

///|
test "range: rejects start beyond limit even at zero length" {
  assert_eq(range_end(2057UL, 0UL, 2056UL), None)
}

///|
test "range: rejects length without overflowing" {
  assert_eq(range_end(2UL, 0xFFFFFFFFFFFFFFFFUL, max_file_size), None)
}

///|
test "word conversion: accepts largest CDB32 offset" {
  assert_eq(checked_u32(max_file_size), 0xFFFFFFFFU)
}

///|
test "word conversion: rejects an offset above CDB32" {
  let rejected = try {
    ignore(checked_u32(max_file_size + 1UL))
    false
  } catch {
    LimitExceeded(_) => true
    _ => false
  }
  assert_true(rejected)
}
