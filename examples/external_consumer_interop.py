"""Demonstrate verified published snapshot consumption by external CDB tools.

Always use an independent Python file reader. Opt in to Postfix only in an
isolated environment after probing this file with a compatible cdb utility.
"""

import argparse
import json
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path


def lookup(path, key):
    """Minimal consumer of trusted, verified CDB32 snapshots."""
    h = 5381
    for byte in key:
        h = ((h * 33) ^ byte) & 0xFFFFFFFF
    with path.open("rb") as f:
        def pair(offset):
            f.seek(offset)
            return struct.unpack("<II", f.read(8))

        offset, size = pair((h & 255) * 8)
        for probe in range(size):
            slot = ((h >> 8) + probe) % size
            candidate, pos = pair(offset + 8 * slot)
            if not pos:
                return None
            if candidate == h:
                key_len, value_len = pair(pos)
                if key_len == len(key) and f.read(key_len) == key:
                    return f.read(value_len)
    return None


def postmap_supports_cdb() -> bool:
    if not shutil.which("postmap") or not shutil.which("postconf"):
        return False
    res = subprocess.run(
        ["postconf", "-m"], capture_output=True, text=True, timeout=10
    )
    return res.returncode == 0 and "cdb" in res.stdout.splitlines()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--postfix", action="store_true",
                        help="also check postmap in an isolated cdb-enabled installation")
    args = parser.parse_args()
    cli = args.cli.resolve()
    with tempfile.TemporaryDirectory(prefix="mooncdb-external-example-") as directory:
        work = Path(directory)
        db = work / "routing.cdb"
        frame = (
            b"+11,10:example.com->192.0.2.10\n"
            b"+12,10:mail.example->192.0.2.25\n"
            b"\n"
        )
        subprocess.run(
            [cli, "publish", "--output", db], input=frame, check=True, timeout=30
        )
        vdata = json.loads(
            subprocess.check_output([cli, "verify", db, "--json"], timeout=30).decode(
                "utf-8"
            )
        )
        assert vdata["status"] == "ok"

        assert lookup(db, b"example.com") == b"192.0.2.10"
        assert lookup(db, b"mail.example") == b"192.0.2.25"
        assert lookup(db, b"unknown.test") is None
        checked = ["mooncdb", "python-struct"]
        if shutil.which("cdb"):
            out = subprocess.check_output(
                ["cdb", "-q", str(db), "example.com"], timeout=15
            )
            assert out == b"192.0.2.10"
            checked.append("tinycdb")

        if args.postfix:
            if "tinycdb" not in checked or not postmap_supports_cdb():
                parser.error("--postfix requires TinyCDB and a Postfix cdb backend")
            # Postfix postmap takes the path without the .cdb suffix.
            base = str(db.with_suffix(""))
            out = subprocess.check_output(
                ["postmap", "-q", "example.com", f"cdb:{base}"], timeout=15
            )
            assert out.strip() == b"192.0.2.10"
            checked.append("postfix-postmap")

        batch_in = b'{"key":"example.com"}\n{"key":"unknown.test"}\n'
        batch_out = subprocess.check_output(
            [cli, "batch", db, "--format", "jsonl"], input=batch_in, timeout=30
        )
        rows = [json.loads(line) for line in batch_out.decode("utf-8").splitlines()]
        assert rows[0]["status"] == "hit"
        assert bytes.fromhex(rows[0]["value_hex"]) == b"192.0.2.10"
        assert rows[1]["status"] == "miss"

        print(
            f"external_consumer_interop: verified published DB with consumers={checked}"
        )


if __name__ == "__main__":
    main()
