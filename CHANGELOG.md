# Changelog

## 0.2.0

- Enabled `wasm-gc` target support for the core library (`native+js+wasm-gc`) and verified independent consumption on `native`, `js`, and `wasm-gc`.
- Added bounded per-bucket spooled construction (`SpoolStore`, `MemorySpool`, `SpoolBuilder`, `build_spooled`) and native `FileSpool` with LRU open-handle budgeting and automatic temp directory cleanup.
- Added full database consistency verification (`verify`, `verify_bytes`) and bucket/probe statistics (`stats`, `stats_bytes`).
- Added binary-safe JSONL record parsing/writing (`JsonlReader`, `write_jsonl_record`, `encode_hex`, `decode_hex`) and ordered batch lookup (`get_batch`, `lookup_batch_item`, `write_batch_result_jsonl`).
- Added verified snapshot publishing (`publish_stream`, `PublishOptions`, `PublishFault`, `PublishOutcome`) with file/directory sync, explicit visibility-vs-durability reporting, path conflict protection, and fault injection tests.
- Added CLI subcommands `verify`, `stats`, `batch`, and `publish`, plus `--format jsonl` and `--spool-dir` / budget flags on `build` and `dump`.
- Added 5 new runnable examples (10 total) and a 1,000,000-record (>256 MiB) bounded build and peak-RSS benchmark.

## 0.1.0

- Added CDB32 construction and byte-addressed lookup on native and JavaScript.
- Added record cursors, duplicate-key queries and binary-safe cdbmake frames.
- Added the native Windows and Linux file adapter and the build, get and dump
  commands.
- Added runnable library, CLI, TinyCDB and IANA examples, plus a deterministic
  read benchmark.
