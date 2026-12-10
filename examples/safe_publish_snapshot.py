"""Demonstrate verified snapshot publishing and failure protection."""

import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path


def main():
    cli = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="mooncdb-publish-example-") as directory:
        work = Path(directory)
        live_db = work / "live.cdb"

        # Publish v1 snapshot.
        v1_frame = b"+7,2:version->v1\n+4,3:mode->old\n\n"
        res1 = subprocess.check_output(
            [cli, "publish", "--output", live_db, "--json"],
            input=v1_frame,
            timeout=30,
        )
        rep1 = json.loads(res1.decode("utf-8"))
        assert rep1["status"] == "committed"
        assert rep1["records"] == 2
        v1_sha = hashlib.sha256(live_db.read_bytes()).hexdigest()

        # Attempt a broken publish; existing v1 snapshot must stay intact.
        bad = subprocess.run(
            [cli, "publish", "--output", live_db],
            input=b"+7,2:version->broken",
            capture_output=True,
            timeout=30,
        )
        assert bad.returncode == 2
        assert hashlib.sha256(live_db.read_bytes()).hexdigest() == v1_sha
        assert (
            subprocess.check_output(
                [cli, "get", live_db, "--key-hex", b"version".hex()], timeout=30
            )
            == b"v1"
        )

        # Publish v2 snapshot; replaces v1 after full verify.
        v2_frame = b"+7,2:version->v2\n+4,3:next->yes\n\n"
        res2 = subprocess.check_output(
            [cli, "publish", "--output", live_db, "--json"],
            input=v2_frame,
            timeout=30,
        )
        rep2 = json.loads(res2.decode("utf-8"))
        assert rep2["status"] == "committed"
        assert (
            subprocess.check_output(
                [cli, "get", live_db, "--key-hex", b"version".hex()], timeout=30
            )
            == b"v2"
        )
        miss = subprocess.run(
            [cli, "get", live_db, "--key-hex", b"mode".hex()],
            capture_output=True,
            timeout=30,
        )
        assert miss.returncode == 1

        # Confirm no staging or spool leftovers remain in the directory.
        remaining = [p.name for p in work.iterdir()]
        assert remaining == ["live.cdb"], remaining

        print(
            f"safe_publish_snapshot: v1->v2 published (durability={rep2['durability']}, "
            f"atomic_visibility={rep2['atomic_visibility']}), failed update preserved v1"
        )


if __name__ == "__main__":
    main()
