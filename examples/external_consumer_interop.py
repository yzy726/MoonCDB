"""Demonstrate verified published snapshot consumption by external CDB tools.

Checks Postfix `postmap -q` (only when `postmap` is installed and supports the
`cdb` map type) and TinyCDB `cdb` (when installed), alongside MoonCDB's own
`verify` and `batch` checks.
"""

import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def postmap_supports_cdb() -> bool:
    if not shutil.which("postmap"):
        return False
    res = subprocess.run(
        ["postconf", "-m"], capture_output=True, text=True, timeout=10
    )
    return res.returncode == 0 and "cdb" in res.stdout.splitlines()


def main():
    cli = Path(sys.argv[1]).resolve()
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

        checked = ["mooncdb"]
        if shutil.which("cdb"):
            out = subprocess.check_output(
                ["cdb", "-q", str(db), "example.com"], timeout=15
            )
            assert out == b"192.0.2.10"
            checked.append("tinycdb")

        if postmap_supports_cdb():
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
