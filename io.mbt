///|
/// A stable snapshot with byte-addressed reads. A read at EOF may be short.
pub(open) trait ReadAt {
  fn size(Self) -> UInt64 raise CdbError
  fn read_at(Self, UInt64, Int32) -> Bytes raise CdbError
}

///|
/// An output that can append bytes and overwrite bytes already written.
/// A successful write must consume the entire view.
pub(open) trait WriteAt {
  fn size(Self) -> UInt64 raise CdbError
  fn write_at(Self, UInt64, BytesView) -> Unit raise CdbError
}

///|
/// A read-only snapshot backed by immutable bytes.
struct MemorySource {
  bytes : Bytes
}

///|
/// Makes existing bytes available as a CDB read source.
pub fn MemorySource::new(bytes : Bytes) -> MemorySource {
  { bytes, }
}

///|
pub impl ReadAt for MemorySource with fn size(self) {
  self.bytes.length().to_uint64()
}

///|
pub impl ReadAt for MemorySource with fn read_at(self, offset, length) {
  if length < 0 {
    raise Io("negative read length")
  }
  let size = self.bytes.length()
  if offset >= size.to_uint64() {
    return b""
  }
  let start = offset.to_int()
  let count = length.min(size - start)
  self.bytes[start:start + count].to_owned()
}

///|
pub extend MemorySource with ReadAt::{size, read_at}

///|
/// A seekable output for small databases and portable tests.
struct MemoryOutput {
  storage : Array[Byte]
  max_bytes : Int32
}

///|
/// Creates an empty output with a byte limit (256 MiB by default).
pub fn MemoryOutput::new(
  max_bytes~ : Int32 = 268435456,
) -> MemoryOutput raise CdbError {
  if max_bytes < 0 {
    raise InvalidState("negative memory output limit")
  }
  { storage: [], max_bytes, }
}

///|
/// Copies the current output into an independent byte snapshot.
pub fn MemoryOutput::bytes(self : MemoryOutput) -> Bytes {
  Bytes::from_array(self.storage[:])
}

///|
pub impl WriteAt for MemoryOutput with fn size(self) {
  self.storage.length().to_uint64()
}

///|
pub impl WriteAt for MemoryOutput with fn write_at(self, offset, bytes) {
  let length = self.storage.length()
  if offset > length.to_uint64() {
    raise Io("write would leave a gap at offset \{offset}")
  }
  guard range_end(
      offset,
      bytes.length().to_uint64(),
      self.max_bytes.to_uint64(),
    )
    is Some(_) else {
    raise LimitExceeded("memory output bytes")
  }
  let start = offset.to_int()
  let overlap = bytes.length().min(length - start)
  for index in 0..<overlap {
    self.storage[start + index] = bytes[index]
  }
  for index in overlap..<bytes.length() {
    self.storage.push(bytes[index])
  }
}

///|
pub extend MemoryOutput with WriteAt::{size, write_at}

///|
let transfer_size : Int32 = 65536

///|
fn read_exact(
  source : &ReadAt,
  offset : UInt64,
  length : Int32,
) -> Bytes raise CdbError {
  if length == 0 {
    return b""
  }
  let bytes = source.read_at(offset, length)
  if bytes.length() != length {
    raise Io("incomplete read at offset \{offset}, wanted \{length} bytes")
  }
  bytes
}
