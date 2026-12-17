"""Check snapshot recovery, visibility to concurrent readers and durability reports."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import threading

from frames import run


V1 = b"+7,2:version->v1\n+4,3:mode->old\n\n"
V2 = b"+7,2:version->v2\n+4,3:next->yes\n\n"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def check(cli, work):
    db = work / "live.cdb"
    key = b"version".hex()
    windows = os.name == "nt"

    def publish(frame):
        report = json.loads(run(cli, "publish", "--output", db, "--json", stdin=frame))
        assert report["status"] == "committed" and report["records"] == 2
        assert report["atomic_visibility"] == (not windows)
        assert report["durability"] == ("file_synced_only" if windows else "full_synced")
        return report

    publish(V1)
    old = db.read_bytes()
    preserved = {}

    def reject(name, frame, *args):
        run(cli, "publish", "--output", db, *args, stdin=frame, status=2)
        preserved[name] = digest(db.read_bytes())
        assert preserved[name] == digest(old)
        assert run(cli, "get", db, "--key-hex", key) == b"v1"
        assert run(cli, "dump", db) == V1

    reject("truncated_input", V2[:-2])
    reject("spool_creation", V2, "--max-open-files", "0")
    reject("bucket_budget", V2, "--max-index-bytes", "15")
    reject("spool_budget", V2, "--max-index-bytes", "16", "--max-spool-bytes", "0")
    # Use a valid frame as input through a hard link so only the identity
    # check can prevent replacing the source with a new database.
    source = work / "source.frames"
    source.write_bytes(V2)
    target = work / "alias.frames"
    target.hardlink_to(source)
    result = subprocess.run(
        [cli, "publish", "--input", source, "--output", target],
        capture_output=True, timeout=30,
    )
    assert result.returncode == 2 and b"same file" in result.stderr
    assert target.samefile(source) and target.read_bytes() == V2
    target.unlink()
    source.unlink()
    assert list(work.iterdir()) == [db]

    with db.open("rb") as existing:
        if windows:
            reject("reader_lock", V2)
        else:
            publish(V2)
            assert run(cli, "get", db, "--key-hex", key) == b"v2"
        assert existing.read() == old
    report = publish(V2)
    new = db.read_bytes()
    assert old != new and run(cli, "dump", db) == V2
    assert run(cli, "get", db, "--key-hex", key) == b"v2"
    assert run(cli, "get", db, "--key-hex", b"mode".hex(), status=1) == b""

    # Exercise opens during real renames, including the transition itself.
    observed = set()
    if not windows:
        done = threading.Event()
        started = threading.Event()
        saw_v1 = threading.Event()
        errors = []

        def read_snapshots():
            try:
                while not done.is_set():
                    data = db.read_bytes()
                    if data not in (old, new):
                        raise AssertionError("partial snapshot observed")
                    observed.add(digest(data))
                    if data == old:
                        saw_v1.set()
                    started.set()
            except Exception as exc:
                errors.append(exc)

        observer = threading.Thread(target=read_snapshots)
        observer.start()
        try:
            assert started.wait(5)
            for frame in (V1, V2) * 8:
                publish(frame)
                assert saw_v1.wait(5)
        finally:
            done.set()
            observer.join()
        assert not errors, errors
        assert observed == {digest(old), digest(new)}

    assert list(work.iterdir()) == [db]
    return {
        "platform": platform.platform(),
        "durability": report["durability"],
        "atomic_visibility": report["atomic_visibility"],
        "old_sha256": digest(old),
        "new_sha256": digest(new),
        "preserved_sha256": preserved,
        "hard_link_conflict_rejected": True,
        "concurrent_reader_sha256": sorted(observed),
        "open_reader": "replacement_blocked" if windows else "old_inode_preserved",
        "leftover_files": 0,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mooncdb-publish-") as directory:
        result = check(args.cli.resolve(), Path(directory))
    text = json.dumps(result, indent=2)
    if args.report:
        args.report.write_text(text + "\n", encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
