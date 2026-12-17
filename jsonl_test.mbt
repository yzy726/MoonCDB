///|
fn jsonl_from_bytes(
  data : Bytes,
  chunk_size~ : Int32 = 17,
  limits~ : @MoonCDB.BuildLimits = @MoonCDB.BuildLimits::default(),
) -> @MoonCDB.JsonlReader raise @MoonCDB.CdbError {
  let mut pos = 0
  @MoonCDB.JsonlReader::new(
    max_len => {
      if pos >= data.length() {
        return b""
      }
      let n = chunk_size.min(max_len).min(data.length() - pos)
      let slice = data[pos:pos + n].to_owned()
      pos += n
      slice
    },
    limits~,
  )
}

///|
test "hex: encode and decode roundtrip arbitrary binary bytes" {
  let raw = b"\x00\x01\x0a\x7f\x80\xfe\xff"
  let encoded = @MoonCDB.encode_hex(raw[:])
  assert_eq(encoded, "00010a7f80feff")
  assert_eq(@MoonCDB.decode_hex(encoded[:]), raw)
  assert_eq(@MoonCDB.decode_hex("00FFaB"[:]), b"\x00\xff\xab")
  assert_eq(@MoonCDB.decode_hex(""[:]), b"")
}

///|
test "invalid hex: rejects odd length, bad chars, and byte limit" {
  assert_true(
    (Ok(@MoonCDB.decode_hex("abc"[:])) catch { e => Err(e) })
    is Err(InvalidData(_)),
  )
  assert_true(
    (Ok(@MoonCDB.decode_hex("zz"[:])) catch { e => Err(e) })
    is Err(InvalidData(_)),
  )
  assert_true(
    (Ok(@MoonCDB.decode_hex("010203"[:], max_bytes=2)) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
  assert_true(
    (Ok(@MoonCDB.decode_hex(""[:], max_bytes=-1)) catch { e => Err(e) })
    is Err(InvalidState(_)),
  )
}

///|
test "jsonl: roundtrips arbitrary binary records via hex fields" {
  let pairs : Array[(Bytes, Bytes)] = [
    (b"\x00\xff\n", b"a->\x00\xff\r\n"),
    (b"", b""),
    (b"domain/tcp", b"53"),
  ]
  let buf = @buffer.Buffer(size_hint=128)
  for pair in pairs {
    @MoonCDB.write_jsonl_record(v => buf.write_bytes(v), pair.0[:], pair.1[:])
  }
  let reader = jsonl_from_bytes(buf.to_bytes(), chunk_size=7)
  for pair in pairs {
    guard reader.next() is Some(rec) else { fail("missing jsonl record") }
    assert_eq((rec.key, rec.value), pair)
  }
  assert_true(reader.next() is None)
}

///|
test "jsonl: parses UTF-8 key/value strings with escapes and blank lines" {
  let text = "\n  {\"key\": \"line1\\n\\t\\\"q\\\\\", \"value\": \"ok\\u0041\"}\r\n\r\n{\"key_hex\":\"61\",\"value\":\"b\"}\n"
  let reader = jsonl_from_bytes(@utf8.encode(text[:]), chunk_size=11)
  guard reader.next() is Some(r1) else { fail("missing r1") }
  assert_eq(r1.key, b"line1\n\t\"q\\")
  assert_eq(r1.value, b"okA")
  guard reader.next() is Some(r2) else { fail("missing r2") }
  assert_eq(r2.key, b"a")
  assert_eq(r2.value, b"b")
  assert_true(reader.next() is None)
}

///|
test "jsonl: next_key reads batch query keys with or without values" {
  let text = "{\"key\":\"alpha\"}\n{\"key_hex\":\"00ff\"}\n"
  let reader = jsonl_from_bytes(@utf8.encode(text[:]))
  assert_eq(reader.next_key(), Some(b"alpha"))
  assert_eq(reader.next_key(), Some(b"\x00\xff"))
  assert_eq(reader.next_key(), None)
}

///|
test "invalid jsonl: rejects malformed objects, duplicate/unknown/missing fields" {
  let bad_inputs : Array[String] = [
    "[]\n", "{\"key\":\"a\"}\n", "{\"value\":\"v\"}\n", "{\"key\":\"a\",\"key_hex\":\"61\",\"value\":\"v\"}\n",
    "{\"key\":\"a\",\"value\":\"v\",\"extra\":\"x\"}\n", "{\"key_hex\":\"f\",\"value\":\"v\"}\n",
    "{\"key\":\"unterminated\n", "{\"key\":\"\\q\",\"value\":\"v\"}\n", "{\"key\":\"a\",\"value\":\"v\"} trailing\n",
  ]
  for input in bad_inputs {
    let reader = jsonl_from_bytes(@utf8.encode(input[:]))
    let res = Ok(reader.next()) catch { e => Err(e) }
    assert_true(res is Err(InvalidData(_)))
  }
}

///|
test "invalid jsonl: enforces field byte limits and negative limits" {
  let lim : @MoonCDB.BuildLimits = {
    ..@MoonCDB.BuildLimits::default(),
    max_key_bytes: 2,
    max_value_bytes: 2,
  }
  let r1 = jsonl_from_bytes(
    @utf8.encode("{\"key\":\"abc\",\"value\":\"1\"}\n"),
    limits=lim,
  )
  assert_true((Ok(r1.next()) catch { e => Err(e) }) is Err(LimitExceeded(_)))
  let r2 = jsonl_from_bytes(
    @utf8.encode("{\"key_hex\":\"010203\",\"value\":\"1\"}\n"),
    limits=lim,
  )
  assert_true((Ok(r2.next()) catch { e => Err(e) }) is Err(LimitExceeded(_)))
  let neg : @MoonCDB.BuildLimits = {
    ..@MoonCDB.BuildLimits::default(),
    max_key_bytes: -1,
  }
  assert_true(
    (Ok(@MoonCDB.JsonlReader::new(_ => b"", limits=neg)) catch { e => Err(e) })
    is Err(InvalidState(_)),
  )
}

///|
test "batch: preserves input order, misses, and multi-value hits" {
  let bytes = build_pairs([(b"k1", b"v1"), (b"k1", b"v2"), (b"k2", b"v3")])
  let reader = @MoonCDB.Reader::from_bytes(bytes)
  let keys : Array[Bytes] = [b"k2", b"missing", b"k1"]
  let single = reader.get_batch(keys.iter(), all=false)
  assert_eq(single.length(), 3)
  assert_true(single[0].status is Hit([b"v3"]))
  assert_true(single[1].status is Miss)
  assert_true(single[2].status is Hit([b"v1"]))

  let multi = reader.get_batch(keys.iter(), all=true)
  assert_true(multi[2].status is Hit([b"v1", b"v2"]))

  let out = @buffer.Buffer(size_hint=128)
  for item in multi {
    @MoonCDB.write_batch_result_jsonl(v => out.write_bytes(v), item, all=true)
  }
  let text = @utf8.decode_lossy(out.to_bytes()[:])
  assert_true(text.contains("\"status\":\"hit\""))
  assert_true(text.contains("\"status\":\"miss\""))
  assert_true(text.contains("\"values_hex\":[\"7631\",\"7632\"]"))
}

///|
test "jsonl: handles all standard JSON escape sequences and empty file" {
  let empty = jsonl_from_bytes(b"")
  assert_true(empty.next() is None)
  let text = "{\"key\":\"\\\"\\\\\\/\\b\\f\\n\\r\\t\",\"value\":\"\"}\n"
  let r = jsonl_from_bytes(@utf8.encode(text[:]))
  guard r.next() is Some(rec) else { fail("missing escaped record") }
  assert_eq(rec.key, b"\"\\/\x08\x0c\n\r\t")
  assert_eq(rec.value, b"")
  assert_true(r.next() is None)
}

///|
test "jsonl: escaped supplementary characters match their UTF-8 key" {
  let r = jsonl_from_bytes(
    b"{\"key\":\"\\ud83d\\ude80\",\"value\":\"\\u0000\"}\n",
    chunk_size=1,
  )
  guard r.next() is Some(rec) else { fail("missing record") }
  assert_eq(rec.key, b"\xf0\x9f\x9a\x80")
  assert_eq(rec.value, b"\x00")
}

///|
test "invalid jsonl: reject malformed UTF-8 and unpaired surrogates in text fields" {
  for
    input in [
      b"{\"key\":\"\xff\"}", b"{\"key\":\"\\ud800\"}", b"{\"key\":\"\\ud800\\u0041\"}",
      b"{\"key\":\"\\udfff\"}",
    ] {
    let r = jsonl_from_bytes(input)
    assert_true((Ok(r.next_key()) catch { e => Err(e) }) is Err(InvalidData(_)))
  }
}

///|
test "jsonl: record and all-match writers bound every transfer to 64 KiB" {
  let big = Bytes::make(70000, b'\xff')
  let output = @buffer.Buffer(size_hint=16)
  let mut largest = 0
  let write = fn(bytes : BytesView) -> Unit raise @MoonCDB.CdbError {
    largest = largest.max(bytes.length())
    if largest > 65536 {
      raise Io("oversized JSONL write")
    }
    output.write_bytes(bytes)
  }
  @MoonCDB.write_jsonl_record(write, big[:], big[:])
  let r = jsonl_from_bytes(output.to_bytes(), chunk_size=4096)
  guard r.next() is Some(rec) else { fail("missing large record") }
  assert_true(rec.key == big && rec.value == big)
  @MoonCDB.write_batch_result_jsonl(
    write,
    { key: big, status: Hit([big, big]), probes: 2U, },
    all=true,
  )
  assert_true(largest <= 65536)
}

///|
test "jsonl: tolerates file without trailing newline" {
  let r = jsonl_from_bytes(b"{\"key\":\"k\",\"value\":\"v\"}")
  guard r.next() is Some(rec) else { fail("missing record") }
  assert_eq((rec.key, rec.value), (b"k", b"v"))
  assert_true(r.next() is None)
}

///|
test "invalid jsonl: rejects unescaped control characters and truncated unicode escape" {
  let r1 = jsonl_from_bytes(b"{\"key\":\"a\x01b\",\"value\":\"v\"}\n")
  assert_true((Ok(r1.next()) catch { e => Err(e) }) is Err(InvalidData(_)))
  let r2 = jsonl_from_bytes(b"{\"key\":\"\\u12\",\"value\":\"v\"}\n")
  assert_true((Ok(r2.next()) catch { e => Err(e) }) is Err(InvalidData(_)))
}

///|
test "invalid jsonl: closes reader after error and returns None subsequently" {
  let r = jsonl_from_bytes(b"not-json\n{\"key\":\"a\",\"value\":\"b\"}\n")
  assert_true((Ok(r.next()) catch { e => Err(e) }) is Err(InvalidData(_)))
  assert_true(r.next() is None)
}

///|
test "batch: empty key list returns empty result array" {
  let reader = @MoonCDB.Reader::from_bytes(build_pairs([(b"a", b"1")]))
  let keys : Array[Bytes] = []
  assert_eq(reader.get_batch(keys.iter()).length(), 0)
}

///|
test "batch: single-value JSONL output formats hit and miss cleanly" {
  let reader = @MoonCDB.Reader::from_bytes(
    build_pairs([(b"a", b"1"), (b"a", b"2")]),
  )
  let keys : Array[Bytes] = [b"a", b"z"]
  let res = reader.get_batch(keys.iter(), all=false)
  let out = @buffer.Buffer(size_hint=128)
  for item in res {
    @MoonCDB.write_batch_result_jsonl(v => out.write_bytes(v), item, all=false)
  }
  let text = @utf8.decode_lossy(out.to_bytes()[:])
  assert_true(text.contains("\"key_hex\":\"61\",\"status\":\"hit\""))
  assert_true(text.contains("\"value_hex\":\"31\""))
  assert_true(text.contains("\"key_hex\":\"7a\",\"status\":\"miss\""))
}
