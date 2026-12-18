"""Verify narrow reads and native CLI lookups on a fixed 100,000-record dataset."""

import argparse
import hashlib
import json
from pathlib import Path
import tempfile
import time

from frames import encode, run
from offset_metrics import measure


COUNT = 100_000
QUERIES = (0, 1, 42, 256, 4_096, 65_535, 90_123, 99_999,
           100_000, 100_001, 100_042, 100_256, 104_096, 165_535, 190_123, 199_999)


def key(index):
    return f"item/{index}"


def value(index):
    return f"value/{index:06d}".encode("ascii")


def summarize(queries):
    return {
        "count": len(queries),
        "read_calls": sum(query["calls"] for query in queries),
        "read_bytes": sum(query["bytes"] for query in queries),
        "max_probes": max(query["probes"] for query in queries),
    }


def verify(cli, stats, directory):
    frame = encode((key(index).encode("ascii"), value(index)) for index in range(COUNT))
    database = Path(directory) / "offset.cdb"
    started = time.perf_counter()
    run(cli, "build", "--output", database, stdin=frame)
    build_seconds = time.perf_counter() - started
    size = database.stat().st_size
    started = time.perf_counter()
    opened, measurements = measure(stats, database, [key(index) for index in QUERIES])
    measured_seconds = time.perf_counter() - started
    started = time.perf_counter()
    for index, query in zip(QUERIES, measurements, strict=True):
        hit = index < COUNT
        assert query["hit"] == hit
        assert query["calls"] > 0 and query["bytes"] <= 4096 < size
        assert run(cli, "get", database, "--key-hex", key(index).encode().hex(),
                   status=0 if hit else 1) == (value(index) if hit else b"")
    cli_seconds = time.perf_counter() - started
    digest = hashlib.sha256(database.read_bytes()).hexdigest()
    assert size == 4_590_938
    assert digest == "40c136d5175675690d24bd0df47cbacce48d3da0ce5dcb13c2de95082218d99f"
    hits = summarize([query for query in measurements if query["hit"]])
    misses = summarize([query for query in measurements if not query["hit"]])
    for summary, calls, total, probes in [(hits, 35, 314, 3), (misses, 20, 160, 8)]:
        assert summary["count"] == 8
        assert summary["read_calls"] <= calls and summary["read_bytes"] <= total
        assert summary["max_probes"] <= probes
    return {
        "records": COUNT,
        "frames_sha256": hashlib.sha256(frame).hexdigest(),
        "database_bytes": size,
        "database_sha256": digest,
        "open": opened,
        "hits": hits,
        "misses": misses,
        "queries": measurements,
        "build_seconds": build_seconds,
        "counted_lookups_seconds": measured_seconds,
        "cli_checks_seconds": cli_seconds,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("stats", type=Path)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mooncdb-offset-") as work:
        report = verify(args.cli.resolve(), args.stats.resolve(), work)
    text = json.dumps(report, indent=2)
    if args.report:
        args.report.write_text(text + "\n", encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
