"""Run the counting ReadAt example on a built database."""

from frames import run


def measure(executable, database, keys):
    lines = run(executable, database, *keys).decode("ascii").splitlines()
    marker, open_calls, open_bytes = lines[0].split()
    assert marker == "open" and (int(open_calls), int(open_bytes)) == (1, 2048)
    queries = []
    for key, line in zip(keys, lines[1:], strict=True):
        hit, calls, count, probes = map(int, line.split())
        assert hit in (0, 1)
        queries.append(
            {"key": key, "hit": bool(hit), "calls": calls, "bytes": count, "probes": probes}
        )
    return {"calls": int(open_calls), "bytes": int(open_bytes)}, queries
