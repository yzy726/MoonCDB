///|
fn make_records_iter(
  pairs : Array[(Bytes, Bytes)],
) -> () -> @MoonCDB.Record? raise @MoonCDB.CdbError {
  let mut idx = 0
  fn() -> @MoonCDB.Record? raise @MoonCDB.CdbError {
    if idx < 0 {
      raise InvalidState("impossible")
    }
    if idx >= pairs.length() {
      None
    } else {
      let (key, value) = pairs[idx]
      idx += 1
      Some({ key, value, })
    }
  }
}

///|
fn read_all_bytes(path : StringView) -> Bytes raise @MoonCDB.CdbError {
  let f = File::open(path)
  errdefer ignore(raw_close(f.handle))
  let size = f.size().to_int()
  let data = f.read(size)
  f.close()
  data
}

///|
test "native spool: enforces max_open_files LRU budget and cleans up" {
  let path = test_path()
  defer discard_path(path[:])
  let spool = FileSpool::new(".", max_open_files=2, max_bytes=1048576UL)
  let spool_dir = spool.directory()
  let limits : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 512UL,
    max_spool_bytes: 1048576UL,
  }
  let pairs : Array[(Bytes, Bytes)] = []
  for i in 0..<250 {
    pairs.push((@utf8.encode("k-\{i}"), @utf8.encode("v-\{i}")))
  }
  let mut built_records = 0
  let mut built_spooled = 0UL
  write_new_file(path[:], output => {
    let builder = @MoonCDB.SpoolBuilder::new(output, spool, limits~)
    for pair in pairs {
      builder.add(pair.0[:], pair.1[:])
    }
    let stats = builder.finish()
    built_records = stats.records
    built_spooled = stats.spooled_bytes
  })
  assert_eq(built_records, 250)
  assert_true(built_spooled > 0UL)
  assert_true(spool.peak_open_files() <= 2)
  assert_true(spool.peak_bytes() > 0UL)
  // Verify spool directory was removed by cleanup.
  assert_true(raw_dir_remove(@utf8.encode(spool_dir[:])) < 0)
  // Verify built DB passes full verify and exact lookups.
  let db = File::open(path[:])
  let v = @MoonCDB.verify(db)
  assert_eq(v.records, 250)
  let reader = @MoonCDB.Reader::open(db)
  assert_eq(reader.get(b"k-0"[:]), Some(b"v-0"))
  assert_eq(reader.get(b"k-249"[:]), Some(b"v-249"))
  db.close()
}

///|
test "invalid native spool: rejects max_open_files < 1 and disk budget exceeded" {
  assert_true(
    (Ok(FileSpool::new(".", max_open_files=0)) catch { e => Err(e) })
    is Err(InvalidState(_)),
  )
  let spool = FileSpool::new(".", max_open_files=2, max_bytes=16UL)
  defer spool.cleanup()
  spool.append_bucket(0, b"12345678"[:])
  spool.append_bucket(1, b"12345678"[:])
  assert_true(
    (Ok(spool.append_bucket(2, b"12345678"[:])) catch { e => Err(e) })
    is Err(LimitExceeded(_)),
  )
}

///|
test "native release: publish creates new DB and atomically/safely replaces existing DB" {
  let path = test_path()
  defer discard_path(path[:])
  let v1 = [(b"k1", b"old"), (b"shared", b"v1")]
  let outcome1 = publish_stream(path[:], make_records_iter(v1))
  match outcome1 {
    Committed(report) => {
      assert_eq(report.build_stats.records, 2)
      assert_eq(report.verify_stats.records, 2)
    }
    CommittedSyncFailed(_, _) => fail("unexpected sync failure")
  }
  let v2 = [(b"k1", b"new"), (b"k2", b"added")]
  let outcome2 = publish_stream(path[:], make_records_iter(v2))
  assert_true(outcome2 is Committed(_))
  let db = File::open(path[:])
  let reader = @MoonCDB.Reader::open(db)
  assert_eq(reader.get(b"k1"[:]), Some(b"new"))
  assert_eq(reader.get(b"k2"[:]), Some(b"added"))
  assert_eq(reader.get(b"shared"[:]), None)
  db.close()
}

///|
test "native release: all pre-commit injected faults preserve existing database bytes" {
  let path = test_path()
  defer discard_path(path[:])
  let baseline = [(b"stable", b"keep-me"), (b"n", b"1")]
  ignore(publish_stream(path[:], make_records_iter(baseline)))
  let before_bytes = read_all_bytes(path[:])

  let faults : Array[PublishFault] = [
    BeforeStagingCreate,
    DuringWriteRecord(1),
    BeforeFinish,
    CorruptBeforeVerify,
    BeforeCommit,
  ]
  for fault in faults {
    let options : PublishOptions = { ..PublishOptions::default(), fault, }
    let res = Ok(
      publish_stream(
        path[:],
        make_records_iter([(b"new1", b"a"), (b"new2", b"b")]),
        options~,
      ),
    ) catch {
      e => Err(e)
    }
    assert_true(res is Err(_))
    // Re-open existing DB and verify exact bytes and query results.
    assert_eq(read_all_bytes(path[:]), before_bytes)
    let db = File::open(path[:])
    let reader = @MoonCDB.Reader::open(db)
    assert_eq(reader.get(b"stable"[:]), Some(b"keep-me"))
    assert_eq(reader.get(b"new1"[:]), None)
    db.close()
  }
}

