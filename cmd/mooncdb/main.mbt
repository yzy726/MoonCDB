///|
let usage_text : String = "Usage:\n" +
  "  mooncdb build [--input FILE|-] --output FILE [--format cdbmake|jsonl]\n" +
  "                [--spool-dir DIR] [--max-index-bytes N] [--max-spool-bytes N]\n" +
  "                [--max-open-files N]\n" +
  "  mooncdb get FILE --key-hex HEX [--all]\n" +
  "  mooncdb dump FILE [--output FILE|-] [--format cdbmake|jsonl]\n" +
  "  mooncdb verify FILE [--max-index-bytes N] [--max-records N] [--json]\n" +
  "  mooncdb stats FILE [--json]\n" +
  "  mooncdb batch FILE [--input FILE|-] [--output FILE|-]\n" +
  "                [--format hex|jsonl] [--all]\n" +
  "  mooncdb publish [--input FILE|-] --output FILE [--format cdbmake|jsonl]\n" +
  "                [--max-index-bytes N] [--max-spool-bytes N]\n" +
  "                [--max-open-files N] [--no-sync] [--json]\n\n" +
  "build/publish read cdbmake frames (default) or JSONL from stdin or --input.\n" +
  "get writes raw value bytes, or cdbmake frames with --all.\n" +
  "Exit codes: 0 success, 1 missing key (get), 2 error, 3 committed but post-commit sync failed.\n"

///|
fn usage(detail : String) -> @cdb.CdbError {
  InvalidState("\{detail}. See mooncdb --help")
}

///|
fn stdout_text(text : StringView) -> Unit raise @cdb.CdbError {
  let out = @native.File::stdout()
  out.write(@utf8.encode(text)[:])
  out.close()
}

///|
fn parse_u64_arg(name : String, value : String) -> UInt64 raise @cdb.CdbError {
  let bytes = @utf8.encode(value[:])
  if bytes.is_empty() {
    raise usage("\{name} requires a non-negative integer")
  }
  let mut acc = 0UL
  for b in bytes {
    if b < b'0' || b > b'9' {
      raise usage("\{name} requires an ASCII decimal integer")
    }
    let digit = (b.to_int() - b'0'.to_int()).to_uint64()
    if acc > (18446744073709551615UL - digit) / 10UL {
      raise usage("\{name} integer overflow")
    }
    acc = acc * 10UL + digit
  }
  acc
}

///|
fn parse_i32_arg(name : String, value : String) -> Int32 raise @cdb.CdbError {
  let parsed = parse_u64_arg(name, value)
  if parsed > 2147483647UL {
    raise usage("\{name} exceeds Int32 limit")
  }
  parsed.to_int()
}

///|
fn parent_dir_for_cli(path : StringView) -> String {
  let text = path.to_owned()
  let mut last_sep = -1
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text[i]
    if ch == '/' || (@native.is_windows() && ch == '\\') {
      last_sep = i
    }
  }
  if last_sep < 0 {
    "."
  } else if last_sep == 0 {
    text[:1].to_owned()
  } else if @native.is_windows() && last_sep == 2 && text[1] == ':' {
    text[:3].to_owned()
  } else {
    text[:last_sep].to_owned()
  }
}

///|
fn close_quietly(file : @native.File) -> Unit {
  file.close() catch {
    _ => ()
  }
}

///|
fn make_record_source(
  input : @native.File,
  format : String,
) -> (() -> @cdb.Record? raise @cdb.CdbError) raise @cdb.CdbError {
  match format {
    "cdbmake" => {
      let frames = @cdb.FrameReader::new(length => input.read(length))
      fn() -> @cdb.Record? raise @cdb.CdbError { frames.next() }
    }
    "jsonl" => {
      let reader = @cdb.JsonlReader::new(length => input.read(length))
      fn() -> @cdb.Record? raise @cdb.CdbError { reader.next() }
    }
    _ => raise usage("format must be cdbmake or jsonl")
  }
}

