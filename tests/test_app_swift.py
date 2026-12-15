"""Builds the app's sources with the Swift tests in place of the entry point and
runs them. No live usage, no notifications, no credentials."""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARY = "claudius-swift-tests"


@unittest.skipUnless(shutil.which("swiftc"), "swiftc not installed")
class AppSwiftTests(unittest.TestCase):
    def test_swift_suite(self):
        with tempfile.TemporaryDirectory() as work:
            work = Path(work)
            for f in (ROOT / "Sources").glob("*.swift"):
                text = "\n".join(l for l in f.read_text().splitlines() if l != "@main")
                (work / f.name).write_text(text + "\n")
            for f in (ROOT / "tests").glob("*.swift"):
                shutil.copy(f, work / f.name)
            exe = work / BINARY
            subprocess.run(["swiftc", "-parse-as-library", "-o", str(exe),
                            *map(str, sorted(work.glob("*.swift")))],
                           check=True, capture_output=True, text=True)
            try:
                run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            finally:
                # Settings the tests flip land in the binary's own defaults.
                subprocess.run(["defaults", "delete", BINARY], capture_output=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