///|
test "native release: AfterCommitSync reports CommittedSyncFailed while new snapshot is live" {
  let path = test_path()
  defer discard_path(path[:])
  ignore(publish_stream(path[:], make_records_iter([(b"k", b"v1")])))
  let options : PublishOptions = {
    ..PublishOptions::default(),
    fault: AfterCommitSync,
  }
  let outcome = publish_stream(
    path[:],
    make_records_iter([(b"k", b"v2")]),
    options~,
  )
  match outcome {
    CommittedSyncFailed(report, detail) => {
      assert_eq(report.verify_stats.records, 1)
      assert_true(detail.contains("sync"))
    }
    Committed(_) => fail("expected CommittedSyncFailed")
  }
  let db = File::open(path[:])
  let reader = @MoonCDB.Reader::open(db)
  assert_eq(reader.get(b"k"[:]), Some(b"v2"))
  db.close()
}

///|
test "invalid native release: rejects input_path conflicting with target_path" {
  let path = test_path()
  defer discard_path(path[:])
  ignore(publish_stream(path[:], make_records_iter([(b"k", b"v1")])))
  let before = read_all_bytes(path[:])
  let res = Ok(
    publish_stream(
      path[:],
      make_records_iter([(b"k", b"v2")]),
      input_path=Some(path[:]),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(res is Err(InvalidState(_)))
  assert_eq(read_all_bytes(path[:]), before)
}

///|
test "native release: single-bucket budget error during publish preserves existing DB" {
  let path = test_path()
  defer discard_path(path[:])
  ignore(publish_stream(path[:], make_records_iter([(b"ok", b"1")])))
  let before = read_all_bytes(path[:])
  let options : PublishOptions = {
    ..PublishOptions::default(),
    build_limits: {
      ..@MoonCDB.SpoolBuildLimits::default(),
      max_index_bytes: 16UL,
    },
  }
  let res = Ok(
    publish_stream(
      path[:],
      make_records_iter([(b"dup", b"1"), (b"dup", b"2")]),
      options~,
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(res is Err(LimitExceeded(_)))
  assert_eq(read_all_bytes(path[:]), before)
}

///|
test "native spool: max_open_files=1 succeeds across many buckets" {
  let path = test_path()
  defer discard_path(path[:])
  let spool = FileSpool::new(".", max_open_files=1, max_bytes=1048576UL)
  let limits : @MoonCDB.SpoolBuildLimits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 256UL,
    max_spool_bytes: 1048576UL,
  }
  write_new_file(path[:], output => {
    let builder = @MoonCDB.SpoolBuilder::new(output, spool, limits~)
    for i in 0..<120 {
      builder.add(@utf8.encode("single-fd-\{i}")[:], b"ok"[:])
    }
    ignore(builder.finish())
  })
  assert_eq(spool.peak_open_files(), 1)
  let db = File::open(path[:])
  assert_eq(@MoonCDB.verify(db).records, 120)
  db.close()
}

///|
test "native release: no-sync mode reports NotSynced durability" {
  let path = test_path()
  defer discard_path(path[:])
  let options : PublishOptions = {
    ..PublishOptions::default(),
    sync_file: false,
    sync_dir: false,
  }
  let outcome = publish_stream(
    path[:],
    make_records_iter([(b"k", b"v")]),
    options~,
  )
  match outcome {
    Committed(report) => assert_true(report.durability is NotSynced)
    CommittedSyncFailed(_, _) => fail("unexpected sync failure")
  }
}

///|
test "native release: is_same_file distinguishes identical and distinct paths" {
  let p1 = test_path()
  let p2 = test_path()
  defer discard_path(p1[:])
  defer discard_path(p2[:])
  write_new_file(p1[:], f => f.write(b"a"[:]))
  write_new_file(p2[:], f => f.write(b"b"[:]))
  assert_true(is_same_file(p1[:], p1[:]))
  assert_false(is_same_file(p1[:], p2[:]))
}

///|
test "native release: Windows open-reader replacement failure preserves existing DB" {
  if !is_windows() {
    return
  }
  let path = test_path()
  defer discard_path(path[:])
  ignore(publish_stream(path[:], make_records_iter([(b"locked", b"v1")])))
  let before = read_all_bytes(path[:])
  // Hold an active reader handle open on Windows.
  let open_reader = File::open(path[:])
  let res = Ok(publish_stream(path[:], make_records_iter([(b"locked", b"v2")]))) catch {
    e => Err(e)
  }
  // On Windows, replacing a file open via standard fopen("rb") fails with sharing/access error
  // and must leave the existing snapshot intact and readable.
  let reader = @MoonCDB.Reader::open(open_reader)
  assert_eq(reader.get(b"locked"[:]), Some(b"v1"))
  open_reader.close()
  if res is Err(_) {
    assert_eq(read_all_bytes(path[:]), before)
  }
}
