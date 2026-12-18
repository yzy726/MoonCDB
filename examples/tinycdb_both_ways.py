"""Build and query the same binary records in MoonCDB and TinyCDB 0.81."""

import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import urllib.request

from frames import decode, encode, run


VERSION = "0.81"
SOURCE_URL = f"https://deb.debian.org/debian/pool/main/t/tinycdb/tinycdb_{VERSION}.orig.tar.gz"
SOURCE_SHA256 = "469de2d445bf54880f652f4b6dc95c7cdf6f5502c35524a45b2122d70d47ebc2"
RECORDS = [
    (b"domain/tcp", b"53"),
    (b"(a", b"first"),
    (b")@", b"same hash, different key"),
    (b"\x00\xff\n->", b"\xfe\x00->\n"),
    (b"(a", b"second"),
    (b"", b""),
    (b"(a", b"first"),
    (b"empty-value", b""),
    (b"\x00\xff\n->", b"another\nvalue"),
]
LIB_SOURCES = [
    "cdb_init.c", "cdb_find.c", "cdb_findnext.c", "cdb_seq.c", "cdb_seek.c",
    "cdb_pack.c", "cdb_unpack.c", "cdb_make_add.c", "cdb_make_put.c",
    "cdb_make.c", "cdb_hash.c",
]


def compile_reference(work, archive):
    if archive is None:
        archive = work / "tinycdb.tar.gz"
        with urllib.request.urlopen(SOURCE_URL, timeout=30) as source:
            archive.write_bytes(source.read(1024 * 1024))
    if hashlib.sha256(archive.read_bytes()).hexdigest() != SOURCE_SHA256:
        raise ValueError("TinyCDB archive checksum mismatch")
    with tarfile.open(archive) as source:
        source.extractall(work, filter="data")
    tree = work / f"tinycdb-{VERSION}"
    helper = Path(__file__).resolve().parents[1] / "tests" / "tinycdb_probe.c"
    windows = os.name == "nt"
    compiler = os.environ.get("CC", "gcc" if windows else "cc")
    flags = ["-std=gnu11", "-O2", "-D_FILE_OFFSET_BITS=64"]
    if windows:
        flags += ["-Dfsync=_commit", "-include", "unistd.h", "-Wno-attributes"]
    entry = work / "tinycdb_main.o"
    executable = work / ("tinycdb.exe" if windows else "tinycdb")
    subprocess.run(
        [compiler, *flags, "-Dmain=tinycdb_main", "-c", "cdb.c", "-o", str(entry)],
        cwd=tree,
        check=True,
        timeout=120,
    )
    subprocess.run(
        [compiler, *flags, "-I.", *LIB_SOURCES, str(entry), str(helper), "-o", str(executable)],
        cwd=tree,
        check=True,
        timeout=120,
    )
    return executable


def check(compatible_cli, tinycdb, work):
    frame = encode(RECORDS)
    run(tinycdb, "-c", "tiny.cdb", stdin=frame, cwd=work)
    run(compatible_cli, "build", "--output", "moon.cdb", stdin=frame, cwd=work)
    for db in ("tiny.cdb", "moon.cdb"):
        verification = json.loads(run(compatible_cli, "verify", db, "--json", cwd=work))
        assert verification["records"] == verification["occupied_slots"] == len(RECORDS)
        for key in sorted({key for key, _ in RECORDS}):
            expected = Counter(value for record_key, value in RECORDS if record_key == key)
            upstream = decode(run(tinycdb, "--binary-get", db, key.hex(), cwd=work))
            matches = decode(run(compatible_cli, "get", db, "--key-hex", key.hex(), "--all", cwd=work))
            assert Counter(value for _, value in upstream) == expected
            assert Counter(value for _, value in matches) == expected
            assert all(record_key == key for record_key, _ in upstream + matches)
            assert run(compatible_cli, "get", db, "--key-hex", key.hex(), cwd=work) == upstream[0][1]
        assert run(tinycdb, "--binary-get", db, "cacafe", status=100, cwd=work) == b""
        assert run(compatible_cli, "get", db, "--key-hex", "cacafe", status=1, cwd=work) == b""

    moon_dump = run(compatible_cli, "dump", "tiny.cdb", cwd=work)
    tiny_dump = run(tinycdb, "-d", "moon.cdb", cwd=work)
    assert decode(moon_dump) == decode(tiny_dump) == RECORDS
    assert moon_dump == tiny_dump == frame
    run(compatible_cli, "build", "--output", "moon-rebuilt.cdb", stdin=tiny_dump, cwd=work)
    run(tinycdb, "-c", "tiny-rebuilt.cdb", stdin=moon_dump, cwd=work)
    assert run(tinycdb, "-d", "moon-rebuilt.cdb", cwd=work) == frame
    assert run(compatible_cli, "dump", "tiny-rebuilt.cdb", cwd=work) == frame
    print(f"TinyCDB {VERSION}: {len(RECORDS)} records, both build/get/dump directions and rebuild passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--archive", type=Path, help="already downloaded TinyCDB source archive")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mooncdb-tinycdb-") as directory:
        work = Path(directory)
        tinycdb = compile_reference(work, args.archive)
        check(args.cli.resolve(), tinycdb, work)


if __name__ == "__main__":
    main()
