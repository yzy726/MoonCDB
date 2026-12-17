# Safe Publish, Visibility Atomicity, and Crash Durability

`Ag108/MoonCDB/native` (`publish_stream`) and `mooncdb publish` build a new CDB32 snapshot in a unique, exclusively created staging file in the destination directory, run full database consistency verification (`verify`) on the closed staging file, and then replace the target path.

## Visibility Atomicity vs. Crash Durability

MoonCDB explicitly separates **visibility atomicity** (whether concurrent readers ever observe a partial file) from **crash durability** (whether the replacement survives sudden power loss):

| Platform | Replacement Call | Visibility Atomicity | Open-Reader Behavior | File Sync | Directory Sync | Reported `durability` |
| --- | --- | --- | --- | --- | --- | --- |
| Linux (local POSIX FS) | `rename(staging, target)` | Atomic (`atomic_visibility: true`) | Existing open readers keep reading the old inode; new readers immediately see the new snapshot | `fflush` + `fsync(fd)` | `open(dir, O_DIRECTORY)` + `fsync(dir_fd)` | `full_synced` (or `not_synced` with `--no-sync`) |
| Windows (NTFS) | `MoveFileExW(..., MOVEFILE_REPLACE_EXISTING)` | Non-POSIX (`atomic_visibility: false`) | If an active reader holds the target open via standard `fopen("rb")`, replacement fails with sharing/access error (`Io`), preserving the existing database intact and cleaning up the staging file | `fflush` + `_commit(fd)` | Not supported for unprivileged handles | `file_synced_only` (or `not_synced` with `--no-sync`) |

`full_synced` records successful file and directory sync calls on a local Linux filesystem. Storage devices and filesystems can have different power-loss guarantees. The tests exercise system calls, reader visibility and error handling. They do not simulate a physical power cut. Use a trusted destination directory and keep its path stable during the operation.

## Failure States and Recovery

1. **Path conflict before build**: If `--input` and `--output` refer to the same underlying file (`is_same_file`), `publish` fails immediately with `InvalidState` (CLI exit `2`).
2. **Pre-commit failures** (staging creation, record write, spool/index budget limit, finish/header backfill, `verify` failure, or replacement failure):
   - All temporary spool files, the exclusive spool directory, and the staging file are removed.
   - The existing database at the target path remains byte-for-byte unchanged and readable.
   - CLI exits with code `2`.
3. **Post-commit sync failure**:
   - If the replacement call succeeded but a subsequent directory `fsync` failed, the new snapshot **may already be visible** to readers.
   - `publish_stream` returns `PublishOutcome::CommittedSyncFailed(report, detail)` instead of pretending the publish rolled back.
   - CLI prints a warning to `stderr` and exits with code `3`.

## Fault Injection Verification

`native/release_wbtest.mbt` injects deterministic faults at every phase via `PublishFault`:

- `BeforeStagingCreate`
- `DuringWriteRecord(index)`
- `BeforeFinish`
- `DuringHeaderBackfill` (writes the first descriptor, then interrupts the header rewrite)
- `CorruptBeforeVerify` (corrupts header bytes before `verify` runs)
- `BeforeCommit`
- `AfterCommitSync` (verifies `CommittedSyncFailed` is returned while the new snapshot is live)

For all pre-commit faults, tests re-open the target database and verify identical bytes and lookup results. A separate test rejects a staged database that exceeds the verifier's auxiliary index budget.

Run `python examples/safe_publish_snapshot.py CLI --report snapshot.json` on a local filesystem with hard-link support. The script checks input aliases, reopens the database after failures, compares SHA-256 and record contents, and checks for leftover files. On Linux it keeps an old file open across replacement and repeatedly reads the published path during 16 more replacements. On Windows it checks the sharing failure and retries after closing the reader. CI archives the results for each platform.
