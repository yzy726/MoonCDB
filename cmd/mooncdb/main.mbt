///|
let usage_text : String = "Usage:\n" +
  "  mooncdb build [--input FILE|-] --output FILE\n" +
  "  mooncdb get FILE --key-hex HEX [--all]\n" +
  "  mooncdb dump FILE [--output FILE|-]\n\n" +
  "build reads cdbmake frames from stdin by default. dump writes frames to stdout.\n" +
  "get writes raw value bytes, or cdbmake frames with --all.\n" +
  "Exit codes: 0 success, 1 missing key, 2 error.\n"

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
fn build_command(args : ArrayView[String]) -> Unit raise @cdb.CdbError {
  let mut input_path : String? = None
  let mut output_path : String? = None
  for index = 0; index < args.length(); index = index + 2 {
    if index + 1 == args.length() {
      raise usage("build option requires a path")
    }
    let value = args[index + 1]
    match args[index] {
      "--input" if input_path is None => input_path = Some(value)
      "--output" if output_path is None => output_path = Some(value)
      _ => raise usage("unrecognized or repeated build option")
    }
  }
  guard output_path is Some(destination) && destination != "-" else {
    raise usage("build requires --output FILE")
  }
  let input = match input_path {
    None | Some("-") => @native.File::stdin()
    Some(path) => @native.File::open(path[:])
  }
  @native.write_new_file(destination[:], output => {
    let frames = @cdb.FrameReader::new(length => input.read(length))
    let builder = @cdb.Builder::new(output)
    while frames.next() is Some(record) {
      builder.add(record.key[:], record.value[:])
    }
    ignore(builder.finish())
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
  let destination = match args {
    [] => "-"
    ["--output", path] => path
    _ => raise usage("dump expects only an optional --output FILE|-")
  }
  let input = @native.File::open(database)
  let cursor = @cdb.Reader::open(input).records()
  let dump = fn(out : @native.File) -> Unit raise @cdb.CdbError {
    let write = view => out.write(view)
    while cursor.next() is Some(record) {
      @cdb.write_frame(write, record.key[:], record.value[:])
    }
    @cdb.write_frame_end(write)
    input.close()
  }
  if destination == "-" {
    let out = @native.File::stdout()
    dump(out)
    out.close()
  } else {
    @native.write_new_file(destination[:], dump)
  }
}

///|
fn run(args : ArrayView[String]) -> Int32 raise @cdb.CdbError {
  match args {
    [] | ["-h"] | ["--help"] | ["build" | "get" | "dump", "--help"] => {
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
    _ => raise usage("expected build, get, or dump")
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
