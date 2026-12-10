"""Demonstrate JSONL binary record roundtrip and ordered batch queries."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path


def main():
    cli = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="mooncdb-batch-example-") as directory:
        work = Path(directory)
        jsonl_in = work / "records.jsonl"
        jsonl_in.write_text(
            "\n".join(
                [
                    json.dumps({"key": "domain/tcp", "value": "53"}),
                    json.dumps({"key": "http-alt/tcp", "value": "591"}),
                    json.dumps({"key": "http-alt/tcp", "value": "8080"}),
                    json.dumps({"key_hex": "00ff0a", "value_hex": "deadbeef00"}),
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        db = work / "services.cdb"
        subprocess.run(
            [cli, "build", "--input", jsonl_in, "--format", "jsonl", "--output", db],
            check=True,
            timeout=30,
        )

        # Roundtrip dump as JSONL and rebuild.
        jsonl_dump = work / "dump.jsonl"
        subprocess.run(
            [cli, "dump", db, "--format", "jsonl", "--output", jsonl_dump],
            check=True,
            timeout=30,
        )
        rebuilt = work / "rebuilt.cdb"
        subprocess.run(
            [cli, "build", "--input", jsonl_dump, "--format", "jsonl", "--output", rebuilt],
            check=True,
            timeout=30,
        )
        assert rebuilt.read_bytes() == db.read_bytes()

        # Batch lookup preserving order, misses, and multi-value hits.
        batch_queries = "\n".join(
            [
                json.dumps({"key": "http-alt/tcp"}),
                json.dumps({"key": "missing/udp"}),
                json.dumps({"key_hex": "00ff0a"}),
            ]
        ).encode("utf-8") + b"\n"
        out = subprocess.check_output(
            [cli, "batch", db, "--format", "jsonl", "--all"],
            input=batch_queries,
            timeout=30,
        )
        results = [json.loads(line) for line in out.decode("utf-8").splitlines()]
        assert len(results) == 3
        assert results[0]["status"] == "hit"
        assert [bytes.fromhex(v) for v in results[0]["values_hex"]] == [b"591", b"8080"]
        assert results[1]["status"] == "miss"
        assert results[2]["status"] == "hit"
        assert results[2]["values_hex"] == ["deadbeef00"]

        print(
            f"batch_query_jsonl: roundtripped 4 JSONL records and completed 3 ordered batch queries"
        )


if __name__ == "__main__":
    main()
