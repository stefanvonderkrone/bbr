"""Failing fixtures for direct sleep and await cancellation catches."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import check_diagnostics as checker
from source_lines import zig_code_without_literals


class CancellationTest(unittest.TestCase):
    def scan(self, text):
        return list(checker.unnamed_cancellation_catches(checker.production(zig_code_without_literals(text))))

    def test_missing_canceled_prong_and_plain_catches_fail(self):
        for handler in ("{}", "unreachable", "|_| {}", "|err| return err",
                        "|err| switch (err) { else => return err }",
                        "|err| switch (err) { error.Other => return error.Canceled }"):
            for name in ("sleep", "await"):
                self.assertEqual(self.scan(f"io.{name}(duration(.ms(1)), .awake) catch {handler};"), [1])

    def test_split_catch_and_named_prongs_pass(self):
        self.assertEqual(self.scan(
            "io.sleep(\n duration(.ms(1)), .awake,\n) catch |err|\n"
            "switch (err) {\n error.Canceled => io.recancel(),\n};\n"
            "group.await(io) catch |err| switch (err) { error.Canceled, error.Other => return err };"
        ), [])

    def test_try_calls_comments_strings_and_tests_do_not_match(self):
        self.assertEqual(self.scan(
            "try io.sleep(d, .awake);\n"
            '// io.sleep(d, .awake) catch {};\n'
            'const s = "group.await(io) catch {}";\n'
            'test "fixture" { group.await(io) catch {}; }\n'
        ), [])

    def test_check_reports_how_to_fix_the_catch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            (root / "src/fixture.zig").write_text("fn wait() void { io.sleep(d, .awake) catch {}; }", encoding="utf-8")
            found = list(checker.violations(root))
            self.assertTrue(any("Use catch |err| switch (err)" in message and "io.recancel()" in message for message in found), found)


if __name__ == "__main__":
    unittest.main()
