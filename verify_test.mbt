///|
fn patch_u32(bytes : Bytes, offset : Int32, value : UInt32) -> Bytes {
  let out = FixedArray::makei(bytes.length(), i => bytes[i])
  out[offset] = (value & 255U).to_byte()
  out[offset + 1] = ((value >> 8) & 255U).to_byte()
  out[offset + 2] = ((value >> 16) & 255U).to_byte()
  out[offset + 3] = ((value >> 24) & 255U).to_byte()
  Bytes::from_array(out[:])
}

///|
fn read_le32(bytes : Bytes, offset : Int32) -> UInt32 {
  bytes[offset].to_uint() |
  (bytes[offset + 1].to_uint() << 8) |
  (bytes[offset + 2].to_uint() << 16) |
  (bytes[offset + 3].to_uint() << 24)
}

///|
test "verify: wrapped probes fit the exact per-record auxiliary budget" {
  // Both hashes start at slot 3, the second entry wraps into slot 0.
  let bytes = build_pairs([(b"(a", b"v1"), (b")@", b"v2")])
  let limits = { ..@MoonCDB.VerifyLimits::default(), max_index_bytes: 24UL, }
  let verified = @MoonCDB.verify_bytes(bytes, limits~)
  assert_eq(verified.max_probe_length, 2U)
  assert_eq(verified.total_probe_steps, 3UL)
  assert_eq(@MoonCDB.stats_bytes(bytes).total_probe_steps, 3UL)
  let smaller = { ..limits, max_index_bytes: 23UL, }
  assert_true(
    (Ok(@MoonCDB.verify_bytes(bytes, limits=smaller)) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
}

///|
test "invalid verify: a wrapped probe cannot cross a hole at the table tail" {
  let bytes = build_pairs([(b"(a", b"v1"), (b")@", b"v2")])
  let off = read_le32(bytes, 76 * 8).reinterpret_as_int()
  let mut bad = patch_u32(bytes, off + 8, read_le32(bytes, off + 24))
  bad = patch_u32(bad, off + 12, read_le32(bytes, off + 28))
  bad = patch_u32(bad, off + 28, 0U)
  assert_true(
    (Ok(@MoonCDB.verify_bytes(bad)) catch { e => Err(e) })
    is Err(InvalidData(_)),
  )
}

///|
test "verify: every placement of two colliding records agrees with linear probing" {
  let bytes = build_pairs([(b"(a", b"v1"), (b")@", b"v2")])
  let table = read_le32(bytes, 76 * 8).reinterpret_as_int()
  for a in 0..<4 {
    for b in 0..<4 {
      if a == b {
        continue
      }
      let layout = Bytes::makei(bytes.length(), i => {
        if i < table {
          bytes[i]
        } else {
          let slot = (i - table) / 8
          let index = (i - table) % 8
          if slot == a {
            bytes[table + 24 + index]
          } else if slot == b {
            bytes[table + index]
          } else {
            b'\x00'
          }
        }
      })
      let actual = Ok(@MoonCDB.verify_bytes(layout)) catch { e => Err(e) }
      // Probe sequence for both records starts at 3 and wraps to 0.
      if (a == 3 && b == 0) || (b == 3 && a == 0) {
        assert_true(actual is Ok(_))
      } else {
        assert_true(actual is Err(InvalidData(_)))
      }
    }
  }
}

///|
test "verify: accepts canonical empty database" {
  let bytes = build_pairs([])
  let v = @MoonCDB.verify_bytes(bytes)
  assert_eq(v.records, 0)
  assert_eq(v.file_bytes, 2048UL)
  assert_eq(v.data_bytes, 0UL)
  assert_eq(v.index_bytes, 0UL)
  assert_eq(v.total_slots, 0UL)
  assert_eq(v.occupied_slots, 0UL)
  assert_eq(v.non_empty_buckets, 0)
  assert_eq(v.max_probe_length, 0U)
}

///|
test "verify: accepts multi-record database with duplicates and collisions" {
  let bytes = build_pairs([
    (b"(a", b"v1"),
    (b")@", b"v2"),
    (b"(a", b"v3"),
    (b"", b""),
    (b"\x00\xff\n", b"bin\x00val"),
  ])
  let v = @MoonCDB.verify_bytes(bytes)
  assert_eq(v.records, 5)
  assert_eq(v.occupied_slots, 5UL)
  assert_eq(v.total_slots, 10UL)
  assert_true(v.max_probe_length >= 2U)
  assert_true(v.total_probe_steps >= 5UL)
}

///|
test "stats: reports bucket occupancy and probe metrics" {
  let bytes = build_pairs([
    (b"(a", b"1"),
    (b")@", b"2"),
    (b"(a", b"3"),
    (b"alpha", b"4"),
    (b"beta", b"5"),
  ])
  let s = @MoonCDB.stats_bytes(bytes)
  assert_eq(s.file_bytes, bytes.length().to_uint64())
  assert_eq(s.occupied_slots, 5UL)
  assert_eq(s.total_slots, 10UL)
  assert_true(s.non_empty_buckets >= 2)
  assert_true(s.max_bucket_slots >= 6U)
  assert_true(s.max_probe_length >= 2U)
}

///|
test "stats: empty database has zero slots and zero probes" {
  let s = @MoonCDB.stats_bytes(build_pairs([]))
  assert_eq(s.file_bytes, 2048UL)
  assert_eq(s.data_bytes, 0UL)
  assert_eq(s.index_bytes, 0UL)
  assert_eq(s.total_slots, 0UL)
  assert_eq(s.occupied_slots, 0UL)
  assert_eq(s.non_empty_buckets, 0)
  assert_eq(s.min_non_empty_bucket_slots, 0U)
  assert_eq(s.max_probe_length, 0U)
}

///|
test "invalid verify: detects duplicate index reference to same record" {
  let bytes = build_pairs([(b"(a", b"1"), (b")@", b"2")])
  // Both keys collide to the same bucket. Find that bucket and duplicate the first occupied slot into the second.
  let mut target_bucket = -1
  for b in 0..<256 {
    if read_le32(bytes, b * 8 + 4) > 0U {
      target_bucket = b
      break
    }
  }
  let table_off = read_le32(bytes, target_bucket * 8).reinterpret_as_int()
  let slots = read_le32(bytes, target_bucket * 8 + 4).reinterpret_as_int()
  let mut first_pos = 0U
  let mut first_hash = 0U
  let mut patched = bytes
  let mut seen = 0
  for s in 0..<slots {
    let off = table_off + s * 8
    let pos = read_le32(bytes, off + 4)
    if pos != 0U {
      if seen == 0 {
        first_hash = read_le32(bytes, off)
        first_pos = pos
      } else {
        patched = patch_u32(patched, off, first_hash)
        patched = patch_u32(patched, off + 4, first_pos)
      }
      seen += 1
    }
  }
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects unindexed missing data record" {
  let bytes = build_pairs([(b"alpha", b"1"), (b"beta", b"2")])
  // Zero out one occupied slot so one data record becomes unindexed.
  let mut patched = bytes
  let mut cleared = false
  for b in 0..<256 {
    let slots = read_le32(bytes, b * 8 + 4).reinterpret_as_int()
    if slots > 0 && !cleared {
      let table_off = read_le32(bytes, b * 8).reinterpret_as_int()
      for s in 0..<slots {
        let off = table_off + s * 8
        if read_le32(bytes, off + 4) != 0U {
          patched = patch_u32(patched, off, 0U)
          patched = patch_u32(patched, off + 4, 0U)
          cleared = true
          break
        }
      }
    }
  }
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects slot hash mismatch against actual key" {
  let bytes = build_pairs([(b"a", b"v")])
  // Bucket for "a" is at header index 196 (offset 1568), table at 2058, 2 slots.
  let table_off = read_le32(bytes, 196 * 8).reinterpret_as_int()
  let mut patched = bytes
  for s in 0..<2 {
    let off = table_off + s * 8
    if read_le32(bytes, off + 4) != 0U {
      // Corrupt upper bits of hash while keeping low 8 bits (bucket number) unchanged.
      let h = read_le32(bytes, off)
      patched = patch_u32(patched, off, h ^ 0x100U)
    }
  }
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects slot hash pointing to wrong bucket" {
  let bytes = build_pairs([(b"a", b"v")])
  let table_off = read_le32(bytes, 196 * 8).reinterpret_as_int()
  let mut patched = bytes
  for s in 0..<2 {
    let off = table_off + s * 8
    if read_le32(bytes, off + 4) != 0U {
      let h = read_le32(bytes, off)
      patched = patch_u32(patched, off, h ^ 1U)
    }
  }
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects slot referencing non-record offset" {
  let bytes = build_pairs([(b"a", b"v")])
  let table_off = read_le32(bytes, 196 * 8).reinterpret_as_int()
  let mut patched = bytes
  for s in 0..<2 {
    let off = table_off + s * 8
    if read_le32(bytes, off + 4) != 0U {
      // Shift record offset by 1 byte inside data region.
      patched = patch_u32(patched, off + 4, 2049U)
    }
  }
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects unreachable slot separated by empty slot" {
  let bytes = build_pairs([(b"a", b"v")])
  // Bucket 196 has 2 slots; swap the occupied slot with the empty slot so it is unreachable from home slot.
  let table_off = read_le32(bytes, 196 * 8).reinterpret_as_int()
  let h0 = read_le32(bytes, table_off)
  let p0 = read_le32(bytes, table_off + 4)
  let h1 = read_le32(bytes, table_off + 8)
  let p1 = read_le32(bytes, table_off + 12)
  let mut patched = patch_u32(bytes, table_off, h1)
  patched = patch_u32(patched, table_off + 4, p1)
  patched = patch_u32(patched, table_off + 8, h0)
  patched = patch_u32(patched, table_off + 12, p0)
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects empty bucket when data has records for it" {
  let bytes = build_pairs([(b"a", b"v")])
  // Zero slot count of bucket 196 in header.
  let patched = patch_u32(bytes, 196 * 8 + 4, 0U)
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects truncated data record before data_end" {
  let bytes = build_pairs([(b"a", b"v")])
  // Corrupt key_len of record at 2048 so it extends past data_end (2058).
  let patched = patch_u32(bytes, 2048, 999U)
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: enforces auxiliary index budget" {
  let bytes = build_pairs([(b"a", b"1"), (b"b", b"2"), (b"c", b"3")])
  let limits : @MoonCDB.VerifyLimits = {
    ..@MoonCDB.VerifyLimits::default(),
    max_index_bytes: 16UL,
  }
  let res = Ok(@MoonCDB.verify_bytes(bytes, limits~)) catch { e => Err(e) }
  assert_true(res is Err(LimitExceeded(_)))
}

///|
test "invalid verify: enforces max_records limit" {
  let bytes = build_pairs([(b"a", b"1"), (b"b", b"2")])
  let limits : @MoonCDB.VerifyLimits = {
    ..@MoonCDB.VerifyLimits::default(),
    max_records: 1,
  }
  let res = Ok(@MoonCDB.verify_bytes(bytes, limits~)) catch { e => Err(e) }
  assert_true(res is Err(LimitExceeded(_)))
}

///|
test "invalid verify: enforces max_key_bytes and max_value_bytes" {
  let bytes = build_pairs([(b"abcd", b"12345")])
  let key_lim : @MoonCDB.VerifyLimits = {
    ..@MoonCDB.VerifyLimits::default(),
    max_key_bytes: 3,
  }
  let val_lim : @MoonCDB.VerifyLimits = {
    ..@MoonCDB.VerifyLimits::default(),
    max_value_bytes: 4,
  }
  assert_true(
    (Ok(@MoonCDB.verify_bytes(bytes, limits=key_lim)) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
  assert_true(
    (Ok(@MoonCDB.verify_bytes(bytes, limits=val_lim)) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
}

///|
test "invalid verify: rejects negative limits" {
  let limits : @MoonCDB.VerifyLimits = {
    ..@MoonCDB.VerifyLimits::default(),
    max_records: -1,
  }
  let res = Ok(@MoonCDB.verify_bytes(build_pairs([]), limits~)) catch {
    e => Err(e)
  }
  assert_true(res is Err(InvalidState(_)))
}

///|
test "verify: accepts deterministic multi-hundred-record database and matches stats" {
  let pairs : Array[(Bytes, Bytes)] = []
  for i in 0..<250 {
    pairs.push((@utf8.encode("item-\{i}"), @utf8.encode("payload-\{i % 7}")))
  }
  let bytes = build_pairs(pairs)
  let v = @MoonCDB.verify_bytes(bytes)
  let s = @MoonCDB.stats_bytes(bytes)
  assert_eq(v.records, 250)
  assert_eq(v.file_bytes, s.file_bytes)
  assert_eq(v.data_bytes, s.data_bytes)
  assert_eq(v.index_bytes, s.index_bytes)
  assert_eq(v.total_slots, s.total_slots)
  assert_eq(v.occupied_slots, s.occupied_slots)
  assert_eq(v.max_probe_length, s.max_probe_length)
  assert_eq(v.total_probe_steps, s.total_probe_steps)
}

///|
test "verify: accepts large key exceeding single 64 KiB transfer chunk" {
  let big_key = Bytes::make(70000, b'k')
  let bytes = build_pairs([(big_key, b"ok")])
  let v = @MoonCDB.verify_bytes(bytes)
  assert_eq(v.records, 1)
  assert_eq(v.occupied_slots, 1UL)
}

///|
test "invalid verify: enforces max_read_bytes budget" {
  let bytes = build_pairs([(b"alpha", b"123456"), (b"beta", b"7890")])
  let limits : @MoonCDB.VerifyLimits = {
    ..@MoonCDB.VerifyLimits::default(),
    max_read_bytes: 8UL,
  }
  let res = Ok(@MoonCDB.verify_bytes(bytes, limits~)) catch { e => Err(e) }
  assert_true(res is Err(LimitExceeded(_)))
}

///|
test "invalid verify: detects corrupted bucket table offset in header" {
  let bytes = build_pairs([(b"a", b"v")])
  let patched = patch_u32(bytes, 196 * 8, 999999U)
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid verify: detects extra trailing bytes inside data region" {
  let bytes = build_pairs([(b"a", b"v")])
  // Record at 2048 ends at 2058; shorten value_len from 1 to 0 so 1 garbage byte remains before data_end.
  let patched = patch_u32(bytes, 2052, 0U)
  let res = Ok(@MoonCDB.verify_bytes(patched)) catch { e => Err(e) }
  assert_true(res is Err(InvalidData(_)))
}

///|
test "invalid stats: rejects truncated header and read budget exceeded" {
  assert_true(
    (Ok(@MoonCDB.stats_bytes(b"short")) catch { e => Err(e) })
    is Err(InvalidData(_)),
  )
  let bytes = build_pairs([(b"a", b"1"), (b"b", b"2")])
  let lim : @MoonCDB.ReadLimits = {
    ..@MoonCDB.ReadLimits::default(),
    max_read_bytes: 4UL,
  }
  assert_true(
    (Ok(@MoonCDB.stats_bytes(bytes, limits=lim)) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
}
