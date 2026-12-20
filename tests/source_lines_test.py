"""Regression checks for the comment-free source lines that every line checker reads."""

import ast
from pathlib import Path
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS))
from source_lines import group_end, zig_code, zig_code_without_literals, zig_files  # noqa: E402
from zig_facts import for_source
from zig_fixture import fragment_sources


def test_spans(source):
    return [(node["span"]["start"], node["span"]["end"]) for node in for_source(source).tests]


class ZigCodeTest(unittest.TestCase):
    def test_comments_end_the_code(self):
        for line, code in (
            ("// note", ""),
            ("    /// doc", ""),
            ("//! module doc", ""),
            ("const a = 1; // note", "const a = 1;"),
            ("const a = 1;//note", "const a = 1;"),
        ):
            with self.subTest(line=line):
                self.assertEqual(zig_code(line), [code])

    def test_literals_keep_their_comment_markers(self):
        for line in (
            'const url = "https://example.test";',
            'const quote = "\\"//";',
            'const slash = "\\\\"; const url = "a//b";',
            "const quote = '\"'; const url = \"https://example.test\";",
            "const quote = '\\''; const url = \"https://example.test\";",
            "    \\\\ // a multiline string line",
            "const text = \\\\ // a multiline string line",
        ):
            with self.subTest(line=line):
                self.assertEqual(zig_code(line), [line])

    def test_a_comment_after_a_literal(self):
        self.assertEqual(zig_code('const url = "https://example.test"; // the base'), ['const url = "https://example.test";'])

    def test_each_line_stands_alone(self):
        self.assertEqual(zig_code('const open = "a;\n// note\nconst b = 2;'), ['const open = "a;', "", "const b = 2;"])


class ZigCodeWithoutLiteralsTest(unittest.TestCase):
    def test_comment_mode_masks_literals_but_keeps_reason_text(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "fixture.zig").write_text('call("https://a"); // "reason" { }\n', encoding="utf-8")
            with fragment_sources(root):
                self.assertEqual(list(zig_files(root, ("fixture.zig",), literals=False, comments=True)),
                                 [(Path("fixture.zig"), ['call(""); // "reason" { }'])])

    def test_balanced_call_stops_before_the_next_call(self):
        self.assertEqual(group_end("f(g(), .{}) next()", 1), 11)

    def test_test_blocks_cover_multiline_and_nested_declarations(self):
        source = 'const S = struct {\ntest\n""\n{ f(.{}); }\n};\ntest { g(); }'
        spans = test_spans(source)
        self.assertEqual([source[start:end] for start, end in spans], ['test\n""\n{ f(.{}); }', 'test { g(); }'])

    def test_all_test_name_forms_have_complete_spans(self):
        for declaration in ('test {}', 'test "" {}', "test smoke {}"):
            with self.subTest(declaration=declaration):
                self.assertEqual(test_spans(declaration), [(0, len(declaration))])

    def test_a_name_that_starts_with_test_is_not_a_test_block(self):
        for source in ("fn f() testResult { g(); }", "const testing_x = T{};", 'test"" { g(); }'):
            with self.subTest(source=source):
                spans = test_spans(source)
                self.assertEqual(bool(spans), source.startswith('test""'))

    def test_literals_are_emptied_and_code_stays(self):
        for line, code in (
            ('const help = "stdout().writer(";', 'const help = "";'),
            ("const q = '\\''; f(); // note", "const q = ''; f();"),
            ('const s = "\\"//"; g();', 'const s = ""; g();'),
            ("    \\\\ stdout().writer(", "    \\\\"),
            ("w = stdout().writer(io, \\\\ // text", "w = stdout().writer(io, \\\\"),
        ):
            with self.subTest(line=line):
                self.assertEqual(zig_code_without_literals(line), [code])


NO_ZIG_SOURCE = {
    "check_agent_docs.py": "reads the Markdown agent documents, not Zig source",
    "check_grammar_library_delivery.py": "hashes and damages binary GrammarLibrary artifacts, not Zig source",
    "check_grammar_library_delivery_test.py": "tests binary artifact reads in fixture programs. Zig enumeration uses source_lines.zig_files",
    "check_live_run_denial.py": "reads the opencode.jsonc permission rules and the zig build -l step list, not Zig source",
    "check_guard_mutations.py": "replaces an exact snippet in a scratch copy of the raw Zig source, so it needs the comments",
    "check_review_rules.py": "compares generated JSON with its Python generator, not Zig source",
    "check_vendored_grammars.py": "hashes the vendored Grammar files and parses the ZON manifest, not Zig code lines",
}
MARKDOWN_READERS = {
    "check_doc_symbols.py": "markdown_lines",
    "check_scratch_paths.py": "python_paths",
    "check_test_cache_home.py": "script_texts",
}
RAW_READS = ("read_text(", "read_bytes(", "open(", ".splitlines()")


def checker_problems(path):
    """Each way the checker at `path` reads source text itself instead of through source_lines.zig_files."""
    text = path.read_text(encoding="utf-8")
    if path.name in MARKDOWN_READERS:
        reader = MARKDOWN_READERS[path.name]
        for node in ast.parse(text).body:
            if isinstance(node, ast.FunctionDef) and node.name == reader:
                text = text.replace(ast.get_source_segment(text, node), "")
                break
    fix = (
        f"tools/{path.name}: read Zig source only with source_lines.zig_files, which drops comments outside literals. "
        f"A checker that reads no Zig source goes in NO_ZIG_SOURCE in tests/source_lines_test.py with its reason."
    )
    problems = [f"{fix} It calls {raw}" for raw in RAW_READS if raw in text]
    if "from source_lines import zig_files" not in text:
        problems.append(f"{fix} It does not import zig_files.")
    return problems


class CheckersTest(unittest.TestCase):
    def test_markdown_exception_does_not_hide_other_raw_reads(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "check_doc_symbols.py"
            document_reader = (
                "from source_lines import zig_files\n"
                "def markdown_lines(path):\n"
                "    with path.open() as document:\n"
                "        yield from document\n"
            )
            path.write_text(document_reader, encoding="utf-8")
            self.assertEqual(checker_problems(path), [])
            path.write_text(
                document_reader + "def source_names(path):\n    return path.read_text()\n",
                encoding="utf-8",
            )
            problems = checker_problems(path)
            self.assertEqual(len(problems), 1)
            self.assertIn("It calls read_text(", problems[0])

    def test_markdown_reader_exceptions_name_existing_functions(self):
        for name, reader in MARKDOWN_READERS.items():
            tree = ast.parse((TOOLS / name).read_text(encoding="utf-8"))
            self.assertTrue(any(isinstance(node, ast.FunctionDef) and node.name == reader for node in tree.body))

    def test_every_zig_checker_reads_lines_through_source_lines(self):
        for name in NO_ZIG_SOURCE:
            self.assertTrue((TOOLS / name).is_file(), f"NO_ZIG_SOURCE names tools/{name}, which does not exist.")
        for path in sorted(TOOLS.glob("check_*.py")):
            if path.name in NO_ZIG_SOURCE:
                continue
            with self.subTest(checker=path.name):
                self.assertEqual(checker_problems(path), [])


if __name__ == "__main__":
    unittest.main()
