///|
let spool_seq : Ref[UInt64] = Ref(0UL)

///|
fn next_unique_id() -> UInt64 {
  spool_seq.val += 1UL
  spool_seq.val
}

///|
fn path_separator() -> String {
  if is_windows() {
    "\\"
  } else {
    "/"
  }
}

///|
fn parent_dir_of(path : StringView) -> String {
  let text = path.to_owned()
  let mut last_sep = -1
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text[i]
    if ch == '/' || (is_windows() && ch == '\\') {
      last_sep = i
    }
  }
  if last_sep < 0 {
    "."
  } else if last_sep == 0 {
    text[:1].to_owned()
  } else if is_windows() && last_sep == 2 && text[1] == ':' {
    text[:3].to_owned()
  } else {
    text[:last_sep].to_owned()
  }
}

///|
fn join_path(dir : String, name : String) -> String {
  if dir == "" || dir == "." {
    name
  } else if dir.has_suffix("/") || (is_windows() && dir.has_suffix("\\")) {
    "\{dir}\{name}"
  } else {
    "\{dir}\{path_separator()}\{name}"
  }
}

///|
priv struct OpenSpoolHandle {
  bucket : Int32
  file : File
  mut last_used : UInt64
}

///|
/// File-backed per-bucket spool store with a strict open-handle LRU budget.
/// Creates an exclusive temporary directory and removes all temporary files
/// and the directory upon cleanup.
struct FileSpool {
  dir : String
  max_open_files : Int32
  max_bytes : UInt64
  created : FixedArray[Bool]
  sizes : FixedArray[UInt64]
  open_pool : Array[OpenSpoolHandle]
  mut clock : UInt64
  mut used_bytes : UInt64
  mut peak_bytes : UInt64
  mut peak_open_files : Int32
  mut cleaned : Bool
}

///|
/// Creates a file-backed spool store inside a fresh exclusive subdirectory of
/// `base_dir`. `max_open_files` must be at least 1 (default 16).
pub fn FileSpool::new(
  base_dir : StringView,
  max_open_files~ : Int32 = 16,
  max_bytes~ : UInt64 = 134217728UL,
) -> FileSpool raise @MoonCDB.CdbError {
  if max_open_files < 1 {
    raise InvalidState("max_open_files must be at least 1")
  }
  let pid = raw_pid()
  let base = base_dir.to_owned()
  let mut dir = ""
  let mut created_dir = false
  for _attempt in 0..<64 {
    let seq = next_unique_id()
    let candidate = join_path(base, ".mooncdb-spool-\{pid}-\{seq}")
    let status = raw_dir_create(@utf8.encode(candidate[:]))
    if status == 0 {
      dir = candidate
      created_dir = true
      break
    }
  }
  if !created_dir {
    raise Io("creating exclusive temporary spool directory")
  }
  {
    dir,
    max_open_files,
    max_bytes,
    created: FixedArray::make(256, false),
    sizes: FixedArray::make(256, 0UL),
    open_pool: [],
    clock: 0UL,
    used_bytes: 0UL,
    peak_bytes: 0UL,
    peak_open_files: 0,
    cleaned: false,
  }
}

///|
/// Returns the peak temporary disk bytes written to this spool.
pub fn FileSpool::peak_bytes(self : FileSpool) -> UInt64 {
  self.peak_bytes
}

///|
/// Returns the peak number of simultaneously open spool file handles.
pub fn FileSpool::peak_open_files(self : FileSpool) -> Int32 {
  self.peak_open_files
}

///|
/// Returns the exclusive temporary directory path owned by this spool.
pub fn FileSpool::directory(self : FileSpool) -> String {
  self.dir
}

///|
fn FileSpool::bucket_path(self : FileSpool, bucket : Int32) -> String {
  join_path(self.dir, "b\{bucket}.spool")
}

///|
fn FileSpool::acquire_handle(
  self : FileSpool,
  bucket : Int32,
) -> File raise @MoonCDB.CdbError {
  self.clock += 1UL
  for entry in self.open_pool {
    if entry.bucket == bucket {
      entry.last_used = self.clock
      return entry.file
    }
  }
  if self.open_pool.length() >= self.max_open_files {
    let mut victim_idx = 0
    let mut oldest = self.open_pool[0].last_used
    for i in 1..<self.open_pool.length() {
      if self.open_pool[i].last_used < oldest {
        oldest = self.open_pool[i].last_used
        victim_idx = i
      }
    }
    let victim = self.open_pool.remove(victim_idx)
    victim.file.close()
  }
  let path = self.bucket_path(bucket)
  let file = if self.created[bucket] {
    File::open_rw(path[:])
  } else {
    let f = File::create_temp_rw(path[:])
    self.created[bucket] = true
    f
  }
  self.open_pool.push({ bucket, file, last_used: self.clock, })
  if self.open_pool.length() > self.peak_open_files {
    self.peak_open_files = self.open_pool.length()
  }
  file
}

///|
pub impl @MoonCDB.SpoolStore for FileSpool with fn append_bucket(
  self,
  bucket,
  bytes,
) {
  if bucket < 0 || bucket >= 256 {
    raise InvalidState("invalid spool bucket \{bucket}")
  }
  if self.cleaned {
    raise InvalidState("spool store is closed")
  }
  let add_len = bytes.length().to_uint64()
  if self.used_bytes > self.max_bytes ||
    add_len > self.max_bytes - self.used_bytes {
    raise LimitExceeded("spool disk bytes at bucket \{bucket}")
  }
  let file = self.acquire_handle(bucket)
  let offset = self.sizes[bucket]
  file.write_at(offset, bytes)
  self.sizes[bucket] = offset + add_len
  self.used_bytes += add_len
  if self.used_bytes > self.peak_bytes {
    self.peak_bytes = self.used_bytes
  }
}

///|
pub impl @MoonCDB.SpoolStore for FileSpool with fn read_bucket(
  self,
  bucket,
  offset,
  length,
) {
  if bucket < 0 || bucket >= 256 {
    raise InvalidState("invalid spool bucket \{bucket}")
  }
  if self.cleaned {
    raise InvalidState("spool store is closed")
  }
  if !self.created[bucket] || offset >= self.sizes[bucket] {
    return b""
  }
  let file = self.acquire_handle(bucket)
  file.read_at(offset, length)
}

///|
pub impl @MoonCDB.SpoolStore for FileSpool with fn bucket_bytes(self, bucket) {
  if bucket < 0 || bucket >= 256 {
    raise InvalidState("invalid spool bucket \{bucket}")
  }
  self.sizes[bucket]
}

///|
pub impl @MoonCDB.SpoolStore for FileSpool with fn cleanup(self) {
  if self.cleaned {
    return
  }
  self.cleaned = true
  for entry in self.open_pool {
    ignore(raw_close(entry.file.handle))
  }
  self.open_pool.clear()
  for bucket in 0..<256 {
    if self.created[bucket] {
      let path = self.bucket_path(bucket)
      ignore(raw_remove(@utf8.encode(path[:])))
      self.created[bucket] = false
    }
  }
  ignore(raw_dir_remove(@utf8.encode(self.dir[:])))
}

///|
pub extend FileSpool with @MoonCDB.SpoolStore::{
  append_bucket,
  read_bucket,
  bucket_bytes,
  cleanup,
}
