from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CHECKER = Path(__file__).resolve().parents[1] / "tools/check_test_reach.py"


class TestReachTest(unittest.TestCase):
    def check(self, files):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, text in files.items():
                target = root / "src" / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(text, encoding="utf-8")
            return subprocess.run([sys.executable, str(CHECKER), str(root)], capture_output=True, text=True, timeout=5)

    def test_normal_import_does_not_satisfy_the_explicit_chain(self):
        result = self.check({
            "root.zig": 'const child = @import("child.zig");',
            "child.zig": 'test "lost" {}',
        })
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("src/child.zig: tests have no explicit import chain", result.stderr)
        self.assertIn('Add test { _ = @import("relative/path.zig"); }', result.stderr)

    def test_identifier_named_test_requires_an_import_chain(self):
        result = self.check({"root.zig": "", "child.zig": "test smoke {}"})
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_transitive_nested_multiline_and_cyclic_imports_pass(self):
        result = self.check({
            "main.zig": 'test { _ = @import("tui/a.zig"); }',
            "tui/a.zig": 'const S = struct { test\n"nested"\n{\n_ = @import("b.zig");\n} };',
            "tui/b.zig": 'test { _ = @import("a.zig"); }',
        })
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_comment_and_literal_imports_do_not_reach_tests(self):
        result = self.check({
            "root.zig": 'test {\n// _ = @import("child.zig");\nconst s = "_ = @import(\\"child.zig\\")";\n'
                        'const multiline =\n\\\\_ = @import("child.zig");\n;\n}',
            "child.zig": 'test "lost" {}',
        })
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)

    def test_test_text_in_comments_and_literals_creates_no_requirement(self):
        result = self.check({"other.zig": '// test "gone" {}\nconst s = "test {}";'})
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
