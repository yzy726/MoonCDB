///|
fn build_spooled_pairs(
  pairs : Array[(Bytes, Bytes)],
  limits~ : @MoonCDB.SpoolBuildLimits = @MoonCDB.SpoolBuildLimits::default(),
) -> (Bytes, @MoonCDB.SpoolBuildStats, @MoonCDB.MemorySpool) raise @MoonCDB.CdbError {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new(max_bytes=limits.max_spool_bytes)
  let stats = @MoonCDB.build_spooled(
    pairs.iter().map(p => { key: p.0, value: p.1, }),
    out,
    spool,
    limits~,
  )
  (out.bytes(), stats, spool)
}

///|
test "spool: canonical empty file matches in-memory builder" {
  let (bytes, stats, spool) = build_spooled_pairs([])
  assert_eq(bytes, build_pairs([]))
  assert_eq(stats.records, 0)
  assert_eq(stats.bytes, 2048UL)
  assert_true(spool.is_cleaned())
}

///|
test "spool: output is byte-for-byte identical to Builder across collisions and duplicates" {
  let pairs : Array[(Bytes, Bytes)] = [
    (b"(a", b"first"),
    (b")@", b"collide"),
    (b"(a", b"second"),
    (b"", b""),
    (b"\x00\xff\n", b"raw\x00bytes"),
  ]
  let (spooled, stats, spool) = build_spooled_pairs(pairs)
  let regular = build_pairs(pairs)
  assert_eq(spooled, regular)
  assert_eq(stats.records, 5)
  assert_true(spool.is_cleaned())
  let v = @MoonCDB.verify_bytes(spooled)
  assert_eq(v.records, 5)
}

///|
test "spool: spills to store under tight index memory budget and stays byte-identical" {
  let pairs : Array[(Bytes, Bytes)] = []
  for i in 0..<400 {
    let k = @utf8.encode("key-\{i}")
    let v = @utf8.encode("val-\{i}")
    pairs.push((k, v))
  }
  // Small max_index_bytes forces frequent spilling into MemorySpool while
  // still leaving room for each single bucket's hash table.
  let limits : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 1024UL,
    max_spool_bytes: 65536UL,
  }
  let (spooled, stats, spool) = build_spooled_pairs(pairs, limits~)
  let regular = build_pairs(pairs)
  assert_eq(spooled, regular)
  assert_true(stats.spooled_bytes > 0UL)
  assert_true(spool.peak_bytes() > 0UL)
  assert_true(spool.is_cleaned())
  let v = @MoonCDB.verify_bytes(spooled)
  assert_eq(v.records, 400)
}

///|
test "spool: single hot bucket spills and verifies cleanly" {
  // All identical keys land in one single bucket.
  let pairs : Array[(Bytes, Bytes)] = []
  for i in 0..<300 {
    pairs.push((b"hot-key", @utf8.encode("v\{i}")))
  }
  let (spooled, stats, spool) = build_spooled_pairs(pairs)
  assert_eq(spooled, build_pairs(pairs))
  assert_eq(stats.buckets, 1)
  assert_eq(stats.max_bucket_slots, 600)
  assert_true(stats.spooled_bytes > 0UL)
  assert_true(spool.is_cleaned())
  let v = @MoonCDB.verify_bytes(spooled)
  assert_eq(v.records, 300)
}

///|
test "invalid spool: single bucket exceeding max_index_bytes reports bucket number" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  // 2 entries in one bucket need 2 * 16 = 32 bytes; allow only 16 bytes (1 entry).
  let limits : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 16UL,
  }
  let builder = @MoonCDB.SpoolBuilder::new(out, spool, limits~)
  builder.add(b"same"[:], b"1"[:])
  let res = Ok(builder.add(b"same"[:], b"2"[:])) catch { e => Err(e) }
  match res {
    Err(LimitExceeded(msg)) => assert_true(msg.contains("bucket"))
    _ => fail("expected LimitExceeded with bucket diagnostic")
  }
  builder.abort()
  assert_true(spool.is_cleaned())
}

///|
test "invalid spool: exceeding max_spool_bytes fails and cleans up" {
  let pairs : Array[(Bytes, Bytes)] = []
  for i in 0..<60 {
    pairs.push((@utf8.encode("k\{i}"), b"v"))
  }
  let limits : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 256UL,
    max_spool_bytes: 32UL,
  }
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new(max_bytes=32UL)
  let res = Ok(
    @MoonCDB.build_spooled(
      pairs.iter().map(p => { key: p.0, value: p.1, }),
      out,
      spool,
      limits~,
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(res is Err(LimitExceeded(_)))
  assert_true(spool.is_cleaned())
}

///|
test "invalid spool: rejects negative limits and non-empty output" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let neg : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_records: -1,
  }
  assert_true(
    (Ok(@MoonCDB.SpoolBuilder::new(out, spool, limits=neg)) catch {
      e => Err(e)
    })
    is Err(InvalidState(_)),
  )
  out.write_at(0UL, b"x"[:])
  assert_true(
    (Ok(@MoonCDB.SpoolBuilder::new(out, spool)) catch { e => Err(e) })
    is Err(InvalidState(_)),
  )
}

