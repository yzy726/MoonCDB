"""Demonstrate full database verification, fault detection, and stats diagnostics."""

import json
import struct
import subprocess
import sys
import tempfile
from pathlib import Path


def main():
    cli = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="mooncdb-verify-example-") as directory:
        work = Path(directory)
        db = work / "sample.cdb"
        frame = (
            b"+2,2:(a->v1\n"
            b"+2,2:)@->v2\n"
            b"+2,2:(a->v3\n"
            b"+5,3:alpha->123\n"
            b"\n"
        )
        subprocess.run([cli, "build", "--output", db], input=frame, check=True, timeout=30)

        verify_out = subprocess.check_output([cli, "verify", db, "--json"], timeout=30)
        verify_data = json.loads(verify_out.decode("utf-8"))
        assert verify_data["status"] == "ok"
        assert verify_data["records"] == 4

        stats_out = subprocess.check_output([cli, "stats", db, "--json"], timeout=30)
        stats_data = json.loads(stats_out.decode("utf-8"))
        assert stats_data["occupied_slots"] == 4
        assert stats_data["total_slots"] == 8

        # Fault sample 1: corrupt a slot hash while keeping bucket index intact.
        raw = bytearray(db.read_bytes())
        header_buckets = [struct.unpack_from("<II", raw, i * 8) for i in range(256)]
        first_non_empty = next(
            (off, slots) for off, slots in header_buckets if slots > 0
        )
        table_off, slots = first_non_empty
        for s in range(slots):
            slot_off = table_off + s * 8
            h, pos = struct.unpack_from("<II", raw, slot_off)
            if pos != 0:
                corrupt1 = bytearray(raw)
                struct.pack_into("<I", corrupt1, slot_off, h ^ 0x100)
                p1 = work / "bad_hash.cdb"
                p1.write_bytes(bytes(corrupt1))
                r1 = subprocess.run([cli, "verify", p1], capture_output=True, timeout=30)
                assert r1.returncode == 2

                # Fault sample 2: zero out an occupied slot (unindexed record).
                corrupt2 = bytearray(raw)
                struct.pack_into("<II", corrupt2, slot_off, 0, 0)
                p2 = work / "missing_index.cdb"
                p2.write_bytes(bytes(corrupt2))
                r2 = subprocess.run([cli, "verify", p2], capture_output=True, timeout=30)
                assert r2.returncode == 2
                break

        print(
            f"full_verify_and_stats: verified {verify_data['records']} records "
            f"(max_probe={stats_data['max_probe_length']}), detected 2 injected corruptions"
        )


if __name__ == "__main__":
    main()
