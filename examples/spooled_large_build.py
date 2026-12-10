"""Demonstrate bounded per-bucket spooled building and budget enforcement."""

import subprocess
import sys
import tempfile
from pathlib import Path


def make_frames(count: int) -> bytes:
    parts = []
    for i in range(count):
        key = f"bucket-key-{i:05d}".encode("ascii")
        val = f"payload-{i:05d}-{'x' * 64}".encode("ascii")
        parts.append(f"+{len(key)},{len(val)}:".encode("ascii") + key + b"->" + val + b"\n")
    parts.append(b"\n")
    return b"".join(parts)


def main():
    cli = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="mooncdb-spool-example-") as directory:
        work = Path(directory)
        frames = work / "input.cdbmake"
        frames.write_bytes(make_frames(2000))

        regular = work / "regular.cdb"
        spooled = work / "spooled.cdb"
        subprocess.run(
            [cli, "build", "--input", frames, "--output", regular],
            check=True,
            timeout=30,
        )
        subprocess.run(
            [
                cli,
                "build",
                "--input",
                frames,
                "--output",
                spooled,
                "--spool-dir",
                work,
                "--max-index-bytes",
                "4096",
                "--max-open-files",
                "4",
            ],
            check=True,
            timeout=30,
        )
        assert regular.read_bytes() == spooled.read_bytes()
        subprocess.run([cli, "verify", spooled], check=True, timeout=30)

        # Demonstrate single-bucket index budget rejection with bucket diagnostic.
        hot = work / "hot.cdbmake"
        hot.write_bytes(b"+3,1:dup->1\n+3,1:dup->2\n\n")
        rejected = work / "rejected.cdb"
        res = subprocess.run(
            [
                cli,
                "build",
                "--input",
                hot,
                "--output",
                rejected,
                "--spool-dir",
                work,
                "--max-index-bytes",
                "16",
            ],
            capture_output=True,
            timeout=30,
        )
        assert res.returncode == 2
        assert b"bucket" in res.stderr
        assert not rejected.exists()
        print(
            f"spooled_large_build: 2000 records ({spooled.stat().st_size} bytes) matched in-memory build and passed verify"
        )


if __name__ == "__main__":
    main()
