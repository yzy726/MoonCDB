# MoonCDB

MoonCDB builds, verifies, safely publishes, and queries DJB CDB32 databases. Keys and values are raw byte sequences, duplicate keys preserve multiplicity, and records can be exported in file order. The core MoonBit library runs on `native`, `js`, and `wasm-gc`. The native file adapter and CLI support Windows and Linux.

## Install from source

Use the MoonBit toolchain and the platform's C toolchain. Run the install command from the source checkout or the unpacked 0.2.0 module archive.

```sh
moon install ./cmd/mooncdb --bin ./_build/bin
```

Add `_build/bin` to your PATH or run the executable by its full path. On Windows the installed executable is `mooncdb.exe`.

## Build, verify, publish, and look up

A cdbmake stream uses decimal lengths and ends in a blank line. MoonCDB 0.2.0 also supports binary-safe JSONL records (`--format jsonl`), bounded per-bucket spooled builds, full database verification, bucket/probe statistics, ordered batch lookup, and verified snapshot publishing.

```sh
printf '+10,2:domain/tcp->53\n\n' > services.cdbmake
mooncdb build --input services.cdbmake --output services.cdb
mooncdb verify services.cdb --json
mooncdb stats services.cdb --json
mooncdb get services.cdb --key-hex 646f6d61696e2f746370
mooncdb get services.cdb --key-hex 646f6d61696e2f746370 --all
mooncdb batch services.cdb --format jsonl < queries.jsonl
mooncdb dump services.cdb --output services-export.cdbmake
mooncdb publish --input services.cdbmake --output services.cdb --json
```

`get` writes the first matching value as raw bytes. `--all` writes one cdbmake frame per match in probe order and terminates the stream with a blank line. `build` creates a named output exclusively; use `publish` to verify and replace an existing database snapshot.

| Status | Meaning                                                               |
| ------ | --------------------------------------------------------------------- |
| 0      | Operation completed or lookup matched                                 |
| 1      | `get` lookup missed, with empty stdout                                |
| 2      | Usage, I/O, format or resource-limit error (existing target intact)   |
| 3      | `publish` committed replacement, but post-commit directory sync failed |

## Library

Import `Ag108/MoonCDB` in `moon.pkg`. The reader, verifier, and bounded spooled builder work across `native`, `js`, and `wasm-gc`.

```mbt check
///|
test "readme lookup" {
  let records : Array[@MoonCDB.Record] = [{ key: b"domain/tcp", value: b"53", }]
  let bytes = @MoonCDB.build_bytes(records.iter())
  let reader = @MoonCDB.Reader::from_bytes(bytes)
  assert_eq(reader.get(b"domain/tcp"[:]), Some(b"53"))
  assert_eq(@MoonCDB.verify_bytes(bytes).records, 1)
}
```

See the [API guide](docs/API.md), [CDB32 layout and limits](docs/FORMAT.md), and [Safe publish and durability](docs/PUBLISH.md).

## Run the examples

Build the native executables with `moon build --release --target native`. Use the generated paths printed by MoonBit for `CLI` and `READ_COUNTER` below.

| Example                        | Run                                                                                                     |
| ------------------------------ | ------------------------------------------------------------------------------------------------------- |
| 1. Memory lookup               | From `examples/memory_lookup`, run `moon run --target js .`, `--target wasm-gc .`, or `--target native .` |
| 2. Binary round-trip           | `python examples/binary_roundtrip.py CLI`                                                               |
| 3. Repeated and colliding keys | `python examples/repeated_and_colliding_keys.py CLI`                                                    |
| 4. TinyCDB both ways           | `python examples/tinycdb_both_ways.py CLI`                                                              |
| 5. IANA service registry       | `python examples/service_registry.py demo CLI READ_COUNTER`                                             |
| 6. Bounded spooled build       | `python examples/spooled_large_build.py CLI`                                                            |
| 7. Full verify and stats       | `python examples/full_verify_and_stats.py CLI`                                                          |
| 8. JSONL and batch query       | `python examples/batch_query_jsonl.py CLI`                                                              |
| 9. Safe snapshot publish       | `python examples/safe_publish_snapshot.py CLI`                                                          |
| 10. External consumer interop  | `python examples/external_consumer_interop.py CLI`                                                      |

Benchmarks: `python examples/offset_benchmark.py CLI READ_COUNTER` (100,000-record offset read stats) and `python examples/million_benchmark.py CLI` (1,000,000-record >256 MiB bounded build & RSS comparison).

## Project checks

```sh
moon fmt --check
moon check --target native --warn-list +73 --deny-warn --no-mbti
moon check --target js --deny-warn --no-mbti
moon check --target wasm-gc --deny-warn --no-mbti
moon test --target native
moon test --target js
moon test --target wasm-gc
moon info --target native
python tests/cli_test.py CLI
python tests/package_test.py
```

Source records and licenses are documented in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES). MoonCDB is licensed under [Apache-2.0](LICENSE).
