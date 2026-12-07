///|
fn lookup() -> Bytes? raise @MoonCDB.CdbError {
  let records : Array[@MoonCDB.Record] = [{ key: b"domain/tcp", value: b"53", }]
  let bytes = @MoonCDB.build_bytes(records.iter())
  @MoonCDB.Reader::from_bytes(bytes).get(b"domain/tcp"[:])
}

///|
fn main {
  let result = lookup() catch {
    error => {
      println(error.message())
      panic()
    }
  }
  if result != Some(b"53") {
    panic()
  }
  println("memory_lookup: domain/tcp -> 53")
}
