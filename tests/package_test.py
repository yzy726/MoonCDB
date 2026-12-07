"""Package 0.1.0, install its CLI, and run an independent library consumer."""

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
        if 'name = "yzy726/mooncdb"' in path.read_text(encoding="utf-8")
    ]
    assert len(candidates) == 1, candidates
    module = candidates[0]
    manifest = (module / "moon.mod").read_text(encoding="utf-8")
    assert 'version = "0.1.0"' in manifest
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

    example = module / "examples" / "memory_lookup"
    consumer = work / "consumer"
    consumer.mkdir()
    for name in ("main.mbt", "moon.mod", "moon.pkg"):
        shutil.copyfile(example / name, consumer / name)
    dependency = Path(os.path.relpath(module, consumer)).as_posix()
    (consumer / "moon.work").write_text(
        f'members = [".", {json.dumps(dependency)}]\n', encoding="utf-8"
    )
    for target in ("js", "native"):
        result = subprocess.check_output(
            ["moon", "run", "--target", target, "."], cwd=consumer, timeout=120
        )
        assert result.strip() == b"memory_lookup: domain/tcp -> 53"
    print("yzy726/mooncdb 0.1.0: installed CLI and independent native/JS consumer passed")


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