///|
fn build_command(args : ArrayView[String]) -> Unit raise @cdb.CdbError {
  let mut input_path : String? = None
  let mut output_path : String? = None
  let mut format : String? = None
  let mut spool_dir : String? = None
  let mut max_index_bytes : UInt64? = None
  let mut max_spool_bytes : UInt64? = None
  let mut max_open_files : Int32? = None
  let mut index = 0
  while index < args.length() {
    if index + 1 == args.length() {
      raise usage("build option requires a value")
    }
    let value = args[index + 1]
    match args[index] {
      "--input" if input_path is None => input_path = Some(value)
      "--output" if output_path is None => output_path = Some(value)
      "--format" if format is None => format = Some(value)
      "--spool-dir" if spool_dir is None => spool_dir = Some(value)
      "--max-index-bytes" if max_index_bytes is None =>
        max_index_bytes = Some(parse_u64_arg("--max-index-bytes", value))
      "--max-spool-bytes" if max_spool_bytes is None =>
        max_spool_bytes = Some(parse_u64_arg("--max-spool-bytes", value))
      "--max-open-files" if max_open_files is None =>
        max_open_files = Some(parse_i32_arg("--max-open-files", value))
      _ => raise usage("unrecognized or repeated build option")
    }
    index += 2
  }
  guard output_path is Some(destination) && destination != "-" else {
    raise usage("build requires --output FILE")
  }
  let fmt = match format {
    None => "cdbmake"
    Some(f) => f
  }
  if fmt != "cdbmake" && fmt != "jsonl" {
    raise usage("build --format must be cdbmake or jsonl")
  }
  let input = match input_path {
    None | Some("-") => @native.File::stdin()
    Some(path) => @native.File::open(path[:])
  }
  let use_spool = spool_dir is Some(_) ||
    max_index_bytes is Some(_) ||
    max_spool_bytes is Some(_) ||
    max_open_files is Some(_)
  @native.write_new_file(destination[:], output => {
    let next_record = make_record_source(input, fmt)
    if use_spool {
      let base_limits = @cdb.SpoolBuildLimits::default()
      let limits : @cdb.SpoolBuildLimits = {
        ..base_limits,
        max_index_bytes: match max_index_bytes {
          Some(v) => v
          None => base_limits.max_index_bytes
        },
        max_spool_bytes: match max_spool_bytes {
          Some(v) => v
          None => base_limits.max_spool_bytes
        },
      }
      let open_files = match max_open_files {
        Some(v) => v
        None => 16
      }
      let dir = match spool_dir {
        Some(d) => d
        None => parent_dir_for_cli(destination[:])
      }
      let spool = @native.FileSpool::new(
        dir[:],
        max_open_files=open_files,
        max_bytes=limits.max_spool_bytes,
      )
      errdefer spool.cleanup()
      let builder = @cdb.SpoolBuilder::new(output, spool, limits~)
      while next_record() is Some(record) {
        builder.add(record.key[:], record.value[:])
      }
      ignore(builder.finish())
    } else {
      let builder = @cdb.Builder::new(output)
      while next_record() is Some(record) {
        builder.add(record.key[:], record.value[:])
      }
      ignore(builder.finish())
    }
    input.close()
  })
}

///|
fn hex_digit(byte : Byte) -> Byte raise @cdb.CdbError {
  if byte >= b'0' && byte <= b'9' {
    byte - b'0'
  } else if byte >= b'a' && byte <= b'f' {
    byte - b'a' + b'\x0a'
  } else if byte >= b'A' && byte <= b'F' {
    byte - b'A' + b'\x0a'
  } else {
    raise usage("--key-hex requires ASCII hex digits")
  }
}

///|
fn decode_hex(text : StringView) -> Bytes raise @cdb.CdbError {
  if text.length() % 2 != 0 {
    raise usage("--key-hex requires an even number of hex digits")
  }
  if text.length() / 2 > @cdb.ReadLimits::default().max_key_bytes {
    raise LimitExceeded("lookup key bytes")
  }
  let bytes = @utf8.encode(text)
  if bytes.length() != text.length() {
    raise usage("--key-hex requires ASCII hex digits")
  }
  Bytes::makei(bytes.length() / 2, index => {
    let high = hex_digit(bytes[index * 2]).to_uint()
    let low = hex_digit(bytes[index * 2 + 1]).to_uint()
    ((high << 4) | low).to_byte()
  })
}

