///|
/// Fault injection hooks for testing failure recovery during publish.
pub(all) enum PublishFault {
  NoFault
  BeforeStagingCreate
  DuringWriteRecord(Int32)
  BeforeFinish
  DuringHeaderBackfill
  CorruptBeforeVerify
  BeforeCommit
  AfterCommitSync
}

///|
/// Options controlling bounded build, verification, and durability syncs
/// during a publish operation.
pub(all) struct PublishOptions {
  build_limits : @MoonCDB.SpoolBuildLimits
  verify_limits : @MoonCDB.VerifyLimits
  max_open_spool_files : Int32
  sync_file : Bool
  sync_dir : Bool
  fault : PublishFault
}

///|
/// Default publish options with bounded spooling, full verification, and
/// file + directory sync enabled where supported by the OS.
pub fn PublishOptions::default() -> PublishOptions {
  {
    build_limits: @MoonCDB.SpoolBuildLimits::default(),
    verify_limits: @MoonCDB.VerifyLimits::default(),
    max_open_spool_files: 16,
    sync_file: true,
    sync_dir: true,
    fault: NoFault,
  }
}

///|
/// Explicitly separates crash durability achieved from replacement visibility.
pub(all) enum PublishDurability {
  FullSynced
  FileSyncedOnly
  NotSynced
}

///|
/// Detailed report of a committed publish operation.
pub(all) struct PublishReport {
  build_stats : @MoonCDB.SpoolBuildStats
  verify_stats : @MoonCDB.VerifyStats
  durability : PublishDurability
  atomic_visibility : Bool
  peak_spool_bytes : UInt64
  peak_open_spool_files : Int32
}

///|
/// Outcome of a publish operation.
/// - `Committed`: replacement succeeded and all requested syncs succeeded (or
///   platform-unsupported directory sync is reflected in `durability`).
/// - `CommittedSyncFailed`: replacement succeeded (the new snapshot may already
///   be visible to readers), but a post-commit durability sync failed.
pub(all) enum PublishOutcome {
  Committed(PublishReport)
  CommittedSyncFailed(PublishReport, String)
}

///|
fn create_staging_file(
  target_path : StringView,
) -> (String, File) raise @MoonCDB.CdbError {
  let pid = raw_pid()
  let target = target_path.to_owned()
  for _attempt in 0..<64 {
    let seq = next_unique_id()
    let candidate = "\{target}.staging.\{pid}.\{seq}"
    let handle = raw_open(@utf8.encode(candidate[:]), 1)
    if raw_status(handle) == 0 {
      return (candidate, { handle, })
    }
  }
  raise Io("creating exclusive staging file in target directory")
}

///|
priv struct InterruptedBackfill {
  file : File
}

///|
impl @MoonCDB.WriteAt for InterruptedBackfill with fn size(self) {
  self.file.size()
}

///|
impl @MoonCDB.WriteAt for InterruptedBackfill with fn write_at(
  self,
  offset,
  bytes,
) {
  // The initial reservation must succeed. Interrupt the actual rewrite
  // after one bucket descriptor, with all tables already on disk.
  if offset == 0UL && self.file.size() > 0UL {
    self.file.write_at(offset, bytes[:8])
    raise Io("injected partial header backfill")
  }
  self.file.write_at(offset, bytes)
}

///|
fn build_into_staging(
  staging_file : File,
  spool : FileSpool,
  next_record : () -> @MoonCDB.Record? raise @MoonCDB.CdbError,
  options : PublishOptions,
) -> @MoonCDB.SpoolBuildStats raise @MoonCDB.CdbError {
  errdefer {
    ignore(raw_close(staging_file.handle))
    spool.cleanup()
  }
  let sink : &@MoonCDB.WriteAt = if options.fault is DuringHeaderBackfill {
    let interrupted : InterruptedBackfill = { file: staging_file, }
    interrupted as &@MoonCDB.WriteAt
  } else {
    staging_file as &@MoonCDB.WriteAt
  }
  let builder = @MoonCDB.SpoolBuilder::new(
    sink,
    spool,
    limits=options.build_limits,
  )
  let mut index = 0
  while next_record() is Some(record) {
    if options.fault is DuringWriteRecord(target_index) && index == target_index {
      builder.abort()
      raise Io("injected fault while writing record \{index}")
    }
    builder.add(record.key[:], record.value[:])
    index += 1
  }
  if options.fault is BeforeFinish {
    builder.abort()
    raise Io("injected fault before finalizing index")
  }
  let stats = builder.finish()
  if options.fault is CorruptBeforeVerify {
    // Flip bytes inside the header so full verify rejects the staging file.
    staging_file.write_at(0UL, b"\xff\xff\xff\xff"[:])
  }
  if options.sync_file {
    staging_file.sync()
  }
  staging_file.close()
  stats
}

