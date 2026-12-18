# CDB32 layout and limits

A CDB32 file starts with 256 little-endian pairs of unsigned 32-bit words. Each pair gives a bucket table's offset and slot count. The 2,048-byte header is followed by data records, then bucket hash tables. [DJB CDB format](https://cdb.cr.yp.to/format.html)

| Component      | Bytes                                         |
| -------------- | --------------------------------------------- |
| Record header  | 32-bit key length and 32-bit value length     |
| Record payload | Key bytes followed by value bytes             |
| Bucket slot    | 32-bit hash and 32-bit absolute record offset |

MoonCDB writes data in input order and allocates two slots per record in each bucket. A zero record offset denotes an empty slot. The hash starts at 5381 and updates to `((hash * 33) XOR byte) mod 2^32` for each unsigned key byte. The low eight hash bits choose the bucket. The initial slot is `(hash >> 8) % slot_count`. Probing wraps at the end of the table and stops at an empty slot or after visiting the entire table. Keys with equal hashes still require a length and byte-for-byte comparison.

The builder writes the end of the data region in the first header offset. The reader also accepts a zero first offset and derives the record-area boundary from the earliest occupied table, or the file length when every bucket is empty. Other empty bucket offsets can be zero or point between the end of records and the end of the file. Non-empty table ranges must be inside the file and disjoint. Lookups and scans validate the records they reach.

## cdbmake framing

One record is `+<key length>,<value length>:<key>-><value>\n`. Lengths count raw bytes. Keys and values can contain NUL, LF, invalid UTF-8 and delimiter bytes. The final blank line is a single LF followed by EOF. The CLI reads and writes both frames and CDB files in binary mode.

## Default limits

| Resource                     | Limit                                                         |
| ---------------------------- | ------------------------------------------------------------- |
| CDB32 file                   | 4,294,967,295 bytes and any lower caller limit                |
| Key and value                | 16 MiB key, 64 MiB value                                      |
| Lookup cursor                | 1,048,576 probes and 1,048,576 matches                        |
| Logical reads per cursor     | 512 MiB, excluding the file-open header read                 |
| Single core payload transfer | 64 KiB                                                        |
| In-memory index builder      | 2,000,000 records, 64 MiB logical index, 67,108,864 insertion probes |
| Spooled builder              | 16,000,000 records, 4 MiB logical index, 268,435,456 insertion probes |
| Temporary storage            | 128 MiB for the native file spool, 16 open spool files, 64 MiB for the optional memory spool |
| Full verification            | 2,000,000 records, 64 MiB logical auxiliary index, up to 4,294,967,295 logical read bytes excluding the header |
| In-memory output             | 256 MiB                                                       |

Construction counts eight bytes per retained index entry plus sixteen bytes per record in the active bucket table. The spooled builder releases buffered entries as needed before allocating that table. Verification reserves twelve logical bytes per record for the hash, offset and tracking flag. Actual memory use also includes runtime allocation overhead, transfer buffers and current key and value bytes. Native files use wide offsets. In-memory buffers remain subject to the backend's allocation limits.

`build` uses the in-memory index unless a spool or budget option is supplied. `publish` uses the spooled builder followed by a separate verification pass. Its `--max-index-bytes` option sets the construction budget. The verifier still applies its own limits, including the default two-million-record ceiling. Library callers can change both budgets through `PublishOptions`.


## JSONL binary record format (0.2.0)

Each non-empty line is a JSON object:

- Canonical output: `{"key_hex":"<lowercase-hex>","value_hex":"<lowercase-hex>"}\n` (lossless for arbitrary binary bytes including NUL, LF, and non-UTF-8).
- Input accepts either `key_hex` or JSON string `key` (UTF-8 with standard JSON escapes), and either `value_hex` or JSON string `value`. Duplicate fields, unknown fields, missing fields, invalid hex, and control bytes are rejected with `InvalidData`.
- Unicode escape pairs are combined before UTF-8 encoding. Malformed UTF-8 and unpaired surrogates are rejected. Use hex fields for arbitrary non-UTF-8 bytes. The encoded line limit is twice the sum of the configured key and value limits plus 4,096 bytes.
- Batch hex input skips blank lines. Use JSONL `{"key_hex":""}` for an empty key. The output contains `key_hex`, `status` and `probes`. A hit adds `value_hex` or, with `--all`, an ordered `values_hex` array. A miss with `--all` carries an empty array.

## Full database verification invariants (0.2.0)

`verify` checks all structural and semantic invariants beyond lazy lookup:

1. Header and bucket ranges are valid, disjoint, and consistent with `data_end`.
2. Sequential records in `[2048, data_end)` fit within `data_end` with no trailing garbage.
3. Every occupied slot references an exact record offset, resides in bucket `hash & 255`, matches the actual key's 32-bit hash, is reachable from `(hash >> 8) % slots` without hitting an empty slot, and references each record at most once.
4. Every data record in `[2048, data_end)` is referenced by an index slot (no unindexed records).
5. Auxiliary verification memory is bounded by `VerifyLimits.max_index_bytes`.
