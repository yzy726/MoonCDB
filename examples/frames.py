"""Reference cdbmake frames for the executable Python examples."""

import subprocess


def encode(records):
    frame = bytearray()
    for key, value in records:
        frame.extend(f"+{len(key)},{len(value)}:".encode("ascii"))
        frame.extend(key)
        frame.extend(b"->")
        frame.extend(value)
        frame.extend(b"\n")
    frame.extend(b"\n")
    return bytes(frame)


def decode(frame):
    records = []
    at = 0
    while frame[at : at + 1] == b"+":
        comma = frame.index(b",", at + 1)
        colon = frame.index(b":", comma + 1)
        key_length = int(frame[at + 1 : comma])
        value_length = int(frame[comma + 1 : colon])
        arrow = colon + 1 + key_length
        value = arrow + 2
        end = value + value_length
        if frame[arrow:value] != b"->" or frame[end : end + 1] != b"\n":
            raise ValueError("invalid cdbmake record boundaries")
        records.append((frame[colon + 1 : arrow], frame[value:end]))
        at = end + 1
    if frame[at:] != b"\n":
        raise ValueError("invalid cdbmake stream terminator")
    return records


def run(executable, *args, stdin=None, status=0, cwd=None):
    result = subprocess.run(
        [str(executable), *map(str, args)],
        input=stdin,
        capture_output=True,
        timeout=180,
        cwd=cwd,
    )
    if result.returncode != status:
        raise RuntimeError(
            f"{executable} {args[0]} exited {result.returncode}; "
            f"expected {status}: {result.stderr.decode(errors='replace')}"
        )
    return result.stdout