///|
fn get_command(
  database : StringView,
  args : ArrayView[String],
) -> Int32 raise @cdb.CdbError {
  let mut hex : String? = None
  let mut all = false
  let mut index = 0
  while index < args.length() {
    match args[index] {
      "--all" if !all => {
        all = true
        index += 1
      }
      "--key-hex" if hex is None && index + 1 < args.length() => {
        hex = Some(args[index + 1])
        index += 2
      }
      _ => raise usage("unrecognized, repeated, or incomplete get option")
    }
  }
  guard hex is Some(encoded) else { raise usage("get requires --key-hex HEX") }
  let key = decode_hex(encoded[:])
  let input = @native.File::open(database)
  let reader = @cdb.Reader::open(input)
  let matches = reader.get_all(key[:])
  guard matches.next() is Some(first) else {
    input.close()
    return 1
  }
  let out = @native.File::stdout()
  if all {
    let write = view => out.write(view)
    @cdb.write_frame(write, key[:], first[:])
    while matches.next() is Some(value) {
      @cdb.write_frame(write, key[:], value[:])
    }
    @cdb.write_frame_end(write)
  } else {
    out.write(first[:])
  }
  out.close()
  input.close()
  0
}

///|
fn dump_command(
  database : StringView,
  args : ArrayView[String],
) -> Unit raise @cdb.CdbError {
  let mut destination : String? = None
  let mut format : String? = None
  let mut index = 0
  while index < args.length() {
    if index + 1 == args.length() {
      raise usage("dump option requires a value")
    }
    let value = args[index + 1]
    match args[index] {
      "--output" if destination is None => destination = Some(value)
      "--format" if format is None => format = Some(value)
      _ => raise usage("unrecognized or repeated dump option")
    }
    index += 2
  }
  let fmt = match format {
    None => "cdbmake"
    Some(f) => f
  }
  if fmt != "cdbmake" && fmt != "jsonl" {
    raise usage("dump --format must be cdbmake or jsonl")
  }
  let dest = match destination {
    None => "-"
    Some(p) => p
  }
  let input = @native.File::open(database)
  let cursor = @cdb.Reader::open(input).records()
  let dump = fn(out : @native.File) -> Unit raise @cdb.CdbError {
    let write = view => out.write(view)
    while cursor.next() is Some(record) {
      if fmt == "jsonl" {
        @cdb.write_jsonl_record(write, record.key[:], record.value[:])
      } else {
        @cdb.write_frame(write, record.key[:], record.value[:])
      }
    }
    if fmt == "cdbmake" {
      @cdb.write_frame_end(write)
    }
    input.close()
  }
  if dest == "-" {
    let out = @native.File::stdout()
    dump(out)
    out.close()
  } else {
    @native.write_new_file(dest[:], dump)
  }
}

///|
fn verify_command(
  database : StringView,
  args : ArrayView[String],
) -> Unit raise @cdb.CdbError {
  let mut max_index_bytes : UInt64? = None
  let mut max_records : Int32? = None
  let mut as_json = false
  let mut index = 0
  while index < args.length() {
    match args[index] {
      "--json" if !as_json => {
        as_json = true
        index += 1
      }
      "--max-index-bytes" if max_index_bytes is None &&
        index + 1 < args.length() => {
        max_index_bytes = Some(
          parse_u64_arg("--max-index-bytes", args[index + 1]),
        )
        index += 2
      }
      "--max-records" if max_records is None && index + 1 < args.length() => {
        max_records = Some(parse_i32_arg("--max-records", args[index + 1]))
        index += 2
      }
      _ => raise usage("unrecognized, repeated, or incomplete verify option")
    }
  }
  let base = @cdb.VerifyLimits::default()
  let limits : @cdb.VerifyLimits = {
    ..base,
    max_index_bytes: match max_index_bytes {
      Some(v) => v
      None => base.max_index_bytes
    },
    max_records: match max_records {
      Some(v) => v
      None => base.max_records
    },
  }
  let input = @native.File::open(database)
  errdefer close_quietly(input)
  let report = @cdb.verify(input, limits~)
  input.close()
  if as_json {
    let text = "{\"status\":\"ok\",\"records\":\{report.records},\"file_bytes\":\{report.file_bytes},\"data_bytes\":\{report.data_bytes},\"index_bytes\":\{report.index_bytes},\"total_slots\":\{report.total_slots},\"occupied_slots\":\{report.occupied_slots},\"non_empty_buckets\":\{report.non_empty_buckets},\"max_bucket_slots\":\{report.max_bucket_slots},\"max_bucket_records\":\{report.max_bucket_records},\"max_probe_length\":\{report.max_probe_length},\"total_probe_steps\":\{report.total_probe_steps}}\n"
    stdout_text(text[:])
  } else {
    let text = "status: ok\nrecords: \{report.records}\nfile_bytes: \{report.file_bytes}\ndata_bytes: \{report.data_bytes}\nindex_bytes: \{report.index_bytes}\ntotal_slots: \{report.total_slots}\noccupied_slots: \{report.occupied_slots}\nnon_empty_buckets: \{report.non_empty_buckets}\nmax_bucket_slots: \{report.max_bucket_slots}\nmax_bucket_records: \{report.max_bucket_records}\nmax_probe_length: \{report.max_probe_length}\ntotal_probe_steps: \{report.total_probe_steps}\n"
    stdout_text(text[:])
  }
}

