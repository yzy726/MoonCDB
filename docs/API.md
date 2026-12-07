# MoonCDB API

## Construction

`Builder::new(output, limits=...)` reserves the 2,048-byte header on an empty
`WriteAt` sink. `add(key, value)` accepts byte views and writes each record
immediately. `finish()` writes the hash tables, fills the header and returns
`BuildStats` with file size, record count, slot count and bucket occupancy.

Pass a record iterator to `build` or use `build_bytes` for an owned in-memory
result. For a manually managed builder, validation errors during `add` leave
the previous records available for a later call. An output error during an
append invalidates the pending file. `finish` closes the builder on success
or failure. Finish the output stream separately to detect close and flush
errors.

## Lookups and record scans

`Reader::open(source, limits=...)` reads the fixed header and validates the
table ranges. `Reader::from_bytes` opens an immutable in-memory snapshot.
`get(key)` returns `Some(value)` for the first matching value and `None` on a
miss. `Some(b"")` represents a matching empty value.

`get_all(key)` creates a `Matches` cursor with a fresh budget, and `next()`
yields each match in probe order. `probes()` counts visited slots even when the
last slot is empty. `records()` creates a separate cursor in physical record
order. A cursor is exhausted after an error. Key and value bytes remain valid
after the cursor advances.

## Source and output contracts

- `ReadAt` supplies the file length and bytes at an absolute offset. Its
  length and content must remain stable while a reader is in use. A short read
  within a validated range is reported as I/O failure.
- `WriteAt` supplies the current length, supports appending and offset writes
  within the existing output, and consumes every requested byte on success.
  Give a builder exclusive access to its output.
- `MemorySource` and `MemoryOutput` implement these contracts on both backends.
  `MemoryOutput::bytes` copies a snapshot of the written bytes.
- On native, import `yzy726/mooncdb/native`. `File::open` keeps the handle
  open for offset reads. Close it after its readers and cursors finish.
  Operations on the same handle must be serialized by the caller. Use
  `write_new_file` to create an exclusive output, flush it, and clean up an
  incomplete file after an error. Keep the destination directory stable
  during this operation.

## Frames and errors

`FrameReader::new` takes a sequential read callback, accepts short chunks and
treats an empty chunk as EOF. `write_frame` sends one length-prefixed record
to a byte callback. Call `write_frame_end` after the last record.

`CdbError` has four variants. `InvalidData` identifies malformed CDB32 or
frames. `Io` identifies source, output or short-read errors.
`LimitExceeded` identifies a size, probe or count budget. `InvalidState`
identifies invalid configuration or a closed builder. Error details can
include byte offsets and bucket numbers.
