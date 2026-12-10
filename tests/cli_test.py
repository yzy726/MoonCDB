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
        self.assertIn(b"mooncdb verify", self.cli("--help").stdout)
        self.assertIn(b"mooncdb stats", self.cli("--help").stdout)
        self.assertIn(b"mooncdb batch", self.cli("--help").stdout)
        self.assertIn(b"mooncdb publish", self.cli("--help").stdout)
        for args in (
            ("unknown",),
            ("build", "--output", "-"),
            ("dump", self.db, "--foo", "x"),
            ("get", self.db, "--all", "--all"),
            ("verify", self.db, "--unknown"),
            ("stats", self.db, "--unknown"),
            ("batch", self.db, "--format", "xml"),
            ("publish", "--output", "-"),
        ):
            with self.subTest(args=args):
                self.assertTrue(self.cli(*args, status=2).stderr)

    def test_verify_and_stats_json_and_corruption(self):
        import json
        self.build()
        vres = self.cli("verify", self.db, "--json")
        vdata = json.loads(vres.stdout.decode("utf-8"))
        self.assertEqual(vdata["status"], "ok")
        self.assertEqual(vdata["records"], 3)
        self.assertEqual(vdata["occupied_slots"], 3)

        sres = self.cli("stats", self.db, "--json")
        sdata = json.loads(sres.stdout.decode("utf-8"))
        self.assertEqual(sdata["occupied_slots"], 3)
        self.assertEqual(sdata["total_slots"], 6)

        # Corrupt a byte in the hash table and ensure verify catches it.
        raw = bytearray(self.db.read_bytes())
        raw[-1] ^= 0xFF
        corrupt = self.work / "corrupt.cdb"
        corrupt.write_bytes(bytes(raw))
        self.cli("verify", corrupt, status=2)

    def test_jsonl_build_dump_and_batch_queries(self):
        import json
        self.build()
        jsonl_out = self.work / "dump.jsonl"
        self.cli("dump", self.db, "--format", "jsonl", "--output", jsonl_out)
        rebuilt = self.work / "rebuilt.cdb"
        self.cli("build", "--input", jsonl_out, "--format", "jsonl", "--output", rebuilt)
        self.assertEqual(rebuilt.read_bytes(), self.db.read_bytes())

        # Batch query in hex format with --all
        queries = b"00ff\naabb\n\n"
        bres = self.cli("batch", rebuilt, "--format", "hex", "--all", stdin=queries)
        lines = [json.loads(line) for line in bres.stdout.decode("utf-8").splitlines()]
        self.assertEqual(len(lines), 2)
        self.assertEqual(lines[0]["status"], "hit")
        self.assertEqual(lines[0]["values_hex"], [b"x\n\x00y".hex(), ""])
        self.assertEqual(lines[1]["status"], "miss")
        self.assertEqual(lines[1]["values_hex"], [])

        # Batch query in jsonl format (single value mode)
        jqueries = b'{"key_hex":"00ff"}\n{"key":""}\n{"key":"nope"}\n'
        bres2 = self.cli("batch", rebuilt, "--format", "jsonl", stdin=jqueries)
        lines2 = [json.loads(line) for line in bres2.stdout.decode("utf-8").splitlines()]
        self.assertEqual(len(lines2), 3)
        self.assertEqual(lines2[0]["value_hex"], b"x\n\x00y".hex())
        self.assertEqual(lines2[1]["value_hex"], b"v".hex())
        self.assertEqual(lines2[2]["status"], "miss")

    def test_spooled_build_matches_regular_build(self):
        self.build()
        spooled = self.work / "spooled.cdb"
        self.cli(
            "build",
            "--input",
            self.frames,
            "--output",
            spooled,
            "--spool-dir",
            self.work,
            "--max-index-bytes",
            "64",
            "--max-open-files",
            "2",
        )
        self.assertEqual(spooled.read_bytes(), self.db.read_bytes())
        self.cli("verify", spooled)

    def test_publish_replaces_existing_and_protects_on_failure(self):
        import json
        self.build()
        v1 = self.db.read_bytes()

        # Malformed publish input must leave existing DB untouched.
        self.cli("publish", "--output", self.db, stdin=FRAME[:-1], status=2)
        self.assertEqual(self.db.read_bytes(), v1)

        # Path conflict (input == output) must fail without touching DB.
        self.cli("publish", "--input", self.db, "--output", self.db, status=2)
        self.assertEqual(self.db.read_bytes(), v1)

        # Valid publish replaces existing DB cleanly.
        v2_frame = b"+2,3:k2->new\n\n"
        pres = self.cli("publish", "--output", self.db, "--json", stdin=v2_frame)
        pdata = json.loads(pres.stdout.decode("utf-8"))
        self.assertEqual(pdata["status"], "committed")
        self.assertEqual(pdata["records"], 1)
        self.assertEqual(self.cli("get", self.db, "--key-hex", b"k2".hex()).stdout, b"new")
        self.cli("get", self.db, "--key-hex", "00ff", status=1)


if __name__ == "__main__":
    CLI = Path(sys.argv.pop(1)).resolve()
    unittest.main()
