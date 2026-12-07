"""Exercise the built native CLI through its binary stdin and stdout."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


FRAME = b"+2,4:\x00\xff->x\n\x00y\n+2,0:\x00\xff->\n+0,1:->v\n\n"


class CliTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="mooncdb-cli-")
        self.addCleanup(work.cleanup)
        self.work = Path(work.name)
        self.db = self.work / "端口 table.cdb"
        self.frames = self.work / "records.cdbmake"

    def cli(self, *args, stdin=None, status=0):
        result = subprocess.run(
            [CLI, *map(str, args)], input=stdin, capture_output=True, timeout=30
        )
        self.assertEqual(result.returncode, status, result.stderr)
        return result

    def build(self):
        self.frames.write_bytes(FRAME)
        self.cli("build", "--input", self.frames, "--output", self.db)

    def test_get_and_dump_binary_records(self):
        self.build()
        result = self.cli("get", self.db, "--key-hex", "00FF")
        self.assertEqual(result.stdout, b"x\n\x00y")
        result = self.cli("get", self.db, "--all", "--key-hex", "00ff")
        self.assertEqual(result.stdout, b"+2,4:\x00\xff->x\n\x00y\n+2,0:\x00\xff->\n\n")
        output = self.work / "dump.cdbmake"
        self.cli("dump", self.db, "--output", output)
        self.assertEqual(output.read_bytes(), FRAME)

    def test_stdin_and_stdout_are_binary(self):
        self.cli("build", "--output", self.db, stdin=FRAME)
        self.assertEqual(self.cli("dump", self.db).stdout, FRAME)

    def test_empty_key(self):
        self.build()
        self.assertEqual(self.cli("get", self.db, "--key-hex", "").stdout, b"v")

    def test_miss_status_is_distinct(self):
        self.build()
        result = self.cli("get", self.db, "--key-hex", "aa", "--all", status=1)
        self.assertEqual((result.stdout, result.stderr), (b"", b""))

    def test_invalid_hex_never_becomes_a_miss(self):
        self.build()
        for key in ("f", "gg", "你", "0x00"):
            with self.subTest(key=key):
                result = self.cli("get", self.db, "--key-hex", key, status=2)
                self.assertEqual(result.stdout, b"")
                self.assertIn(b"hex", result.stderr)

    def test_malformed_build_input_removes_incomplete_new_file(self):
        self.cli("build", "--output", self.db, stdin=FRAME[:-1], status=2)
        self.assertFalse(self.db.exists())

    def test_build_and_dump_leave_existing_paths_intact(self):
        self.build()
        before = self.db.read_bytes()
        self.cli("build", "--output", self.db, stdin=FRAME, status=2)
        self.cli("dump", self.db, "--output", self.db, status=2)
        self.assertEqual(self.db.read_bytes(), before)

    def test_corrupt_database_is_an_error(self):
        self.db.write_bytes(b"broken")
        self.cli("get", self.db, "--key-hex", "aa", status=2)
        self.cli("dump", self.db, "--output", self.frames, status=2)
        self.assertFalse(self.frames.exists())

    def test_help_and_usage_errors(self):
        self.assertIn(b"mooncdb build", self.cli("--help").stdout)
        for args in (
            ("unknown",),
            ("build", "--output", "-"),
            ("dump", self.db, "--foo", "x"),
            ("get", self.db, "--all", "--all"),
        ):
            with self.subTest(args=args):
                self.assertTrue(self.cli(*args, status=2).stderr)


if __name__ == "__main__":
    CLI = Path(sys.argv.pop(1)).resolve()
    unittest.main()
