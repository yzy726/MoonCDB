# MoonCDB

MoonCDB builds and queries DJB CDB32 databases. Keys and values are byte sequences, duplicate keys keep their values, and records can be exported in file order. The MoonBit library runs on native and JavaScript. The native adapter and CLI support Windows and Linux.

## Install from source

Use MoonBit `0.10.20+65efd5b93` and the platform's C toolchain. Run the install command from the source checkout or the unpacked 0.1.0 module archive.

```sh
moon install ./cmd/mooncdb --bin ./_build/bin
```

Add `_build/bin` to your PATH or run the executable by its full path. On Windows the installed executable is `mooncdb.exe`.

## Build, look up, and export

A cdbmake stream uses decimal lengths and ends in a blank line. This example builds a database with a single record.

```sh
printf '+10,2:domain/tcp->53\n\n' > services.cdbmake
mooncdb build --input services.cdbmake --output services.cdb
mooncdb get services.cdb --key-hex 646f6d61696e2f746370
mooncdb get services.cdb --key-hex 646f6d61696e2f746370 --all
mooncdb dump services.cdb --output services-export.cdbmake
```

`get` writes the first matching value as raw bytes. `--all` writes one cdbmake frame per match in probe order and terminates the stream with a blank line. Hex keys accept either case and an empty hex string selects the empty key. `build` reads stdin when `--input` is omitted or `-`. `dump` writes stdout when `--output` is omitted or `-`. A named output is created exclusively.

| Status | Meaning                                      |
| ------ | -------------------------------------------- |
| 0      | Build or dump completed, or a lookup matched |
| 1      | Lookup missed, with empty stdout             |
| 2      | Usage, I/O, format or resource-limit error   |

Stream output can contain records already written when a later operation fails. Use the exit status before consuming the stream as a complete export.

## Library

Import `Ag108/MoonCDB` in `moon.pkg`. The same reader works with immutable bytes and with a seekable source.

```mbt check
///|
test "readme lookup" {
  let records : Array[@MoonCDB.Record] = [{ key: b"domain/tcp", value: b"53", }]
  let bytes = @MoonCDB.build_bytes(records.iter())
  let reader = @MoonCDB.Reader::from_bytes(bytes)
  assert_eq(reader.get(b"domain/tcp"[:]), Some(b"53"))
}
```

See the [API guide](docs/API.md) and the [CDB32 layout and limits](docs/FORMAT.md).

## Run the examples

Build the two native executables with `moon build --release --target native`. Use the generated paths printed by MoonBit for `CLI` and `READ_COUNTER` below. The Python examples use Python 3.12 or later. TinyCDB requires a C compiler such as GCC or Clang on Linux or MinGW GCC on Windows.

| Example                     | Run                                                                                               |
| --------------------------- | ------------------------------------------------------------------------------------------------- |
| Memory lookup               | From `examples/memory_lookup`, run `moon run --target js .` or `moon run --target native .` |
| Binary round-trip           | `python examples/binary_roundtrip.py CLI`                                                       |
| Repeated and colliding keys | `python examples/repeated_and_colliding_keys.py CLI`                                            |
| TinyCDB both ways           | `python examples/tinycdb_both_ways.py CLI`                                                      |
| IANA service registry       | `python examples/service_registry.py demo CLI READ_COUNTER`                                     |

The last example uses the checked-in IANA snapshot. The independently generated 100,000-record sample runs with
`python examples/offset_benchmark.py CLI READ_COUNTER`. The report counts logical bytes and calls at the `ReadAt` interface and reports the longest probe for the fixed hit and miss sets.

## Project checks

```sh
moon fmt --check
moon check --target native --warn-list +73 --deny-warn --no-mbti
moon check --target js --deny-warn --no-mbti
moon test --target native
moon test --target js
moon info --target native
python tests/cli_test.py CLI
python tests/package_test.py
```

Source records and licenses are documented in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES). MoonCDB is licensed under [Apache-2.0](LICENSE).