///|
fn stats_command(
  database : StringView,
  args : ArrayView[String],
) -> Unit raise @cdb.CdbError {
  let as_json = match args {
    [] => false
    ["--json"] => true
    _ => raise usage("stats accepts only optional --json")
  }
  let input = @native.File::open(database)
  errdefer close_quietly(input)
  let report = @cdb.stats(input)
  input.close()
  if as_json {
    let text = "{\"file_bytes\":\{report.file_bytes},\"data_bytes\":\{report.data_bytes},\"index_bytes\":\{report.index_bytes},\"total_slots\":\{report.total_slots},\"occupied_slots\":\{report.occupied_slots},\"non_empty_buckets\":\{report.non_empty_buckets},\"min_non_empty_bucket_slots\":\{report.min_non_empty_bucket_slots},\"max_bucket_slots\":\{report.max_bucket_slots},\"max_bucket_occupied\":\{report.max_bucket_occupied},\"max_probe_length\":\{report.max_probe_length},\"total_probe_steps\":\{report.total_probe_steps}}\n"
    stdout_text(text[:])
  } else {
    let text = "file_bytes: \{report.file_bytes}\ndata_bytes: \{report.data_bytes}\nindex_bytes: \{report.index_bytes}\ntotal_slots: \{report.total_slots}\noccupied_slots: \{report.occupied_slots}\nnon_empty_buckets: \{report.non_empty_buckets}\nmin_non_empty_bucket_slots: \{report.min_non_empty_bucket_slots}\nmax_bucket_slots: \{report.max_bucket_slots}\nmax_bucket_occupied: \{report.max_bucket_occupied}\nmax_probe_length: \{report.max_probe_length}\ntotal_probe_steps: \{report.total_probe_steps}\n"
    stdout_text(text[:])
  }
}

///|
struct HexLineReader {
  read : (Int32) -> Bytes raise @cdb.CdbError
  max_key_bytes : Int32
  mut buffer : Bytes
  mut index : Int32
  mut line_number : UInt64
}

///|
fn HexLineReader::next_key(self : HexLineReader) -> Bytes? raise @cdb.CdbError {
  let max_line = self.max_key_bytes.to_uint64() * 2UL + 16UL
  while true {
    let out = @buffer.Buffer(size_hint=64)
    let mut saw = false
    let mut length = 0UL
    while true {
      if self.index == self.buffer.length() {
        let chunk = (self.read)(65536)
        self.buffer = chunk
        self.index = 0
      }
      if self.buffer.is_empty() {
        break
      }
      saw = true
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
      let count = end - start
      length += count.to_uint64()
      if length > max_line {
        raise LimitExceeded("batch hex key line \{self.line_number + 1UL}")
      }
      if count > 0 {
        out.write_bytes(self.buffer[start:end])
      }
      if found_nl {
        self.index = end + 1
        break
      } else {
        self.index = end
      }
    }
    if !saw {
      return None
    }
    self.line_number += 1UL
    let raw = out.to_bytes()
    // Trim leading/trailing ASCII whitespace and CR.
    let mut s = 0
    let mut e = raw.length()
    while s < e && (raw[s] == b' ' || raw[s] == b'\t' || raw[s] == b'\r') {
      s += 1
    }
    while e > s &&
          (raw[e - 1] == b' ' || raw[e - 1] == b'\t' || raw[e - 1] == b'\r') {
      e -= 1
    }
    if s == e {
      continue
    }
    let trimmed = @utf8.decode_lossy(raw[s:e])
    return Some(@cdb.decode_hex(trimmed[:], max_bytes=self.max_key_bytes))
  }
  None
}

