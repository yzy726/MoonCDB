"""Pre-registered 1,000,000-record (>256 MiB) spooled build, verify, and RSS benchmark.

Compares two deterministic 1,000,000-record datasets sharing the exact same keys
but with markedly different value sizes (8 bytes vs 256 bytes, yielding >256 MiB)
to prove bounded spooled construction does not load all values into memory.
"""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import threading
import time

from frames import decode, run
from tinycdb_both_ways import SOURCE_SHA256, VERSION, compile_reference

# Fixed digests for the original one-million-key workloads. The two platforms
# must agree on both the stream and the serialized database.
EXPECTED_SHA256 = {
    8: (
        "bac2ffa7dc16744903355363c99c61805c9f51b88cacc7c3b34b3c3e7e89295e",
        "ad718fa1a75d9d2338061f90e2bdb3a3de99821c766dcc6f3f6d168cc02b5bb1",
    ),
    256: (
        "9876db287e58912e061f64e783669a93c183603329b56a17773424dfa6b9b7b8",
        "0e77ebb3e13077c0f90636cbba83a29ce5e9d564d20b10021eea633184594d35",
    ),
}


def poll_peak_rss_windows(proc: subprocess.Popen, result: dict, stop: threading.Event):
    from ctypes import wintypes

    class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
        _fields_ = [
            ("cb", wintypes.DWORD),
            ("PageFaultCount", wintypes.DWORD),
            ("PeakWorkingSetSize", ctypes.c_size_t),
            ("WorkingSetSize", ctypes.c_size_t),
            ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
            ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
            ("PagefileUsage", ctypes.c_size_t),
            ("PeakPagefileUsage", ctypes.c_size_t),
        ]

    kernel32 = ctypes.windll.kernel32
    psapi = ctypes.windll.psapi
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    psapi.GetProcessMemoryInfo.argtypes = [
        wintypes.HANDLE, ctypes.POINTER(PROCESS_MEMORY_COUNTERS), wintypes.DWORD,
    ]
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    handle = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, proc.pid)
    if not handle:
        return
    try:
        pmc = PROCESS_MEMORY_COUNTERS()
        pmc.cb = ctypes.sizeof(pmc)
        peak = 0
        while not stop.is_set():
            if psapi.GetProcessMemoryInfo(handle, ctypes.byref(pmc), pmc.cb):
                if pmc.PeakWorkingSetSize > peak:
                    peak = pmc.PeakWorkingSetSize
            time.sleep(0.05)
        if psapi.GetProcessMemoryInfo(handle, ctypes.byref(pmc), pmc.cb):
            if pmc.PeakWorkingSetSize > peak:
                peak = pmc.PeakWorkingSetSize
        result["peak_rss_bytes"] = peak
    finally:
        kernel32.CloseHandle(handle)


def poll_peak_rss_linux(proc: subprocess.Popen, result: dict, stop: threading.Event):
    status_path = Path(f"/proc/{proc.pid}/status")
    peak = 0
    while not stop.is_set():
        try:
            for line in status_path.read_text(encoding="utf-8").splitlines():
                if line.startswith("VmHWM:"):
                    kb = int(line.split()[1])
                    if kb * 1024 > peak:
                        peak = kb * 1024
                    break
        except OSError:
            break
        time.sleep(0.05)
    result["peak_rss_bytes"] = peak


