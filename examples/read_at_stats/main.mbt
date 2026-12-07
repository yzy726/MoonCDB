///|
priv struct CountingSource {
  file : @native.File
  mut calls : UInt64
  mut bytes : UInt64
}

///|
impl @cdb.ReadAt for CountingSource with fn size(self) {
  self.file.size()
}

///|
impl @cdb.ReadAt for CountingSource with fn read_at(self, offset, length) {
  let result = self.file.read_at(offset, length)
  self.calls += 1UL
  self.bytes += result.length().to_uint64()
  result
}

///|
fn measure(
  database : StringView,
  keys : ArrayView[String],
) -> Unit raise @cdb.CdbError {
  let file = @native.File::open(database)
  let source = { file, calls: 0UL, bytes: 0UL, }
  let reader = @cdb.Reader::open(source)
  println("open \{source.calls} \{source.bytes}")
  for key in keys {
    let calls = source.calls
    let bytes = source.bytes
    let cursor = reader.get_all(@utf8.encode(key[:])[:])
    let hit = if cursor.next() is Some(_) { 1 } else { 0 }
    println(
      "\{hit} \{source.calls - calls} \{source.bytes - bytes} \{cursor.probes()}",
    )
  }
  file.close()
}

///|
fn main {
  let args = @env.args()
  if args.length() < 2 {
    println("Usage: read_at_stats DATABASE [KEY ...]")
    @env.exit(2)
  }
  measure(args[1][:], args[2:]) catch {
    error => {
      println(error.message())
      @env.exit(2)
    }
  }
}
