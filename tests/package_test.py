"""Package 0.2.0, install its CLI, and run an independent library consumer."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
LOCAL_ONLY = {
    "goal.md", "ai_usage.md", "agents.md", "claude.md", "copilot-instructions.md",
    "interop.md", "benchmarks.md", ".agent-workplace", ".agents", ".codex", ".local",
    "项目申报书.md",
}


def moon(*args, cwd):
    subprocess.run(["moon", *args], cwd=cwd, check=True, timeout=240)


def package(destination):
    moon("package", "--frozen", "--target-dir", str(destination), cwd=ROOT)
    archives = list(destination.rglob("*.zip"))
    assert len(archives) == 1, archives
    return archives[0]


def verify(archive, work):
    unpacked = work / "unpacked"
    with zipfile.ZipFile(archive) as source:
        for path in source.namelist():
            parts = path.lower().split("/")
            assert not any(part in LOCAL_ONLY for part in parts), path
            assert not any(part.startswith("acceptance") and part.endswith(".md") for part in parts), path
        source.extractall(unpacked)
    candidates = [
        path.parent
        for path in unpacked.rglob("moon.mod")
        if 'name = "Ag108/MoonCDB"' in path.read_text(encoding="utf-8")
    ]
    assert len(candidates) == 1, candidates
    module = candidates[0]
    manifest = (module / "moon.mod").read_text(encoding="utf-8")
    assert 'version = "0.2.0"' in manifest
    assert 'repository = "https://github.com/yzy726/MoonCDB"' in manifest
    assert 'readme = "README.mbt.md"' in manifest
    assert (module / "README.mbt.md").is_file()
    assert not (module / "README.md").exists()

    bin_dir = work / "bin"
    moon("install", "./cmd/mooncdb", "--bin", str(bin_dir), cwd=module)
    executable = bin_dir / ("mooncdb.exe" if os.name == "nt" else "mooncdb")
    database = str(work / "consumer.cdb")
    frame = b"+10,2:domain/tcp->53\n\n"
    subprocess.run(
        [executable, "build", "--output", database], input=frame, check=True, timeout=30
    )
    output = subprocess.check_output(
        [executable, "get", database, "--key-hex", b"domain/tcp".hex()], timeout=30
    )
    assert output == b"53"
    assert subprocess.check_output([executable, "dump", database], timeout=30) == frame

    # Verify 0.2.0 CLI commands: verify, stats, batch, publish.
    vdata = json.loads(
        subprocess.check_output([executable, "verify", database, "--json"], timeout=30).decode("utf-8")
    )
    assert vdata["status"] == "ok" and vdata["records"] == 1
    sdata = json.loads(
        subprocess.check_output([executable, "stats", database, "--json"], timeout=30).decode("utf-8")
    )
    assert sdata["occupied_slots"] == 1
    b_out = subprocess.check_output(
        [executable, "batch", database, "--format", "jsonl"],
        input=b'{"key":"domain/tcp"}\n{"key":"missing"}\n',
        timeout=30,
    )
    rows = [json.loads(line) for line in b_out.decode("utf-8").splitlines()]
    assert rows[0]["status"] == "hit" and rows[1]["status"] == "miss"
    pdata = json.loads(
        subprocess.check_output(
            [executable, "publish", "--output", database, "--json"],
            input=b"+10,3:domain/tcp->530\n\n",
            timeout=30,
        ).decode("utf-8")
    )
    assert pdata["status"] == "committed"
    assert (
        subprocess.check_output(
            [executable, "get", database, "--key-hex", b"domain/tcp".hex()], timeout=30
        )
        == b"530"
    )

    example = module / "examples" / "memory_lookup"
    assert '"Ag108/MoonCDB@0.2.0"' in (example / "moon.mod").read_text(encoding="utf-8")
    assert (module / "docs" / "PUBLISH.md").is_file()
    assert (module / "tests" / "tinycdb_probe.c").is_file()
    consumer = work / "consumer"
    consumer.mkdir()
    for name in ("main.mbt", "moon.mod", "moon.pkg"):
        shutil.copyfile(example / name, consumer / name)
    dependency = Path(os.path.relpath(module, consumer)).as_posix()
    (consumer / "moon.work").write_text(
        f'members = [".", {json.dumps(dependency)}]\n', encoding="utf-8"
    )
    for target in ("js", "wasm-gc", "native"):
        result = subprocess.check_output(
            ["moon", "run", "--target", target, "."], cwd=consumer, timeout=120
        )
        assert result.strip() == b"memory_lookup: domain/tcp -> 53"
    print("Ag108/MoonCDB 0.2.0: installed CLI and independent native/JS/wasm-gc consumer passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="verify an existing moon package archive")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mooncdb-package-") as directory:
        work = Path(directory)
        archive = args.archive.resolve() if args.archive else package(work / "package")
        verify(archive, work)


if __name__ == "__main__":
    main()
