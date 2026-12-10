# MoonCDB API

## Construction

`Builder::new(output, limits=...)` reserves the 2,048-byte header on an empty `WriteAt` sink. `add(key, value)` accepts byte views and writes each record immediately. `finish()` writes the hash tables, fills the header and returns `BuildStats` with file size, record count, slot count and bucket occupancy.

Pass a record iterator to `build` or use `build_bytes` for an owned in-memory result. For a manually managed builder, validation errors during `add` leave the previous records available for a later call. An output error during an append invalidates the pending file. `finish` closes the builder on success or failure. Finish the output stream separately to detect close and flush errors.

## Lookups and record scans

`Reader::open(source, limits=...)` reads the fixed header and validates the table ranges. `Reader::from_bytes` opens an immutable in-memory snapshot. `get(key)` returns `Some(value)` for the first matching value and `None` on a miss. `Some(b"")` represents a matching empty value.

`get_all(key)` creates a `Matches` cursor with a fresh budget, and `next()` yields each match in probe order. `probes()` counts visited slots even when the last slot is empty. `records()` creates a separate cursor in physical record order. A cursor is exhausted after an error. Key and value bytes remain valid after the cursor advances.

## Source and output contracts

- `ReadAt` supplies the file length and bytes at an absolute offset. Its length and content must remain stable while a reader is in use. A short read within a validated range is reported as I/O failure.
- `WriteAt` supplies the current length, supports appending and offset writes within the existing output, and consumes every requested byte on success. Give a builder exclusive access to its output.
- `MemorySource` and `MemoryOutput` implement these contracts on both backends. `MemoryOutput::bytes` copies a snapshot of the written bytes.
- On native, import `Ag108/MoonCDB/native`. `File::open` keeps the handle open for offset reads. Close it after its readers and cursors finish. Operations on the same handle must be serialized by the caller. Use `write_new_file` to create an exclusive output, flush it, and clean up an incomplete file after an error. Keep the destination directory stable during this operation.

## Frames and errors

`FrameReader::new` takes a sequential read callback, accepts short chunks and treats an empty chunk as EOF. `write_frame` sends one length-prefixed record to a byte callback. Call `write_frame_end` after the last record.

`CdbError` has four variants. `InvalidData` identifies malformed CDB32 or frames. `Io` identifies source, output or short-read errors. `LimitExceeded` identifies a size, probe or count budget. `InvalidState` identifies invalid configuration or a closed builder. Error details can include byte offsets and bucket numbers.


## Bounded spooled construction (0.2.0)

`SpoolBuilder::new(output, spool, limits=...)` streams records directly to `output` while spilling 8-byte `(hash, position)` index entries to a `SpoolStore` per bucket, then builds one bucket table at a time during `finish()`. `SpoolBuildLimits` bounds single-bucket index memory (`max_index_bytes`) and total temporary spool space (`max_spool_bytes`). If a single hot bucket exceeds `max_index_bytes`, `add` fails with a `LimitExceeded` error naming the bucket number and byte usage.

- `MemorySpool` implements `SpoolStore` on `native`, `js`, and `wasm-gc` for portable testing.
- On `native`, `Ag108/MoonCDB/native` provides `FileSpool::new(base_dir, max_open_files=16, max_bytes=...)`, which stores per-bucket files in an exclusive temporary directory under an LRU open-handle cap and removes all temporary files on `cleanup()`.

## Full verification and diagnostics (0.2.0)

- `verify(source, limits=...)` and `verify_bytes(bytes, limits=...)` validate the fixed header, bucket intervals, every record boundary in `[2048, data_end)`, key hashes (streamed in chunks without reading values), one-to-one correspondence between records and slots (rejecting duplicates, unindexed records, hash mismatches, and invalid offsets), and linear-probe reachability, subject to `VerifyLimits`.
- `stats(source, limits=...)` and `stats_bytes(bytes, limits=...)` scan the header and bucket tables to return `DbStats` (data/index bytes, slot counts, bucket occupancy, max probe length, and total probe steps).

## JSONL records and batch lookup (0.2.0)

- `encode_hex` / `decode_hex` convert arbitrary byte sequences to and from ASCII hex.
- `JsonlReader::new(read, limits=...)` parses JSONL objects accepting `key_hex` or UTF-8 `key` and `value_hex` or UTF-8 `value`. `write_jsonl_record` writes binary-safe `{"key_hex":...,"value_hex":...}` lines.
- `Reader::lookup_batch_item` and `Reader::get_batch` execute ordered batch lookups returning `BatchResult` (`Hit(Array[Bytes])` or `Miss` plus probe count). `write_batch_result_jsonl` serializes each result as one JSONL line.

## Safe publishing (0.2.0, native)

`Ag108/MoonCDB/native` exports `publish_stream(target_path, next_record, input_path=..., options=...) -> PublishOutcome`. It rejects input/target path conflicts, builds into an exclusive same-directory staging file with `FileSpool`, syncs the file, runs full `verify`, and replaces `target_path`. See [PUBLISH.md](PUBLISH.md) for platform durability and failure semantics.
