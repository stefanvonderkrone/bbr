"""CodeRabbit regressions for AST facts and their source views."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import check_action_errors as actions
import check_box_glyphs as glyphs
import check_diagnostics as diagnostics
import check_navigation_fields as navigation
import check_read_limits as limits
import check_tui_boundaries as tui
import check_xdg_reads as xdg
import source_lines
import zig_facts


class AstViewsReviewTest(unittest.TestCase):
    def rule(self, checker, source, path="src/tui/presentation.zig"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/tui").mkdir(parents=True)
            for name in ("presentation", "frame", "app"):
                (root / f"src/tui/{name}.zig").write_text("pub const Presentation = struct {};" if name == "presentation" else "")
            (root / path).write_text(source)
            with patch.dict(tui.PROJECTIONS, {}, clear=True), patch.dict(tui.HOLDS, {}, clear=True):
                return list(checker.violations(root))

    def test_4825056172_aligned_callbacks_are_already_exempt(self):
        source = "const S = struct { callback: *align(4) const fn (Nav) void, };"
        self.assertEqual(self.rule(navigation, source), [])

    def test_4825056186_nested_callback_types_are_not_stored_nav(self):
        source = "const S = struct { saved: struct { callback: *const fn (Nav) void, }, };"
        self.assertEqual(self.rule(navigation, source), [])
        stored = source.replace("callback:", "nav: Nav, callback:")
        self.assertEqual(len(self.rule(navigation, stored)), 1)

    def test_4827551483_test_calls_need_no_reason_comment(self):
        source = 'test "fixture" { p.withErrorOrigin(.user, work, .{}); }\n'
        self.assertEqual(self.rule(actions, source, "src/tui/example.zig"), [])
        self.assertEqual(len(self.rule(actions, source + "fn f() void { p.withErrorOrigin(.user, work, .{}); }",
                                       "src/tui/example.zig")), 1)

    def test_4827551506_conditional_oom_record_does_not_cover_switch_exit(self):
        template = """fn f() void {
    work() catch |err| {
        switch (err) {
            error.OutOfMemory => { RECORD },
            else => {},
        }
        self.showError(.out_of_memory);
    };
}
"""
        direct = template.replace("RECORD", "self.reportFailure(.x, .y, err, @src());")
        conditional = template.replace("RECORD", "if (on) { self.reportFailure(.x, .y, err, @src()); }")
        self.assertEqual(diagnostics.bare_out_of_memory(direct), [])
        self.assertEqual(len(diagnostics.bare_out_of_memory(conditional)), 1)
        inline = template.replace("{ RECORD }", "if (on) self.reportFailure(.x, .y, err, @src())")
        self.assertEqual(len(diagnostics.bare_out_of_memory(inline)), 1)

    def test_4827551526_grouped_cancellation_switch(self):
        source = ("fn f() void { io.sleep(x) catch |err| ((switch (err) { "
                  "error.Canceled => return error.Canceled, else => return err, })); }")
        self.assertEqual(list(diagnostics.unnamed_cancellation_catches(enumerate(source.split("\n"), 1))), [])

    def test_4827551561_grouped_inclusive_expressions(self):
        for expression in ("((n + 1))", "((1)) + (n)", "(if ((n == std.math.maxInt(usize))) (n) else ((n + 1)))"):
            facts = zig_facts.for_source(f"const value = {expression};")
            value = facts.ref(facts.select("variable")[0]["variable"]["init"])
            self.assertTrue(limits.inclusive(facts, value), expression)

    def test_4827551598_hold_position_uses_source_coordinates(self):
        source = ("fn f() void {\n self // " + "long comment " * 80 + "\n"
                  " .enrichment\n .hold(x);\n}\nconst after = 1;\n")
        found = self.rule(tui, source)
        self.assertEqual(len(found), 1)
        self.assertIn("presentation.zig:3:", found[0])

    def test_4827551628_mixed_test_and_production_lines(self):
        for source in (
            'fn f(env: anytype) void { _ = env.get("XDG_CONFIG_HOME"); } test "t" {}',
            'test "t" {} fn f(env: anytype) void { _ = env.get("XDG_CONFIG_HOME"); }',
        ):
            self.assertEqual(len(self.rule(xdg, source)), 1)
        self.assertEqual(self.rule(xdg, 'test { _ = env.get("XDG_CONFIG_HOME"); }'), [])

    def test_4827551655_unicode_separator_is_not_a_source_line(self):
        source = 'const first = "\u2028";\nconst border = "┌";\ntest {}\n'
        found = self.rule(glyphs, source, "src/tui/render.zig")
        self.assertEqual(len(found), 1)
        self.assertIn("render.zig:2:", found[0])
        self.assertEqual(len(source_lines.zig_code(source)), 3)

    def test_4827551681_joined_views_exclude_test_nodes(self):
        source = """const Outer = struct {
 test "fixture" { const ScanReviewSource = struct { fn create() void {} }; }
 const ScanReviewSource = struct { fn create() void { list.alloc(u8, 1); } };
};
"""
        lines = source_lines.zig_code_without_literals(source)
        text, _ = diagnostics.joined(source_lines.production(lines))
        facts = zig_facts.for_source(text)
        containers = facts.select("container")
        self.assertEqual([n["container"] for n in containers].count("ScanReviewSource"), 1)
        self.assertTrue(any(n["container"] == "Outer" for n in containers))
        self.assertEqual(len(self.rule(tui, source)), 1)

    def test_4827551716_cache_stamp_precedes_parse(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "race.zig"
            path.write_text("const before = 1;")
            run = zig_facts.run
            calls = []

            def save_during_parse(paths, source=None):
                facts = run(paths, source)
                calls.append(paths)
                if len(calls) == 1:
                    path.write_text("const saved_after_parse = 2;")
                return facts

            with patch.object(zig_facts, "run", side_effect=save_during_parse):
                first = next(zig_facts.files(root, ("race.zig",)))[1]
                second = next(zig_facts.files(root, ("race.zig",)))[1]
            self.assertEqual(first.select("variable")[0]["variable"]["name"], "before")
            self.assertEqual(second.select("variable")[0]["variable"]["name"], "saved_after_parse")
            self.assertEqual(len(calls), 2)

    def test_4827551765_slice_does_not_replace_standalone_facts(self):
        declaration = "const slice_cache_fixture = 1;"
        source = "// lead\n" + declaration + "\n"
        zig_facts.for_source(source)
        view = zig_facts.slice_source(source, len("// lead\n"), len(source) - 1)
        self.assertEqual(source_lines.zig_code(declaration), [declaration])
        self.assertTrue(all(token["span"]["start"] >= 0 for token in zig_facts.for_source(view).tokens))
        self.assertEqual(zig_facts.for_source(declaration).select("variable")[0]["span"]["line"], 1)

    def test_4827551788_grouped_callback_types(self):
        for ty in ("*const (fn (nav: Nav) void)", "?(*align(4) const (fn (Nav) Nav))"):
            source = f"const S = struct {{ callback: {ty}, }};"
            self.assertTrue(zig_facts.for_source(source).select("field")[0]["field"]["callback"])
            self.assertEqual(self.rule(navigation, source), [])
        self.assertEqual(len(self.rule(navigation, "const S = struct { value: Pair(Nav, *const (fn () void)), };")), 1)

    def test_4827551828_4827551850_long_expression_is_bounded(self):
        source = "const value = " + " + ".join(["term"] * 10000) + ";\n"
        with tempfile.TemporaryFile() as output:
            started = time.monotonic()
            subprocess.run([zig_facts.executable(), "-"], input=source.encode(), stdout=output,
                           stderr=subprocess.PIPE, check=True, timeout=10)
            elapsed = time.monotonic() - started
            self.assertLess(output.seek(0, os.SEEK_END), 8 * 1024 * 1024)
            self.assertLess(elapsed, 10)

    def test_indirect_bounded_limits(self):
        for value, count in (("n", 1), ("n + 1", 0), ("((n + 1))", 0)):
            source = f"fn f() void {{ const bound = std.Io.Limit.limited({value}); r.allocRemaining(a, bound); }}"
            found = self.rule(limits, source)
            self.assertEqual(len(found), count, found)
            if count:
                self.assertIn("inclusive byte limit", found[0])
        found = self.rule(limits, "fn f(bound: Limit) void { r.allocRemaining(a, bound); }")
        self.assertEqual(len(found), 1)
        self.assertIn("unresolved limit indirection", found[0])
        source = ("const bytes = n; const bound = Limit.limited(bytes); "
                  "fn f() void { const bytes = n + 1; r.allocRemaining(a, bound); }")
        self.assertEqual(len(self.rule(limits, source)), 1)


if __name__ == "__main__":
    unittest.main()