///|
test "invalid spool: rejects key, value, record, and file limits" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let lim : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_key_bytes: 2,
    max_value_bytes: 3,
    max_records: 1,
  }
  let b = @MoonCDB.SpoolBuilder::new(out, spool, limits=lim)
  assert_true(
    (Ok(b.add(b"abc"[:], b"1"[:])) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
  assert_true(
    (Ok(b.add(b"a"[:], b"1234"[:])) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
  b.add(b"a"[:], b"1"[:])
  assert_true(
    (Ok(b.add(b"b"[:], b"2"[:])) catch { e => Err(e) }) is Err(LimitExceeded(_)),
  )
  ignore(b.finish())
  assert_true((Ok(b.finish()) catch { e => Err(e) }) is Err(InvalidState(_)))
}

///|
test "invalid spool: rejects index probe limit" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let lim : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_probes: 2UL,
  }
  let b = @MoonCDB.SpoolBuilder::new(out, spool, limits=lim)
  b.add(b"dup"[:], b"1"[:])
  b.add(b"dup"[:], b"2"[:])
  let res = Ok(b.finish()) catch { e => Err(e) }
  assert_true(res is Err(LimitExceeded(_)))
  assert_true(spool.is_cleaned())
}

///|
test "invalid spool: MemorySpool rejects out-of-range bucket indices" {
  let spool = @MoonCDB.MemorySpool::new()
  assert_true(
    (Ok(spool.append_bucket(-1, b"12345678"[:])) catch { e => Err(e) })
    is Err(InvalidState(_)),
  )
  assert_true(
    (Ok(spool.append_bucket(256, b"12345678"[:])) catch { e => Err(e) })
    is Err(InvalidState(_)),
  )
  assert_true(
    (Ok(spool.read_bucket(0, 0UL, -1)) catch { e => Err(e) }) is Err(Io(_)),
  )
}

///|
test "spool: handles zero-length keys and values under spilling" {
  let pairs : Array[(Bytes, Bytes)] = []
  for _i in 0..<20 {
    pairs.push((b"", b""))
  }
  let limits : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 512UL,
  }
  let (spooled, stats, _) = build_spooled_pairs(pairs, limits~)
  assert_eq(spooled, build_pairs(pairs))
  assert_eq(stats.records, 20)
  let reader = @MoonCDB.Reader::from_bytes(spooled)
  let cur = reader.get_all(b""[:])
  let mut count = 0
  while cur.next() is Some(v) {
    assert_eq(v, b"")
    count += 1
  }
  assert_eq(count, 20)
}

///|
test "spool: peak_index_bytes stays bounded well below total record payload size" {
  let pairs : Array[(Bytes, Bytes)] = []
  let payload = Bytes::make(512, b'x')
  for i in 0..<300 {
    pairs.push((@utf8.encode("rec-\{i}"), payload))
  }
  let limits : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 2048UL,
    max_spool_bytes: 65536UL,
  }
  let (spooled, stats, _) = build_spooled_pairs(pairs, limits~)
  assert_true(stats.bytes > 150000UL)
  assert_true(stats.peak_index_bytes <= 2048UL)
  assert_eq(@MoonCDB.verify_bytes(spooled).records, 300)
}

///|
test "invalid spool: rejects max_file_bytes smaller than header" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let lim : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_file_bytes: 1000UL,
  }
  assert_true(
    (Ok(@MoonCDB.SpoolBuilder::new(out, spool, limits=lim)) catch {
      e => Err(e)
    })
    is Err(LimitExceeded(_)),
  )
}

///|
test "invalid spool: add after abort fails with InvalidState" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let b = @MoonCDB.SpoolBuilder::new(out, spool)
  b.abort()
  assert_true(spool.is_cleaned())
  assert_true(
    (Ok(b.add(b"a"[:], b"b"[:])) catch { e => Err(e) }) is Err(InvalidState(_)),
  )
}

///|
test "invalid spool: detects corrupt non-8-byte-aligned spool length" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let b = @MoonCDB.SpoolBuilder::new(out, spool)
  b.add(b"a"[:], b"v"[:])
  // Inject 3 garbage bytes into bucket 196 (hash("a") & 255 == 196).
  spool.append_bucket(196, b"bad"[:])
  let res = Ok(b.finish()) catch { e => Err(e) }
  assert_true(res is Err(Io(_)))
  assert_true(spool.is_cleaned())
}

///|
test "spool: a full-size table and its buffered tail share the index budget" {
  let pairs = [(b"a", b"1"), (b"a", b"2"), (b"a", b"3"), (b"a", b"4")]
  let limits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 64UL,
  }
  let (bytes, stats, _) = build_spooled_pairs(pairs, limits~)
  assert_eq(stats.peak_index_bytes, 64UL)
  assert_eq(bytes, build_pairs(pairs))
}

///|
test "invalid spool: reject a whole extra slot in an otherwise aligned store" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let builder = @MoonCDB.SpoolBuilder::new(out, spool)
  builder.add(b"a"[:], b"v"[:])
  spool.append_bucket(196, b"\xc4\x00\x00\x00\x00\x08\x00\x00"[:])
  assert_true((Ok(builder.finish()) catch { e => Err(e) }) is Err(Io(_)))
  assert_true(spool.is_cleaned())
}

///|
test "invalid spool: iterator helper releases storage on rejected record" {
  let out = @MoonCDB.MemoryOutput::new()
  let spool = @MoonCDB.MemorySpool::new()
  let limits = { ..@MoonCDB.SpoolBuildLimits::default(), max_records: 0, }
  let rows : Array[@MoonCDB.Record] = [{ key: b"a", value: b"v", }]
  let res = Ok(@MoonCDB.build_spooled(rows.iter(), out, spool, limits~)) catch {
    e => Err(e)
  }
  assert_true(res is Err(LimitExceeded(_)))
  assert_true(spool.is_cleaned())
}
