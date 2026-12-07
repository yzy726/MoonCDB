///|
fn discard_path(path : StringView) -> Unit {
  ignore(raw_remove(@utf8.encode(path)))
}

///|
fn test_path() -> String {
  let entropy = @env.rand(12).unwrap()
  let suffix = entropy.iter().map(byte => byte.to_int().to_string()).collect()
  ".mooncdb-native-\{suffix.join("-")}.cdb"
}

///|
test "native: writer and source share the portable CDB implementation" {
  let path = test_path()
  defer discard_path(path[:])
  let sink = File::create_new(path[:])
  let builder = @MoonCDB.Builder::new(sink)
  builder.add(b"\x00\xff"[:], b"\n\x00"[:])
  let stats = builder.finish()
  sink.close()
  let file = File::open(path[:])
  let reader = @MoonCDB.Reader::open(file)
  assert_eq(file.size(), stats.bytes)
  assert_eq(reader.get(b"\x00\xff"[:]), Some(b"\n\x00"))
  file.close()
}

///|
test "native: reads are positional and short at EOF" {
  let path = test_path()
  defer discard_path(path[:])
  write_new_file(path[:], file => file.write(b"abcdef"[:]))
  let file = File::open(path[:])
  assert_eq(file.read_at(3UL, 2), b"de")
  assert_eq(file.read_at(0UL, 2), b"ab")
  assert_eq(file.read_at(5UL, 3), b"f")
  assert_eq(file.read_at(900UL, 5), b"")
  file.close()
}

///|
test "invalid native: create refuses to overwrite existing bytes" {
  let path = test_path()
  defer discard_path(path[:])
  write_new_file(path[:], file => file.write(b"existing"[:]))
  let result = Ok(File::create_new(path[:])) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
  let file = File::open(path[:])
  assert_eq(file.read(20), b"existing")
  file.close()
}

///|
test "invalid native: write failure cleans only the newly created file" {
  let path = test_path()
  let result = Ok(
    write_new_file(path[:], file => {
      file.write(b"incomplete"[:])
      raise Io("injected")
    }),
  ) catch {
    error => Err(error)
  }
  assert_true(result is Err(Io(_)))
  let result = Ok(File::open(path[:])) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
}

///|
test "invalid native: closed reads fail without accessing the handle" {
  let path = test_path()
  defer discard_path(path[:])
  let file = File::create_new(path[:])
  file.close()
  file.close()
  let result = Ok(file.read(1)) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
}

///|
test "invalid native: a NUL in a path is refused" {
  let result = Ok(File::create_new("ab\u0000cd")) catch { error => Err(error) }
  assert_true(result is Err(Io(_)))
}

///|
test "native: round-trips a UTF-8 path with spaces" {
  let path = "端口 表-\{test_path()}"
  defer discard_path(path[:])
  write_new_file(path[:], file => file.write(b"ok"[:]))
  let file = File::open(path[:])
  assert_eq(file.read(8), b"ok")
  file.close()
}
