from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CHECKER = Path(__file__).resolve().parents[1] / "tools/check_read_limits.py"
sys.path.insert(0, str(CHECKER.parent))
from zig_facts import run


class ReadLimitsTest(unittest.TestCase):
    def check(self, source):
        if run(["-"], source)[0]["parse_errors"]:
            source = "fn fixture() void {" + source + "\n}"
            self.assertEqual(run(["-"], source)[0]["parse_errors"], 0, source)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            (root / "src/fixture.zig").write_text(source, encoding="utf-8")
            return subprocess.run([sys.executable, str(CHECKER), str(root)], capture_output=True, text=True, timeout=5)

    def test_missing_extra_byte_fails_across_lines(self):
        for method in ("readFileAlloc", "allocRemaining"):
            result = self.check(f"fn read() void {{\nr.{method}(\na, .limited(\nmax_bytes\n));\n}}")
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("src/fixture.zig:2:", result.stderr)
            self.assertIn("Pass .limited(max_bytes + 1)", result.stderr)

    def test_inclusive_and_precomputed_limits_pass(self):
        for value in ("max_bytes + 1", "read_limit"):
            result = self.check(
                "fn read() void {\nconst read_limit = if (n == std.math.maxInt(usize)) n else n + 1;\n"
                f"r.readFileAlloc(io, p, a, .limited({value}));\n}}"
            )
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_comments_literals_and_tests_do_not_fail(self):
        result = self.check(
            '// r.allocRemaining(a, .limited(n));\n'
            'const s = "r.allocRemaining(a, .limited(n))";\n'
            'const S = struct { test\n"name"\n{ r.allocRemaining(a, .limited(n)); } };\n'
            'fn helper() void { r.readFileAlloc(std.testing.io, p, a, .limited(n)); }\n'
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_the_nearest_named_limit_counts(self):
        result = self.check(
            "fn a() void {\nconst limit = n + 1;\nr.allocRemaining(x, .limited(limit));\n}\n"
            "fn b() void {\nconst limit = n;\nr.allocRemaining(x, .limited(limit));\n}"
        )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("src/fixture.zig:7:", result.stderr)

    def test_other_functions_cannot_supply_a_named_limit(self):
        for binding in ("limit: usize", ""):
            with self.subTest(binding=binding):
                result = self.check(
                    "fn a() void { const limit = n + 1; }\n"
                    f"fn b({binding}) void {{ r.allocRemaining(a, .limited(limit)); }}"
                )
                self.assertEqual(result.returncode, 1, result.stderr)
        result = self.check(
            "fn b() void { { const limit = n + 1; } r.allocRemaining(a, .limited(limit)); }"
        )
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_plus_one_must_apply_to_the_whole_expression(self):
        for operator in ("orelse", "catch", "|", "<<", "and", "=="):
            for value, code in ((f"a {operator} b + 1", 1), (f"(a {operator} b) + 1", 0)):
                with self.subTest(value=value):
                    result = self.check(f"r.allocRemaining(a, .limited({value}));")
                    self.assertEqual(result.returncode, code, result.stderr)
        for value in ("a * b + 1", "a + b + 1"):
            self.assertEqual(self.check(f"r.allocRemaining(a, .limited({value}));").returncode, 0)

    def test_a_plus_one_in_one_branch_is_not_inclusive(self):
        for value in ("if (c) n else m + 1", "if (n == max) n else n + 1"):
            with self.subTest(value=value):
                result = self.check(f"r.allocRemaining(a, .limited({value}));")
                self.assertEqual(result.returncode, 1, result.stderr)

    def test_a_block_initializer_must_include_every_branch(self):
        initializer = (
            "const limit = blk: {\n"
            " if (flag) break :blk max_bytes + 1;\n"
            " break :blk max_bytes;\n};\n"
        )
        for source in (
            "fn read() void {\n" + initializer + "r.allocRemaining(a, .limited(limit));\n}",
            initializer + "fn read() void { r.allocRemaining(a, .limited(limit)); }",
        ):
            with self.subTest(source=source):
                result = self.check(source)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("Pass .limited(max_bytes + 1)", result.stderr)

    def test_a_container_limit_resolves_unless_a_parameter_shadows_it(self):
        container = "const read_limit = max_bytes + 1;\n"
        for body, code in (
            ("fn read() void { r.allocRemaining(a, .limited(read_limit)); }", 0),
            ("fn read(read_limit: usize) void { r.allocRemaining(a, .limited(read_limit)); }", 1),
        ):
            with self.subTest(body=body):
                result = self.check(container + body)
                self.assertEqual(result.returncode, code, result.stderr)
        result = self.check("const read_limit = max_bytes;\nfn read() void { r.allocRemaining(a, .limited(read_limit)); }")
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_comment_does_not_supply_the_extra_byte(self):
        result = self.check("r.allocRemaining(a, .limited(n)); // + 1")
        self.assertEqual(result.returncode, 1)

    def test_identifier_named_test_is_not_production(self):
        self.assertEqual(self.check("test smoke { r.allocRemaining(a, .limited(n)); }").returncode, 0)

    def test_multiline_const_initializer_keeps_its_root_operator(self):
        for expression, code in (("n\n + 1", 0), ("n\n orelse m + 1", 1)):
            result = self.check("fn read() void {\nconst limit =\n" + expression +
                                ";\nr.allocRemaining(a, .limited(limit));\n}")
            self.assertEqual(result.returncode, code, result.stderr)

    def test_container_limits_do_not_leak_between_sibling_containers(self):
        result = self.check(
            "const A = struct { const limit = n + 1; };\n"
            "const B = struct { const limit = n; fn read() void { r.allocRemaining(a, .limited(limit)); } };"
        )
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_nested_function_parameter_shadows_an_outer_local(self):
        result = self.check(
            "fn outer() void { const limit = n + 1;\n"
            "const Reader = struct { fn read(limit: usize) void { r.allocRemaining(a, .limited(limit)); } };\n}"
        )
        self.assertEqual(result.returncode, 1, result.stderr)


if __name__ == "__main__":
    unittest.main()
