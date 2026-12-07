"""Round-trip binary frames through MoonCDB without a text encoding."""

import argparse
from pathlib import Path
import tempfile

from frames import encode, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    cli = parser.parse_args().cli.resolve()
    key = b"\x00\n\xff->"
    value = bytes(range(256))
    frames = encode([(key, value), (b"", b"")])
    with tempfile.TemporaryDirectory(prefix="mooncdb-roundtrip-") as work:
        run(cli, "build", "--output", "binary.cdb", stdin=frames, cwd=work)
        dumped = run(cli, "dump", "binary.cdb", cwd=work)
        assert dumped == frames
        run(cli, "build", "--output", "rebuilt.cdb", stdin=dumped, cwd=work)
        assert run(cli, "get", "rebuilt.cdb", "--key-hex", key.hex(), cwd=work) == value
        assert run(cli, "get", "rebuilt.cdb", "--key-hex", "", cwd=work) == b""
    print("binary_roundtrip: identical frames and all 256 byte values preserved")


if __name__ == "__main__":
    main()
