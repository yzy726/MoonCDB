"""Normalize IANA service/port rows and query a fixed registry snapshot."""

import argparse
import csv
import hashlib
import json
from pathlib import Path
import re
import tempfile

from frames import decode, encode, run
from offset_metrics import measure


SNAPSHOT = Path(__file__).with_name("data") / "services.csv"
SOURCE_SHA256 = "c4347af15b8942eb52d0ae8a4fb9eb337c309fe8c2d73ddab266051d4ee4fb4c"
PROTOCOLS = {"tcp", "udp", "sctp", "dccp"}
SERVICE = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
PORT = re.compile(r"[0-9]{1,5}(?:-[0-9]{1,5})?")
EXPECTED = {
    "domain/tcp": [b"53"],
    "https/tcp": [b"443"],
    "http-alt/tcp": [b"591", b"8008", b"8080"],
    "mooncdb-no-such-service/tcp": [],
}


def normalized(rows):
    for row in rows:
        service = row["Service Name"].strip().lower()
        protocol = row["Transport Protocol"].strip().lower()
        port = row["Port Number"].strip()
        if protocol not in PROTOCOLS or not SERVICE.fullmatch(service) or not PORT.fullmatch(port):
            continue
        if not any("a" <= char <= "z" for char in service):
            continue
        numbers = [int(number) for number in port.split("-")]
        if not 1 <= numbers[0] <= numbers[-1] <= 65535:
            continue
        yield service, protocol, "-".join(map(str, numbers))


def normalize(source, output):
    if hashlib.sha256(source.read_bytes()).hexdigest() != SOURCE_SHA256:
        raise ValueError("IANA source checksum differs from the pinned snapshot")
    with source.open(encoding="utf-8-sig", newline="") as raw:
        with output.open("x", encoding="ascii", newline="") as target:
            writer = csv.writer(target, lineterminator="\n")
            writer.writerow(("service", "protocol", "port"))
            writer.writerows(normalized(csv.DictReader(raw)))


def verify(cli, stats, work):
    with SNAPSHOT.open(encoding="ascii", newline="") as source:
        records = [
            (f"{row['service']}/{row['protocol']}".encode("ascii"), row["port"].encode("ascii"))
            for row in csv.DictReader(source)
        ]
    database = Path(work) / "services.cdb"
    frame = encode(records)
    run(cli, "build", "--output", database, stdin=frame)
    assert run(cli, "dump", database) == frame
    for key, values in EXPECTED.items():
        binary_key = key.encode("ascii")
        output = run(cli, "get", database, "--key-hex", binary_key.hex(), "--all",
                     status=0 if values else 1)
        if values:
            assert decode(output) == [(binary_key, value) for value in values]
        else:
            assert output == b""
    opened, queries = measure(stats, database, list(EXPECTED))
    size = database.stat().st_size
    assert len(records) == 11_542 and size == 471_540
    assert hashlib.sha256(SNAPSHOT.read_bytes()).hexdigest() == (
        "b8504509d745382b743de36380a5c518ef8b53a3a8e4395577996838f31511f7"
    )
    report = json.loads(run(cli, "verify", database, "--json"))
    assert report["records"] == len(records) and report["file_bytes"] == size
    for result in queries:
        expected = EXPECTED[result["key"]]
        assert result["hit"] == bool(expected) and result["bytes"] < size
        result["values"] = [value.decode("ascii") for value in expected]
    return {
        "records": len(records),
        "source_sha256": SOURCE_SHA256,
        "snapshot_sha256": hashlib.sha256(SNAPSHOT.read_bytes()).hexdigest(),
        "database_bytes": size,
        "open": opened,
        "queries": queries,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    snapshot = commands.add_parser("normalize", help="reproduce services.csv")
    snapshot.add_argument("source", type=Path)
    snapshot.add_argument("output", type=Path)
    example = commands.add_parser("demo", help="build and query the pinned snapshot")
    example.add_argument("cli", type=Path)
    example.add_argument("stats", type=Path)
    example.add_argument("--report", type=Path)
    args = parser.parse_args()
    if args.command == "normalize":
        normalize(args.source, args.output)
        return
    with tempfile.TemporaryDirectory(prefix="mooncdb-services-") as work:
        report = verify(args.cli.resolve(), args.stats.resolve(), work)
    text = json.dumps(report, indent=2)
    if args.report:
        args.report.write_text(text + "\n", encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
