"""Pre-registered 1,000,000-record (>256 MiB) spooled build, verify, and RSS benchmark.

Compares two deterministic 1,000,000-record datasets sharing the exact same keys
but with markedly different value sizes (8 bytes vs 256 bytes, yielding >256 MiB)
to prove bounded spooled construction does not load all values into memory.
"""

import argparse
import ctypes
import json
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import threading
import time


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
    spool_dir: Path,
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
            proc.stdin.write(b"".join(chunks))
        proc.stdin.write(b"\n")
        proc.stdin.close()
        proc.stdin = None
        stdout_bytes, stderr_bytes = proc.communicate(timeout=600)
    finally:
        stop.set()
        poller.join(timeout=2)

    elapsed = time.perf_counter() - start
    if proc.returncode != 0:
        raise RuntimeError(
            f"publish failed ({proc.returncode}): {stderr_bytes.decode('utf-8', 'replace')}"
        )
    report = json.loads(stdout_bytes.decode("utf-8"))

    # Separate standalone verify and stats timings.
    t_verify = time.perf_counter()
    v_out = subprocess.check_output([str(cli), "verify", str(db_path), "--json"], timeout=300)
    verify_sec = time.perf_counter() - t_verify
    v_data = json.loads(v_out.decode("utf-8"))

    t_stats = time.perf_counter()
    s_out = subprocess.check_output([str(cli), "stats", str(db_path), "--json"], timeout=120)
    stats_sec = time.perf_counter() - t_stats
    s_data = json.loads(s_out.decode("utf-8"))

    # Spot-check batch lookups (hits and misses).
    sample_indices = [0, 1, count // 2, count - 2, count - 1]
    queries = [f"k-{i:010d}".encode("ascii").hex() for i in sample_indices]
    queries.extend([b"k-missing-01".hex(), b"k-missing-02".hex()])
    b_out = subprocess.check_output(
        [str(cli), "batch", str(db_path), "--format", "hex"],
        input=("\n".join(queries) + "\n").encode("ascii"),
        timeout=60,
    )
    rows = [json.loads(line) for line in b_out.decode("utf-8").splitlines()]
    assert len(rows) == len(queries)
    for idx, rec_i in enumerate(sample_indices):
        assert rows[idx]["status"] == "hit"
        expected_val = f"{rec_i:08x}".encode("ascii") + pad
        assert bytes.fromhex(rows[idx]["value_hex"]) == expected_val
    for idx in range(len(sample_indices), len(queries)):
        assert rows[idx]["status"] == "miss"

    return {
        "records": count,
        "value_bytes": value_size,
        "file_bytes": report["file_bytes"],
        "max_index_bytes_budget": max_index_bytes,
        "max_open_spool_files_budget": max_open_files,
        "peak_open_spool_files": report["peak_open_spool_files"],
        "peak_spool_bytes": report["peak_spool_bytes"],
        "peak_rss_bytes": rss_info["peak_rss_bytes"],
        "publish_and_verify_seconds": round(elapsed, 3),
        "standalone_verify_seconds": round(verify_sec, 3),
        "stats_seconds": round(stats_sec, 3),
        "max_probe_length": v_data["max_probe_length"],
        "total_slots": s_data["total_slots"],
        "non_empty_buckets": s_data["non_empty_buckets"],
        "spot_checks_passed": len(queries),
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
    args = parser.parse_args()

    cli = args.cli.resolve()
    with tempfile.TemporaryDirectory(prefix="mooncdb-million-bench-") as directory:
        work = Path(directory)
        small_res = stream_dataset(
            cli,
            work / "small.cdb",
            work,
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
            work,
            args.records,
            args.large_value_bytes,
            args.max_index_bytes,
            args.max_open_files,
        )

    summary = {
        "platform": platform.platform(),
        "records": args.records,
        "small_values": small_res,
        "large_values": large_res,
    }
    if args.report:
        args.report.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
