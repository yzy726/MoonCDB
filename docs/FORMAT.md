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
| Build records                | 2,000,000                                                     |
| Build index                  | 64 MiB of logical index bytes and 67,108,864 insertion probes |
| In-memory output             | 256 MiB                                                       |

The index budget counts eight bytes per retained record and sixteen bytes per record in the largest bucket for its temporary table. Actual memory use also includes runtime allocation overhead, hash-table buffers, and key and value buffers. Native files use wide offsets. In-memory buffers remain subject to the backend's allocation limits. The CLI uses the default limits.


## JSONL binary record format (0.2.0)

Each non-empty line is a JSON object:

- Canonical output: `{"key_hex":"<lowercase-hex>","value_hex":"<lowercase-hex>"}\n` (lossless for arbitrary binary bytes including NUL, LF, and non-UTF-8).
- Input accepts either `key_hex` or JSON string `key` (UTF-8 with standard JSON escapes), and either `value_hex` or JSON string `value`. Duplicate fields, unknown fields, missing fields, invalid hex, and control bytes are rejected with `InvalidData`.

## Full database verification invariants (0.2.0)

`verify` checks all structural and semantic invariants beyond lazy lookup:

1. Header and bucket ranges are valid, disjoint, and consistent with `data_end`.
2. Sequential records in `[2048, data_end)` fit within `data_end` with no trailing garbage.
3. Every occupied slot references an exact record offset, resides in bucket `hash & 255`, matches the actual key's 32-bit hash, is reachable from `(hash >> 8) % slots` without hitting an empty slot, and references each record at most once.
4. Every data record in `[2048, data_end)` is referenced by an index slot (no unindexed records).
5. Auxiliary verification memory is bounded by `VerifyLimits.max_index_bytes`.
