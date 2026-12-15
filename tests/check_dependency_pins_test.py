from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CHECKER = Path(__file__).resolve().parents[1] / "tools/check_dependency_pins.py"


class DependencyPinsTest(unittest.TestCase):
    def check(self, text):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "build.zig.zon").write_text(".{" + text + "}", encoding="utf-8")
            return subprocess.run([sys.executable, str(CHECKER), str(root)], capture_output=True, text=True, timeout=5)

    def test_floating_short_and_malformed_refs_fail(self):
        for ref in ("main", "abc123", "a" * 39, "a" * 41, "g" * 40, "a" * 40 + "/"):
            result = self.check(f'.url =\n"git+https://example.test/repo#{ref}",')
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("build.zig.zon:1:", result.stderr)
            self.assertIn("Pin .url to a commit with # followed by 40 hexadecimal digits", result.stderr)

    def test_full_hash_and_commented_url_pass(self):
        result = self.check(f'// .url = "bad"\n.url = "git+https://example.test/repo#{"a1" * 20}",')
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
