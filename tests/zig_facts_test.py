"""Contract tests for the host Zig parser and its Python source views."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from zig_facts import executable, files, for_source
from source_lines import function_bodies, production, zig_code_without_literals
from source_lines import zig_files
import check_diagnostics
import check_tui_boundaries
import zig_facts


class ZigFactsTest(unittest.TestCase):
    def test_error_set_return_and_test_result_are_functions(self):
        source = "fn f() error{OutOfMemory}!void { g(); }\nfn h() testResult { g(); }"
        facts = for_source(source)
        self.assertEqual(len(facts.tests), 0)
        functions = list(function_bodies(source))
        self.assertEqual([fn[0] for fn in functions], ["f", "h"])
        self.assertEqual(functions[0][3], "error{OutOfMemory}!void")
        self.assertEqual([source[start:end] for _, start, end, *_ in functions], ["{ g(); }"] * 2)

    def test_production_uses_test_declarations_not_return_type_names(self):
        source = 'fn f() testResult { work(); }\ntest smoke { ignored(); }\nfn g() void {}'
        self.assertEqual([n for n, line in production(zig_code_without_literals(source)) if line.strip()], [1, 3])

    def test_spans_are_bytes_and_lines_in_json(self):
        source = '// é\nfn f() void { use("é"); }'
        data = json.loads(subprocess.run([executable(), "-"], input=source, text=True, capture_output=True, check=True).stdout)[0]
        fn = next(node for node in data["nodes"] if node.get("function", {}).get("body"))
        self.assertEqual(fn["span"]["start"], len("// é\n".encode()))
        self.assertEqual(fn["span"]["line"], 2)
        facts = for_source(source)
        self.assertEqual(facts.text(facts.functions[0]), "fn f() void { use(\"é\"); }")

    def test_file_cache_refreshes_changed_fixture(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "f.zig"
            for name in ("first", "second"):
                path.write_text(f"fn {name}() void {{}}")
                facts = next(files(root, ("f.zig",)))[1]
                self.assertEqual(facts.functions[0]["function"]["name"], name)

    def test_missing_tool_has_no_regex_fallback(self):
        env = dict(os.environ, BBR_ZIG_FACTS="/no/such/zig_facts")
        result = subprocess.run([sys.executable, "-c", "from zig_facts import for_source; for_source('fn f() void {}')"],
                                env=dict(env, PYTHONPATH=str(Path(__file__).resolve().parents[1] / "tools")),
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("zig build zig-facts", result.stderr)

    def test_function_types_and_attributes_keep_their_parameter_spans(self):
        source = "extern fn f(a: usize) callconv(.c) void;\nconst C = *const fn (nav: Nav) void;"
        facts = for_source(source)
        functions = facts.select("function")
        self.assertEqual(len(functions), 2)
        self.assertEqual(facts.text(functions[0]["function"]["params"][0]["type"]), "usize")
        params = functions[0]["function"]["parameters"]
        self.assertEqual(source[params["start"]:params["end"]], "a: usize")
        self.assertIsNone(functions[1]["function"]["name"])
        self.assertIsNone(functions[1]["function"]["body"])

    def test_shared_diagnostic_views_use_one_parser_process(self):
        source = (
            "fn f() void {\n"
            "work() catch |err| switch (err) { error.Bad => {}, else => {} };\n"
            "work() catch |err| { diagnostic.record(err); return err; };\n"
            "io.sleep(x) catch |err| switch (err) { error.Bad => {}, error.Canceled => {} };\n"
            "}\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "f.zig").write_text(source)
            with patch.object(zig_facts, "run", wraps=zig_facts.run) as run:
                _, lines = next(zig_files(root, ("f.zig",), literals=False))
                self.assertEqual(len(list(check_diagnostics.cause_drops(production(lines)))), 1)
                self.assertEqual(len(list(check_diagnostics.recorded_returns(production(lines)))), 1)
                self.assertEqual(list(check_diagnostics.unnamed_cancellation_catches(production(lines))), [])
                self.assertEqual(run.call_count, 1)

    def test_tui_import_and_call_views_share_one_tree_process(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/tui").mkdir(parents=True)
            (root / "src/tui/presentation.zig").write_text('const keys = @import("keys.zig");')
            (root / "src/tui/frame.zig").write_text("fn f() void {}")
            with patch.object(zig_facts, "run", wraps=zig_facts.run) as run, \
                    patch.dict(check_tui_boundaries.PROJECTIONS, {}, clear=True), \
                    patch.dict(check_tui_boundaries.HOLDS, {}, clear=True):
                self.assertEqual(list(check_tui_boundaries.violations(root)), [])
                self.assertEqual(run.call_count, 1)

    def test_crlf_views_keep_ast_offsets_and_original_line_numbers(self):
        source = "// é\r\nfn f() void {\r\n task.await(io) catch {};\r\n}\r\n"
        lines = zig_code_without_literals(source)
        text, _ = check_diagnostics.joined(production(lines))
        function = next(function_bodies(text))
        self.assertEqual(text[function[1]:function[2]], "{\n task.await(io) catch {};\n}")
        self.assertEqual(list(check_diagnostics.unnamed_cancellation_catches(production(lines))), [3])


if __name__ == "__main__":
    unittest.main()