///|
fn batch_command(
  database : StringView,
  args : ArrayView[String],
) -> Unit raise @cdb.CdbError {
  let mut input_path : String? = None
  let mut output_path : String? = None
  let mut format : String? = None
  let mut all = false
  let mut index = 0
  while index < args.length() {
    match args[index] {
      "--all" if !all => {
        all = true
        index += 1
      }
      "--input" if input_path is None && index + 1 < args.length() => {
        input_path = Some(args[index + 1])
        index += 2
      }
      "--output" if output_path is None && index + 1 < args.length() => {
        output_path = Some(args[index + 1])
        index += 2
      }
      "--format" if format is None && index + 1 < args.length() => {
        format = Some(args[index + 1])
        index += 2
      }
      _ => raise usage("unrecognized, repeated, or incomplete batch option")
    }
  }
  let fmt = match format {
    None => "hex"
    Some(f) => f
  }
  if fmt != "hex" && fmt != "jsonl" {
    raise usage("batch --format must be hex or jsonl")
  }
  let db_file = @native.File::open(database)
  errdefer close_quietly(db_file)
  let reader = @cdb.Reader::open(db_file)
  let key_input = match input_path {
    None | Some("-") => @native.File::stdin()
    Some(path) => @native.File::open(path[:])
  }
  errdefer close_quietly(key_input)
  let next_key : () -> Bytes? raise @cdb.CdbError = if fmt == "jsonl" {
    let jr = @cdb.JsonlReader::new(length => key_input.read(length))
    fn() -> Bytes? raise @cdb.CdbError { jr.next_key() }
  } else {
    let hr : HexLineReader = {
      read: length => key_input.read(length),
      max_key_bytes: @cdb.ReadLimits::default().max_key_bytes,
      buffer: b"",
      index: 0,
      line_number: 0UL,
    }
    fn() -> Bytes? raise @cdb.CdbError { hr.next_key() }
  }
  let run_batch = fn(out : @native.File) -> Unit raise @cdb.CdbError {
    let write = view => out.write(view)
    while next_key() is Some(key) {
      let item = reader.lookup_batch_item(key, all~)
      @cdb.write_batch_result_jsonl(write, item, all~)
    }
    key_input.close()
    db_file.close()
  }
  let dest = match output_path {
    None => "-"
    Some(p) => p
  }
  if dest == "-" {
    let out = @native.File::stdout()
    run_batch(out)
    out.close()
  } else {
    @native.write_new_file(dest[:], run_batch)
  }
}

///|
fn durability_name(d : @native.PublishDurability) -> String {
  match d {
    FullSynced => "full_synced"
    FileSyncedOnly => "file_synced_only"
    NotSynced => "not_synced"
  }
}