///|
fn verify_staging_file(
  staging_path : StringView,
  limits : @MoonCDB.VerifyLimits,
) -> @MoonCDB.VerifyStats raise @MoonCDB.CdbError {
  let reader_file = File::open(staging_path)
  errdefer ignore(raw_close(reader_file.handle))
  let vstats = @MoonCDB.verify(reader_file, limits~)
  reader_file.close()
  vstats
}

///|
/// Builds a new CDB32 database in a unique same-directory staging file using
/// bounded per-bucket spooling, flushes and syncs it, runs full consistency
/// verification, and replaces `target_path`.
///
/// On any failure before replacement, the staging file and spool directory are
/// removed and any existing database at `target_path` remains untouched.
pub fn publish_stream(
  target_path : StringView,
  next_record : () -> @MoonCDB.Record? raise @MoonCDB.CdbError,
  input_path~ : StringView? = None,
  options~ : PublishOptions = PublishOptions::default(),
) -> PublishOutcome raise @MoonCDB.CdbError {
  // Check for path conflict between input file and destination file.
  if input_path is Some(src) {
    if is_same_file(src, target_path) {
      raise InvalidState("publish input and target refer to the same file")
    }
  }
  if options.fault is BeforeStagingCreate {
    raise Io("injected fault before creating staging file")
  }
  let target_dir = parent_dir_of(target_path)
  let (staging_path, staging_file) = create_staging_file(target_path)
  errdefer {
    ignore(raw_close(staging_file.handle))
    ignore(raw_remove(@utf8.encode(staging_path[:])))
  }
  let spool = FileSpool::new(
    target_dir[:],
    max_open_files=options.max_open_spool_files,
    max_bytes=options.build_limits.max_spool_bytes,
  )
  // Phase 1: Build into staging file with bounded spooling.
  let build_stats = build_into_staging(
    staging_file, spool, next_record, options,
  )
  // Phase 2: Re-open staging file read-only and run full consistency verify.
  let verify_stats = verify_staging_file(staging_path[:], options.verify_limits)
  // Phase 3: Commit replacement.
  if options.fault is BeforeCommit {
    raise Io("injected fault before committing replacement")
  }
  let replace_status = raw_replace(
    @utf8.encode(staging_path[:]),
    @utf8.encode(target_path),
  )
  if replace_status < 0 {
    raise Io(
      "replacing target database failed (system error \{-replace_status})",
    )
  }
  // Phase 4: Post-commit directory sync (if enabled).
  let atomic_visibility = !is_windows()
  let base_report : PublishReport = {
    build_stats,
    verify_stats,
    durability: if options.sync_file {
      FileSyncedOnly
    } else {
      NotSynced
    },
    atomic_visibility,
    peak_spool_bytes: spool.peak_bytes(),
    peak_open_spool_files: spool.peak_open_files(),
  }
  if options.fault is AfterCommitSync {
    return CommittedSyncFailed(
      base_report, "injected post-commit directory sync failure",
    )
  }
  if options.sync_dir {
    let dir_status = raw_dir_sync(@utf8.encode(target_dir[:]))
    if dir_status < 0 {
      return CommittedSyncFailed(
        base_report,
        "post-commit directory sync failed (system error \{-dir_status})",
      )
    } else if dir_status == 0 && options.sync_file {
      return Committed({ ..base_report, durability: FullSynced, })
    }
  }
  Committed(base_report)
}
