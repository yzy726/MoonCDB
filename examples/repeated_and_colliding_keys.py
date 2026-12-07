"""Load duplicate keys and two distinct keys with the same CDB hash."""

import argparse
from pathlib import Path
import tempfile

from frames import decode, encode, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    cli = parser.parse_args().cli.resolve()
    # The two keys both hash to 0x0059674c.
    first = b"(a"
    second = b")@"
    records = [(first, b"X"), (second, b"Y"), (first, b"Z"), (first, b"X")]
    with tempfile.TemporaryDirectory(prefix="mooncdb-collisions-") as work:
        run(cli, "build", "--output", "keys.cdb", stdin=encode(records), cwd=work)
        assert run(cli, "get", "keys.cdb", "--key-hex", first.hex(), cwd=work) == b"X"
        assert run(cli, "get", "keys.cdb", "--key-hex", second.hex(), cwd=work) == b"Y"
        matching = run(cli, "get", "keys.cdb", "--key-hex", first.hex(), "--all", cwd=work)
        assert decode(matching) == [(first, b"X"), (first, b"Z"), (first, b"X")]
        assert decode(run(cli, "dump", "keys.cdb", cwd=work)) == records
    print("repeated_and_colliding_keys: full-key comparison, duplicate counts, and order passed")


if __name__ == "__main__":
    main()
