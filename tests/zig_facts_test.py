"""Contract tests for the host Zig parser and its Python source views."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from zig_facts import executable, files, for_source
from source_lines import function_bodies, production, zig_code_without_literals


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
        self.assertEqual([n for n, _ in production(zig_code_without_literals(source))], [1, 3])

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


if __name__ == "__main__":
    unittest.main()
