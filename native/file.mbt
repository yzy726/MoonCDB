///|
priv type RawFile

///|
#borrow(path)
extern "C" fn raw_open(path : Bytes, mode : Int32) -> RawFile = "mooncdb_file_open"

///|
extern "C" fn raw_standard(number : Int32) -> RawFile = "mooncdb_file_standard"

///|
#borrow(handle)
extern "C" fn raw_status(handle : RawFile) -> Int32 = "mooncdb_file_status"

///|
#borrow(handle)
extern "C" fn raw_close(handle : RawFile) -> Int32 = "mooncdb_file_close"

///|
#borrow(handle)
extern "C" fn raw_sync(handle : RawFile) -> Int32 = "mooncdb_file_sync"

///|
#borrow(path)
extern "C" fn raw_dir_sync(path : Bytes) -> Int32 = "mooncdb_dir_sync"

///|
#borrow(path)
extern "C" fn raw_remove(path : Bytes) -> Int32 = "mooncdb_file_remove"

///|
#borrow(path)
extern "C" fn raw_dir_create(path : Bytes) -> Int32 = "mooncdb_dir_create"

///|
#borrow(path)
extern "C" fn raw_dir_remove(path : Bytes) -> Int32 = "mooncdb_dir_remove"

///|
#borrow(src, dst)
extern "C" fn raw_replace(src : Bytes, dst : Bytes) -> Int32 = "mooncdb_replace_file"

///|
#borrow(a, b)
extern "C" fn raw_same_file(a : Bytes, b : Bytes) -> Int32 = "mooncdb_same_file"

///|
extern "C" fn raw_pid() -> Int64 = "mooncdb_pid"

///|
extern "C" fn raw_is_windows() -> Int32 = "mooncdb_is_windows"

///|
#borrow(handle)
extern "C" fn raw_size(handle : RawFile) -> Int64 = "mooncdb_file_size"

///|
#borrow(handle)
extern "C" fn raw_seek(handle : RawFile, offset : UInt64) -> Int32 = "mooncdb_file_seek"

///|
#borrow(handle, buffer)
extern "C" fn raw_read(
  handle : RawFile,
  buffer : FixedArray[Byte],
  count : Int32,
) -> Int32 = "mooncdb_file_read"

///|
#borrow(handle, bytes)
extern "C" fn raw_write(handle : RawFile, bytes : Bytes) -> Int32 = "mooncdb_file_write"

///|
/// A binary native file or standard stream. Access is synchronous.
struct File {
  handle : RawFile
}

///|
fn check_io(status : Int32, action : String) -> Unit raise @MoonCDB.CdbError {
  if status < 0 {
    raise Io("\{action} (system error \{-status})")
  }
}

///|
fn wrap(handle : RawFile, action : String) -> File raise @MoonCDB.CdbError {
  check_io(raw_status(handle), action)
  { handle, }
}

///|
/// Opens an existing file in binary read mode.
pub fn File::open(path : StringView) -> File raise @MoonCDB.CdbError {
  wrap(raw_open(@utf8.encode(path), 0), "opening input file")
}

///|
/// Exclusively creates a binary output. An existing path causes an error.
pub fn File::create_new(path : StringView) -> File raise @MoonCDB.CdbError {
  wrap(raw_open(@utf8.encode(path), 1), "creating new output file")
}

///|
/// Exclusively creates a temporary read/write binary file.
fn File::create_temp_rw(path : StringView) -> File raise @MoonCDB.CdbError {
  wrap(raw_open(@utf8.encode(path), 2), "creating temporary spool file")
}

///|
/// Re-opens an existing temporary read/write binary file.
fn File::open_rw(path : StringView) -> File raise @MoonCDB.CdbError {
  wrap(raw_open(@utf8.encode(path), 3), "reopening temporary spool file")
}

///|
/// Uses standard input in binary mode.
pub fn File::stdin() -> File raise @MoonCDB.CdbError {
  wrap(raw_standard(0), "opening standard input")
}