///|
fn publish_command(args : ArrayView[String]) -> Int32 raise @cdb.CdbError {
  let mut input_path : String? = None
  let mut output_path : String? = None
  let mut format : String? = None
  let mut max_index_bytes : UInt64? = None
  let mut max_spool_bytes : UInt64? = None
  let mut max_open_files : Int32? = None
  let mut no_sync = false
  let mut as_json = false
  let mut index = 0
  while index < args.length() {
    match args[index] {
      "--no-sync" if !no_sync => {
        no_sync = true
        index += 1
      }
      "--json" if !as_json => {
        as_json = true
        index += 1
      }
      "--input" if input_path is None && index + 1 < args.length() => {
        input_path = Some(args[index + 1])
        index += 2
      }
      "--output" if output_path is None && index + 1 < args.length() => {
        output_path = Some(args[index + 1])
        index += 2
      }
      "--format" if format is None && index + 1 < args.length() => {
        format = Some(args[index + 1])
        index += 2
      }
      "--max-index-bytes" if max_index_bytes is None &&
        index + 1 < args.length() => {
        max_index_bytes = Some(
          parse_u64_arg("--max-index-bytes", args[index + 1]),
        )
        index += 2
      }
      "--max-spool-bytes" if max_spool_bytes is None &&
        index + 1 < args.length() => {
        max_spool_bytes = Some(
          parse_u64_arg("--max-spool-bytes", args[index + 1]),
        )
        index += 2
      }
      "--max-open-files" if max_open_files is None && index + 1 < args.length() => {
        max_open_files = Some(
          parse_i32_arg("--max-open-files", args[index + 1]),
        )
        index += 2
      }
      _ => raise usage("unrecognized, repeated, or incomplete publish option")
    }
  }
  guard output_path is Some(destination) && destination != "-" else {
    raise usage("publish requires --output FILE")
  }
  let fmt = match format {
    None => "cdbmake"
    Some(f) => f
  }
  if fmt != "cdbmake" && fmt != "jsonl" {
    raise usage("publish --format must be cdbmake or jsonl")
  }
  let input = match input_path {
    None | Some("-") => @native.File::stdin()
    Some(path) => @native.File::open(path[:])
  }
  errdefer close_quietly(input)
  let next_record = make_record_source(input, fmt)
  let base_opts = @native.PublishOptions::default()
  let base_build = base_opts.build_limits
  let build_limits : @cdb.SpoolBuildLimits = {
    ..base_build,
    max_index_bytes: match max_index_bytes {
      Some(v) => v
      None => base_build.max_index_bytes
    },
    max_spool_bytes: match max_spool_bytes {
      Some(v) => v
      None => base_build.max_spool_bytes
    },
  }
  let options : @native.PublishOptions = {
    ..base_opts,
    build_limits,
    max_open_spool_files: match max_open_files {
      Some(v) => v
      None => base_opts.max_open_spool_files
    },
    sync_file: !no_sync,
    sync_dir: !no_sync,
  }
  let input_path_opt : StringView? = match input_path {
    None | Some("-") => None
    Some(p) => Some(p[:])
  }
  let outcome = @native.publish_stream(
    destination[:],
    next_record,
    input_path=input_path_opt,
    options~,
  )
  input.close()
  match outcome {
    Committed(report) => {
      let dur = durability_name(report.durability)
      if as_json {
        let text = "{\"status\":\"committed\",\"records\":\{report.build_stats.records},\"file_bytes\":\{report.build_stats.bytes},\"durability\":\"\{dur}\",\"atomic_visibility\":\{report.atomic_visibility},\"peak_index_bytes\":\{report.build_stats.peak_index_bytes},\"peak_spool_bytes\":\{report.peak_spool_bytes},\"peak_open_spool_files\":\{report.peak_open_spool_files},\"max_probe_length\":\{report.verify_stats.max_probe_length}}\n"
        stdout_text(text[:])
      } else {
        let text = "status: committed\nrecords: \{report.build_stats.records}\nfile_bytes: \{report.build_stats.bytes}\ndurability: \{dur}\natomic_visibility: \{report.atomic_visibility}\npeak_index_bytes: \{report.build_stats.peak_index_bytes}\npeak_spool_bytes: \{report.peak_spool_bytes}\npeak_open_spool_files: \{report.peak_open_spool_files}\nmax_probe_length: \{report.verify_stats.max_probe_length}\n"
        stdout_text(text[:])
      }
      0
    }
    CommittedSyncFailed(report, detail) => {
      let dur = durability_name(report.durability)
      if as_json {
        let text = "{\"status\":\"committed_sync_failed\",\"records\":\{report.build_stats.records},\"file_bytes\":\{report.build_stats.bytes},\"durability\":\"\{dur}\",\"atomic_visibility\":\{report.atomic_visibility}}\n"
        stdout_text(text[:])
      }
      let stderr = @native.File::stderr()
      stderr.write(
        @utf8.encode(
          "mooncdb: committed but post-commit sync failed: \{detail}\n",
        )[:],
      )
      stderr.close()
      3
    }
  }
}

///|
fn run(args : ArrayView[String]) -> Int32 raise @cdb.CdbError {
  match args {
    []
    | ["-h"]
    | ["--help"]
    | [
      "build"
      | "get"
      | "dump"
      | "verify"
      | "stats"
      | "batch"
      | "publish",
      "--help",
    ] => {
      stdout_text(usage_text[:])
      0
    }
    ["build", .. options] => {
      build_command(options)
      0
    }
    ["get", database, .. options] => get_command(database[:], options)
    ["dump", database, .. options] => {
      dump_command(database[:], options)
      0
    }
    ["verify", database, .. options] => {
      verify_command(database[:], options)
      0
    }
    ["stats", database, .. options] => {
      stats_command(database[:], options)
      0
    }
    ["batch", database, .. options] => {
      batch_command(database[:], options)
      0
    }
    ["publish", .. options] => publish_command(options)
    _ =>
      raise usage("expected build, get, dump, verify, stats, batch, or publish")
  }
}

///|
fn main {
  let args = @env.args()
  let code = run(args[1:]) catch {
    error => {
      try {
        let stderr = @native.File::stderr()
        stderr.write(@utf8.encode("mooncdb: \{error.message()}\n")[:])
        stderr.close()
      } catch {
        _ => () // The caller may have closed stderr. Preserve the failure status.
      }
      2
    }
  }
  if code != 0 {
    @env.exit(code)
  }
}
