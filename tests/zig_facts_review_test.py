"""Regression fixtures for the AST migration review."""

import copy
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import check_action_errors as actions
import check_diagnostics as diagnostics
import check_navigation_fields as navigation
import check_read_limits as limits
import check_tui_boundaries as tui
import source_lines
import zig_facts


class FactsReviewTest(unittest.TestCase):
    def test_multiline_literal_preserves_following_lines_and_tests(self):
        source = 'const text =\n    \\\\ literal\n;\nfn f() void {}\ntest smoke {\n work();\n}\nfn g() void {}\n'
        lines = source_lines.zig_code_without_literals(source)
        self.assertEqual(lines[2], ";")
        self.assertEqual(lines[3], "fn f() void {}")
        self.assertEqual([n for n, line in source_lines.production(lines) if line.strip()], [1, 2, 3, 4, 8])
        token = next(t for t in zig_facts.for_source(source).tokens if t["tag"] == "multiline_string_literal_line")
        self.assertFalse(source[token["span"]["start"]:token["span"]["end"]].endswith("\n"))
        # Also support a tokenizer whose literal token includes the line ending.
        data = copy.deepcopy(zig_facts.for_source(source).data)
        next(t for t in data["tokens"] if t["tag"] == "multiline_string_literal_line")["span"]["end"] += 1
        with patch.object(source_lines, "for_source", return_value=zig_facts.Facts(data)):
            self.assertEqual(source_lines.zig_code_without_literals(source)[2], ";")

    def test_missing_presentation_span_fails_the_reason_check(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/tui").mkdir(parents=True)
            (root / "src/tui/presentation.zig").write_text("pub const Presentation = struct {};")
            with patch.object(actions, "presentation_span", return_value=None), patch.object(actions, "SOURCES", ()):
                self.assertTrue(any(actions.MISSING_MESSAGE in message for message in actions.violations(root)))

    def test_missing_source_path_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ("missing.zig", "missing-dir"):
                with self.subTest(name=name), self.assertRaisesRegex(SystemExit, name):
                    list(zig_facts.files(root, (name,)))

    def test_disk_parse_error_names_file_and_line(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "broken.zig").write_text("fn broken() void {\n const value = ;\n}\n")
            with self.assertRaisesRegex(SystemExit, r"broken\.zig:2:.*[Pp]arse"):
                list(zig_facts.files(root, ("broken.zig",)))
        facts = zig_facts.for_source("first(); second();")
        self.assertEqual(len(facts.select("call")), 2)

    def test_nested_switch_prongs_do_not_combine_record_and_return(self):
        source = """fn f() void {
    work() catch |err| switch (err) {
        error.A => {
            diagnostic.record(err);
            switch (err) { error.B => {}, else => {} }
        },
        else => return err,
    };
}
"""
        self.assertEqual(list(diagnostics.recorded_returns(enumerate(source.splitlines(), 1))), [])

    def test_explicit_inputs_release_each_file_arena(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "large.zig"
            path.write_text("".join(f"const value{i} = {i};\n" for i in range(6000)))
            driver = """
import resource, subprocess, sys
subprocess.run([sys.argv[1], *([sys.argv[2]] * 32)], stdout=subprocess.DEVNULL, check=True, timeout=60)
rss = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
print(rss if sys.platform == 'darwin' else rss * 1024)
"""
            result = subprocess.run([sys.executable, "-c", driver, zig_facts.executable(), str(path)],
                                    capture_output=True, text=True, timeout=90, check=True)
            self.assertLess(int(result.stdout), 128 * 1024 * 1024)

    def test_parser_process_has_a_timeout_and_a_fix_message(self):
        with patch.object(zig_facts, "run_process", side_effect=subprocess.TimeoutExpired("zig_facts", 120)) as run:
            with self.assertRaisesRegex(SystemExit, r"zig build zig-facts"):
                zig_facts.run(["-"], "fn f() void {}")
            self.assertGreater(run.call_args.kwargs["timeout"], 0)
        with patch.object(zig_facts, "run_process", return_value=subprocess.CompletedProcess([], 1, "", "broken")):
            with self.assertRaisesRegex(SystemExit, r"zig build zig-facts"):
                zig_facts.run(["-"], "")

    def test_inline_fields_of_an_allowed_navigation_owner_are_allowed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/tui").mkdir(parents=True)
            path = root / "src/tui/presentation.zig"
            path.write_text("pub const Published = struct { x: struct { nav: Nav }, };")
            self.assertEqual(list(navigation.violations(root)), [])

    def test_helper_exemption_uses_direct_container_methods(self):
        lines = source_lines.zig_code_without_literals("""const Other = struct {
 fn clearError() void {
  self.action_error = null;
 }
 const Nested = struct {
  fn clearError() void { self.action_error = null; }
 };
};
""")
        # The old scanner exempts depth-1 methods, not a nested method.
        args = (lines, actions.helper_start(("clearError",)))
        if actions.outside_helpers.__code__.co_argcount == 3:
            args += ((0, len(lines) - 1),)
        self.assertEqual(list(actions.outside_helpers(*args)), [1, 5, 6, 7, 8])
        lines = source_lines.zig_code_without_literals(
            "comptime {\n const Other = struct {\n fn clearError() void {}\n };\n}\n")
        self.assertEqual(list(actions.outside_helpers(lines, actions.helper_start(("clearError",)))), [1, 2, 3, 4, 5])

    def test_grouped_sleep_and_await_catches_are_checked(self):
        for method in ("sleep", "await"):
            source = f"fn f() void {{\n ((io.{method}(x))) catch {{}};\n}}"
            self.assertEqual(list(diagnostics.unnamed_cancellation_catches(enumerate(source.splitlines(), 1))), [2])

    def test_inclusive_limit_accepts_both_operand_orders(self):
        for value in ("1 + n", "if (std.math.maxInt(usize) == n) n else n + 1",
                      "if (n == std.math.maxInt(usize)) n else 1 + n"):
            source = f"const limit = {value};"
            facts = zig_facts.for_source(source)
            variable = facts.select("variable")[0]["variable"]
            self.assertTrue(limits.inclusive(facts, facts.ref(variable["init"])), value)

    def test_container_lookup_rejects_enums_and_uses_source_order(self):
        source = ("const LineOwner = enum { value };\n"
                  "const Outer = struct { const LineOwner = struct {}; };\n"
                  "const LineOwner = union(enum) { value: void };")
        start, _ = tui.container_body(source, "LineOwner")
        self.assertEqual(start, source.index("struct {}"))
        start, _ = tui.container_body("const LineOwner = enum { value };", "LineOwner")
        self.assertEqual(start, -1)
        source = "const LineOwner = struct { const LineOwner = struct {}; };"
        self.assertEqual(tui.container_body(source, "LineOwner")[0], source.index("struct {"))

    def test_bare_enrichment_hold_is_not_a_receiver_chain(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/tui").mkdir(parents=True)
            (root / "src/tui/presentation.zig").write_text("fn f() void {\n enrichment.hold(x);\n}")
            with patch.dict(tui.PROJECTIONS, {}, clear=True), patch.dict(tui.HOLDS, {}, clear=True):
                self.assertEqual(list(tui.violations(root)), [])

    def test_host_tool_build_is_safe_and_not_a_benchmark(self):
        source = (ROOT / "build.zig").read_text()
        self.assertNotIn('addBenchmark(b, test_step, "zig_facts"', source)
        self.assertIn(".optimize = .ReleaseSafe", source)
        self.assertIn("test_step.dependOn(&facts.step)", source)

    def test_script_discovery_comment_stays_on_its_function(self):
        source = (ROOT / "build.zig").read_text()
        comment = source.index("/// Runs each tests/ script")
        self.assertTrue(source[comment:].split("fn ", 1)[1].startswith("addTestScripts("))

    def test_zig_skill_builds_the_facts_tool_before_standalone_checks(self):
        source = (ROOT / ".agents/skills/zig/SKILL.md").read_text()
        self.assertIn("zig build zig-facts", source[:source.index("python3 tools/check_test_reach.py")])


if __name__ == "__main__":
    unittest.main()
