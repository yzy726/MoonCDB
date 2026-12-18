///|
fn lookup() -> Bytes? raise @MoonCDB.CdbError {
  let records : Array[@MoonCDB.Record] = [{ key: b"domain/tcp", value: b"53", }]
  let output = @MoonCDB.MemoryOutput::new()
  let limits = {
    ..@MoonCDB.SpoolBuildLimits::default(),
    max_index_bytes: 16UL,
  }
  let built = @MoonCDB.build_spooled(
    records.iter(),
    output,
    @MoonCDB.MemorySpool::new(),
    limits~,
  )
  let bytes = output.bytes()
  let verified = @MoonCDB.verify_bytes(bytes)
  if built.records != 1 ||
    verified.records != built.records ||
    @MoonCDB.stats_bytes(bytes).occupied_slots != 1UL {
    raise InvalidData("inconsistent build or verification results")
  }
  let reader = @MoonCDB.Reader::from_bytes(bytes)
  let batch = reader.get_batch([b"domain/tcp", b"absent"].iter())
  guard batch[0].status is Hit([b"53"]) && batch[1].status is Miss else {
    raise InvalidData("unexpected batch lookup")
  }
  reader.get(b"domain/tcp"[:])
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