def stream_dataset(
    cli: Path,
    db_path: Path,
    tinycdb: Path,
    count: int,
    value_size: int,
    max_index_bytes: int,
    max_open_files: int,
) -> dict:
    cmd = [
        str(cli),
        "publish",
        "--output",
        str(db_path),
        "--max-index-bytes",
        str(max_index_bytes),
        "--max-open-files",
        str(max_open_files),
        "--no-sync",
        "--json",
    ]
    frames_hash = hashlib.sha256()
    start = time.perf_counter()
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    rss_info = {"peak_rss_bytes": 0}
    stop = threading.Event()
    poller = threading.Thread(
        target=poll_peak_rss_windows if os.name == "nt" else poll_peak_rss_linux,
        args=(proc, rss_info, stop),
        daemon=True,
    )
    poller.start()

    # Stream records in 10,000-record batches so Python itself stays low-memory.
    pad = (b"0123456789abcdef" * ((value_size // 16) + 2))[: max(0, value_size - 8)]
    batch_size = 10000
    assert proc.stdin is not None
    try:
        for base in range(0, count, batch_size):
            end = min(count, base + batch_size)
            chunks = []
            for i in range(base, end):
                key = f"k-{i:010d}".encode("ascii")
                val = f"{i:08x}".encode("ascii") + pad
                chunks.append(
                    f"+{len(key)},{len(val)}:".encode("ascii")
                    + key
                    + b"->"
                    + val
                    + b"\n"
                )
            batch = b"".join(chunks)
            frames_hash.update(batch)
            proc.stdin.write(batch)
        frames_hash.update(b"\n")
        proc.stdin.write(b"\n")
        proc.stdin.close()
        proc.stdin = None
        stdout_bytes, stderr_bytes = proc.communicate(timeout=600)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        stop.set()
        poller.join(timeout=2)

    elapsed = time.perf_counter() - start
    if proc.returncode != 0:
        raise RuntimeError(
            f"publish failed ({proc.returncode}): {stderr_bytes.decode('utf-8', 'replace')}"
        )
    report = json.loads(stdout_bytes.decode("utf-8"))
    assert report["status"] == "committed" and report["records"] == count
    assert report["file_bytes"] == db_path.stat().st_size == 2048 + count * (36 + value_size)
    assert 0 < report["peak_index_bytes"] <= max_index_bytes
    assert report["peak_open_spool_files"] <= max_open_files
    assert report["peak_spool_bytes"] <= count * 8
    assert not list(db_path.parent.glob("*.staging.*"))
    assert not list(db_path.parent.glob(".mooncdb-spool-*"))

    # Separate standalone verify and stats timings.
    t_verify = time.perf_counter()
    v_out = subprocess.check_output([str(cli), "verify", str(db_path), "--json"], timeout=300)
    verify_sec = time.perf_counter() - t_verify
    v_data = json.loads(v_out.decode("utf-8"))

    t_stats = time.perf_counter()
    s_out = subprocess.check_output([str(cli), "stats", str(db_path), "--json"], timeout=120)
    stats_sec = time.perf_counter() - t_stats
    s_data = json.loads(s_out.decode("utf-8"))
    assert v_data["status"] == "ok" and v_data["records"] == count
    assert s_data["occupied_slots"] == count and s_data["total_slots"] == 2 * count
    for key in s_data.keys() & v_data.keys():
        assert s_data[key] == v_data[key], key

    # Spot-check batch lookups (hits and misses).
    sample_indices = [0, 1, count // 2, count - 2, count - 1]
    queries = [f"k-{i:010d}".encode("ascii").hex() for i in sample_indices]
    queries.extend([b"k-missing-01".hex(), b"k-missing-02".hex()])
    t_batch = time.perf_counter()
    b_out = subprocess.check_output(
        [str(cli), "batch", str(db_path), "--format", "hex"],
        input=("\n".join(queries) + "\n").encode("ascii"),
        timeout=60,
    )
    batch_sec = time.perf_counter() - t_batch
    rows = [json.loads(line) for line in b_out.decode("utf-8").splitlines()]
    assert len(rows) == len(queries)
    assert [row["key_hex"] for row in rows] == queries
    # Query this exact snapshot with TinyCDB's independent binary C API.
    # Relative paths also work when Windows' temporary directory is non-ASCII.
    for idx, rec_i in enumerate(sample_indices):
        assert rows[idx]["status"] == "hit"
        expected_val = f"{rec_i:08x}".encode("ascii") + pad
        assert bytes.fromhex(rows[idx]["value_hex"]) == expected_val
        output = run(tinycdb, "--binary-get", db_path.name, queries[idx], cwd=db_path.parent)
        assert decode(output) == [(bytes.fromhex(queries[idx]), expected_val)]
    for idx in range(len(sample_indices), len(queries)):
        assert rows[idx]["status"] == "miss"
        assert run(tinycdb, "--binary-get", db_path.name, queries[idx],
                   status=100, cwd=db_path.parent) == b""
    with db_path.open("rb") as f:
        db_hash = hashlib.file_digest(f, "sha256").hexdigest()
    if count == 1_000_000 and value_size in EXPECTED_SHA256:
        assert (frames_hash.hexdigest(), db_hash) == EXPECTED_SHA256[value_size]

    return {
        "records": count,
        "value_bytes": value_size,
        "file_bytes": report["file_bytes"],
        "frames_sha256": frames_hash.hexdigest(),
        "database_sha256": db_hash,
        "max_index_bytes_budget": max_index_bytes,
        "peak_index_bytes": report["peak_index_bytes"],
        "max_open_spool_files_budget": max_open_files,
        "peak_open_spool_files": report["peak_open_spool_files"],
        "peak_spool_bytes": report["peak_spool_bytes"],
        "peak_rss_bytes": rss_info["peak_rss_bytes"],
        "publish_and_verify_seconds": round(elapsed, 3),
        "standalone_verify_seconds": round(verify_sec, 3),
        "stats_seconds": round(stats_sec, 3),
        "batch_seconds": round(batch_sec, 6),
        "max_probe_length": v_data["max_probe_length"],
        "total_slots": s_data["total_slots"],
        "non_empty_buckets": s_data["non_empty_buckets"],
        "spot_checks_passed": len(queries),
        "tinycdb_checks_passed": len(queries),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--records", type=int, default=1_000_000)
    parser.add_argument("--small-value-bytes", type=int, default=8)
    parser.add_argument("--large-value-bytes", type=int, default=256)
    parser.add_argument("--max-index-bytes", type=int, default=4 * 1024 * 1024)
    parser.add_argument("--max-open-files", type=int, default=16)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--archive", type=Path, help="offline TinyCDB 0.81 source tarball")
    args = parser.parse_args()
    if not (5 <= args.records <= 2_000_000 and 8 <= args.small_value_bytes < args.large_value_bytes):
        parser.error("require 5..2000000 records and 8 <= small value bytes < large value bytes")

    cli = args.cli.resolve()
    with tempfile.TemporaryDirectory(prefix="mooncdb-million-bench-") as directory:
        work = Path(directory)
        tinycdb = compile_reference(work, args.archive)
        small_res = stream_dataset(
            cli,
            work / "small.cdb",
            tinycdb,
            args.records,
            args.small_value_bytes,
            args.max_index_bytes,
            args.max_open_files,
        )
        # Remove small.cdb before writing large.cdb to keep temp disk tidy.
        (work / "small.cdb").unlink(missing_ok=True)
        large_res = stream_dataset(
            cli,
            work / "large.cdb",
            tinycdb,
            args.records,
            args.large_value_bytes,
            args.max_index_bytes,
            args.max_open_files,
        )

    if args.records == 1_000_000 and (args.small_value_bytes, args.large_value_bytes) == (8, 256):
        assert large_res["file_bytes"] > 256 * 1024 * 1024
        assert small_res["peak_rss_bytes"] > 0
        assert 0 < large_res["peak_rss_bytes"] < large_res["file_bytes"]
        assert small_res["peak_index_bytes"] == large_res["peak_index_bytes"]
        assert small_res["peak_spool_bytes"] == large_res["peak_spool_bytes"] > 0
    summary = {
        "platform": platform.platform(),
        "tinycdb_version": VERSION,
        "tinycdb_source_sha256": SOURCE_SHA256,
        "rss_scope": "publish process including full verify, excluding generator and TinyCDB",
        "cache_policy": "no cache flush between publish, verify, stats and lookups",
        "rss_delta_bytes": large_res["peak_rss_bytes"] - small_res["peak_rss_bytes"],
        "records": args.records,
        "small_values": small_res,
        "large_values": large_res,
    }
    if args.report:
        args.report.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
