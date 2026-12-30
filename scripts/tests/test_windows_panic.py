import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "locate-windows-panic.py"


class WindowsPanicTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        (self.root / "version.json").write_text('{"version":"0.9.1","build":6}')
        for folder in ("windows/app/src", "windows/core/src/demo"):
            directory = self.root / folder
            directory.mkdir(parents=True)
            (directory / "code.rs").write_bytes(b"// private_test_content\r\n" * 43 + b"line 44")
        self.incident = {"kind": "panic", "version": "0.9.1", "build": 6, "site": 0xaa2a1d59}

    def check(self, code, *args, matches=None):
        result = subprocess.run([sys.executable, str(SCRIPT), "--source", str(self.root), *args],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, code, result.stderr)
        self.assertNotIn("private_test_content", result.stdout + result.stderr)
        self.assertNotIn(str(self.root), result.stdout + result.stderr)
        if code == 0:
            self.assertEqual(result.stdout.splitlines(), matches or ["windows/app/src/code.rs:44", "windows/core/src/demo/code.rs:44"])
        else:
            self.assertEqual(result.stdout, "")

    def test_decimal_and_hex_show_all_matches_without_source_text(self):
        self.check(0, "--site", "0x59dd14a8", matches=["windows/app/src/code.rs:44"])
        self.check(0, "--site", "3557451466", matches=["windows/core/src/demo/code.rs:44"])
        self.check(0, "--site", "2854886745")
        self.check(0, "--site", "0xaa2a1d59")
        self.check(1, "--site", "1")
        for value in ("0", "-1", "4294967296"):
            self.check(2, "--site", value)

    def test_only_matching_panic_reports(self):
        path = self.root / "report.json"
        for change in ({}, {"version": "0.9.0"}, {"kind": "nativeCrash"}, {"build": 7}, {"site": True}, {"site": None}):
            path.write_text(json.dumps({"latestIncident": {**self.incident, **change}, "extra": "private_test_content"}))
            self.check(2 if change else 0, "--report", str(path))
        for data in (b"not json", b"{}", b"\xff", b"[" * 2000, b"a" * (1024 * 1024 + 1)):
            path.write_bytes(data)
            self.check(2, "--report", str(path))


if __name__ == "__main__":
    unittest.main()