///|
/// Uses standard output in binary mode.
pub fn File::stdout() -> File raise @MoonCDB.CdbError {
  wrap(raw_standard(1), "opening standard output")
}

///|
/// Uses standard error in binary mode.
pub fn File::stderr() -> File raise @MoonCDB.CdbError {
  wrap(raw_standard(2), "opening standard error")
}

///|
/// Flushes buffered data and calls fsync / _commit on an owned output file.
pub fn File::sync(self : File) -> Unit raise @MoonCDB.CdbError {
  check_io(raw_sync(self.handle), "syncing file")
}

///|
/// Flushes and closes an owned file. For standard streams, releases the wrapper.
pub fn File::close(self : File) -> Unit raise @MoonCDB.CdbError {
  check_io(raw_close(self.handle), "closing file")
}

///|
/// Returns a seekable file's byte length, including buffered output.
pub fn File::size(self : File) -> UInt64 raise @MoonCDB.CdbError {
  let length = raw_size(self.handle)
  if length < 0L {
    raise Io("determining file length (system error \{-length})")
  }
  length.reinterpret_as_uint64()
}

///|
/// Reads up to the requested length at the current position.
pub fn File::read(self : File, length : Int32) -> Bytes raise @MoonCDB.CdbError {
  if length < 0 {
    raise Io("negative read length")
  }
  let buffer = FixedArray::make(length, b'\x00')
  let count = raw_read(self.handle, buffer, length)
  check_io(count, "reading file")
  let bytes = buffer.unsafe_reinterpret_as_bytes()
  if count == length {
    bytes
  } else {
    bytes[:count].to_owned()
  }
}

///|
/// Writes all bytes at the current position or raises an I/O error.
pub fn File::write(
  self : File,
  bytes : BytesView,
) -> Unit raise @MoonCDB.CdbError {
  check_io(raw_write(self.handle, bytes.to_owned()), "writing file")
}

///|
pub impl @MoonCDB.ReadAt for File with fn size(self) {
  self.size()
}

///|
pub impl @MoonCDB.ReadAt for File with fn read_at(self, offset, length) {
  check_io(raw_seek(self.handle, offset), "seeking to offset \{offset}")
  self.read(length)
}

///|
pub impl @MoonCDB.WriteAt for File with fn size(self) {
  self.size()
}

///|
pub impl @MoonCDB.WriteAt for File with fn write_at(self, offset, bytes) {
  if offset > self.size() {
    raise Io("write would leave a gap at offset \{offset}")
  }
  check_io(raw_seek(self.handle, offset), "seeking to offset \{offset}")
  self.write(bytes)
}

///|
pub extend File with @MoonCDB.ReadAt::{read_at}

///|
pub extend File with @MoonCDB.WriteAt::{write_at}

///|
/// Writes and closes an exclusively created file. On failure, removes the
/// incomplete output. The destination directory must remain stable.
pub fn write_new_file(
  path : StringView,
  write : (File) -> Unit raise @MoonCDB.CdbError,
) -> Unit raise @MoonCDB.CdbError {
  let file = File::create_new(path)
  let result = try {
    write(file)
    file.close()
    Ok(())
  } catch {
    error => Err(error)
  }
  if result is Err(error) {
    ignore(raw_close(file.handle))
    let status = raw_remove(@utf8.encode(path))
    if status < 0 {
      raise Io(
        "\{error.message()}; removing incomplete output failed (system error \{-status})",
      )
    }
    raise error
  }
}

///|
/// Removes a file at the given path.
pub fn remove_file(path : StringView) -> Unit raise @MoonCDB.CdbError {
  check_io(raw_remove(@utf8.encode(path)), "removing file")
}

///|
/// Returns true if both paths exist and refer to the same underlying file.
pub fn is_same_file(
  a : StringView,
  b : StringView,
) -> Bool raise @MoonCDB.CdbError {
  let status = raw_same_file(@utf8.encode(a), @utf8.encode(b))
  check_io(status, "comparing file identity")
  status == 1
}

///|
/// Returns true when running on Windows.
pub fn is_windows() -> Bool {
  raw_is_windows() != 0
}
