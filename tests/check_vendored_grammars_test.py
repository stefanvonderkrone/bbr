"""Regression checks for the vendored Grammar check."""

import hashlib
import os
import re
from unittest import mock
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS))
spec = importlib.util.spec_from_file_location("check_vendored_grammars", TOOLS / "check_vendored_grammars.py")
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)
import adapt_queries  # noqa: E402
import vendor_grammar  # noqa: E402

COMMIT = "a2f694478be07f89c2d03cc17858a8745a400c4b"
RAW_BASE = "; Base\n(identifier) @variable\n"
RAW_DEMO = "; inherits: base\n(comment) @comment @spell\n"


def digest(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class VendoredGrammarsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.vendor = self.root / checker.VENDOR
        self.write("runtime/src/lib.c", "// runtime\n")
        self.write("nvim-treesitter/LICENSE", "Apache-2.0\n")
        self.write("README.md", "# Vendored\n")
        self.write("nvim-treesitter/queries/base/highlights.scm", RAW_BASE)
        self.write("nvim-treesitter/queries/demo/highlights.scm", RAW_DEMO)
        self.write("demo/LICENSE", "MIT\n")
        self.write("demo/src/parser.c", "#define LANGUAGE_VERSION 15\n")
        adapted = adapt_queries.adapt("demo", "highlights", self.vendor / checker.RAW_QUERIES, COMMIT, frozenset({"demo"}))
        self.write("demo/queries/highlights.scm", adapted)
        self.files = [
            "demo/LICENSE",
            "demo/queries/highlights.scm",
            "demo/src/parser.c",
            "nvim-treesitter/queries/base/highlights.scm",
            "nvim-treesitter/queries/demo/highlights.scm",
        ]
        self.write_manifest()

    def write(self, path, text):
        target = self.vendor / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(text.encode("utf-8"))

    def write_manifest(self, extra_entry=""):
        files = "".join(
            f'.{{ .path = "{path}", .sha256 = "{hashlib.sha256((self.vendor / path).read_bytes()).hexdigest()}" }},\n'
            for path in self.files
        )
        self.write(
            "manifest.zig.zon",
            f""".{{
    .runtime = .{{ .lib_c_sha256 = "{digest('// runtime' + chr(10))}" }},
    .nvim_treesitter = .{{ .repository = "https://example.invalid", .commit = "{COMMIT}" }},
    .tree_sitter_cli = .{{ .version = "0.26.9" }},
    .grammars = .{{
        .demo = .{{
            .name = "Demo",
            .location = null,
            .symbol = "tree_sitter_demo",
            .abi = 15,
            .generated = null,
            .query_source = .nvim_treesitter,
            .sources = .{{"demo/src/parser.c"}},
            .highlights = "demo/queries/highlights.scm",
            .injections = null,
            .locals = null,
            .files = .{{
                {files}
            }},
            .matches = .{{ .filenames = .{{}}, .extensions = .{{".demo"}}, .shebangs = .{{}} }},
        }},
        {extra_entry}
    }},
}}
""",
        )

    def violations(self):
        return list(checker.violations(self.root))

    def assertOneViolation(self, fragment):
        found = self.violations()
        self.assertEqual(len(found), 1, found)
        self.assertIn(fragment, found[0])

    def test_clean_tree_passes(self):
        self.assertEqual(self.violations(), [])

    def test_changed_checksum(self):
        self.write("demo/src/parser.c", "#define LANGUAGE_VERSION 14\n")
        self.assertOneViolation("demo/src/parser.c: checksum differs")

    def test_unlisted_file_in_grammar_directory(self):
        self.write("demo/src/scanner.c", "// scanner\n")
        self.assertOneViolation("demo/src/scanner.c: file is not in .demo.files")

    def test_unlisted_shared_raw_query(self):
        self.write("nvim-treesitter/queries/other/highlights.scm", RAW_BASE)
        self.assertOneViolation("other/highlights.scm: shared file is in no .files list")

    def test_inherited_raw_query_must_be_listed(self):
        self.files.remove("nvim-treesitter/queries/base/highlights.scm")
        self.write_manifest()
        found = self.violations()
        self.assertTrue(any("does not list the raw query nvim-treesitter/queries/base/highlights.scm" in item for item in found), found)

    def test_manifest_entry_without_directory(self):
        self.write_manifest(extra_entry='.missing = .{ .name = "Missing", .files = .{}, .sources = .{}, .highlights = "missing/q.scm", .injections = null, .locals = null, .query_source = .upstream },')
        self.assertOneViolation("manifest entry .missing has no directory")

    def test_directory_without_manifest_entry(self):
        self.write("stray/LICENSE", "MIT\n")
        found = self.violations()
        self.assertIn(f"{checker.VENDOR}/stray: directory has no manifest entry", found)

    def test_changed_runtime_lib_c(self):
        self.write("runtime/src/lib.c", "// changed runtime\n")
        self.assertOneViolation("runtime/src/lib.c: checksum differs from .runtime.lib_c_sha256")

    def test_path_listed_twice(self):
        self.files.append("demo/LICENSE")
        self.write_manifest()
        self.assertIn(f"{checker.MANIFEST}: .demo.files lists a path twice", self.violations())

    def test_listed_file_is_missing(self):
        self.write_manifest()
        (self.vendor / "demo/LICENSE").unlink()
        self.assertIn(f"{checker.VENDOR}/demo/LICENSE: file in .demo.files is missing", self.violations())

    def test_source_not_in_files(self):
        self.write("demo/src/scanner.c", "// scanner\n")
        self.files.append("demo/src/scanner.c")
        self.write_manifest()
        text = (self.vendor / "manifest.zig.zon").read_text(encoding="utf-8")
        text = text.replace('.sources = .{"demo/src/parser.c"}', '.sources = .{"demo/src/parser.c", "demo/src/extra.c"}')
        self.write("manifest.zig.zon", text)
        self.assertIn(f"{checker.MANIFEST}: .demo uses demo/src/extra.c, which is not in .demo.files", self.violations())

    def test_hand_edited_adapted_query(self):
        path = self.vendor / "demo/queries/highlights.scm"
        path.write_bytes(path.read_bytes() + b"(string) @string\n")
        self.write_manifest()
        self.assertOneViolation("adapted query differs from a new adaptation")

    def test_the_build_uses_no_raw_query(self):
        manifest = self.vendor / "manifest.zig.zon"
        text = manifest.read_text(encoding="utf-8")
        manifest.write_text(text.replace('.highlights = "demo/queries/highlights.scm"', '.highlights = "nvim-treesitter/queries/demo/highlights.scm"'), encoding="utf-8")
        found = self.violations()
        self.assertIn(f"{checker.MANIFEST}: .demo uses nvim-treesitter/queries/demo/highlights.scm, but the build compiles only files under demo/", found)

    def test_command_exit_status(self):
        script = TOOLS / "check_vendored_grammars.py"
        clean = subprocess.run([sys.executable, script, self.root], capture_output=True, text=True)
        self.assertEqual(clean.returncode, 0, clean.stderr)
        self.write("demo/src/parser.c", "changed\n")
        changed = subprocess.run([sys.executable, script, self.root], capture_output=True, text=True)
        self.assertEqual(changed.returncode, 1)
        self.assertIn("checksum differs", changed.stderr)

    def test_zon_parser_reads_the_repository_manifest(self):
        manifest = checker.load_manifest(TOOLS.parent)
        self.assertEqual(manifest["grammars"]["zig"]["matches"]["extensions"], [".zig", ".zon"])
        self.assertEqual(manifest["grammars"]["bash"]["query_source"], "upstream")
        self.assertIsNone(manifest["grammars"]["zig"]["location"])


class VendorGrammarManifestTest(unittest.TestCase):
    ENTRY = {
        "name": "Demo",
        "repository": "https://example.invalid/tree-sitter-demo",
        "revision": "v1.0.0",
        "commit": "0" * 40,
        "location": "demo",
        "symbol": "tree_sitter_demo",
        "abi": 15,
        "generated": {"cli": "0.26.9", "command": "tree-sitter generate --abi 15", "js_runtime": "node v24.0.0"},
        "query_source": "nvim_treesitter",
        "sources": ["demo/demo/src/parser.c"],
        "highlights": "demo/queries/highlights.scm",
        "injections": None,
        "locals": None,
        "files": [{"path": "demo/LICENSE", "sha256": "1" * 64}],
        "matches": {"filenames": ["Demofile"], "extensions": [".demo", ".dm"], "shebangs": []},
    }

    def test_rendered_entry_parses_back(self):
        text = ".{\n    .grammars = .{\n" + vendor_grammar.render_entry("demo", self.ENTRY) + vendor_grammar.MANIFEST_END
        self.assertEqual(checker.parse_zon(text)["grammars"]["demo"], self.ENTRY)

    def test_update_manifest_replaces_or_appends_one_entry(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            manifest = root / checker.MANIFEST
            manifest.parent.mkdir(parents=True)
            manifest.write_text(".{\n    .grammars = .{\n" + vendor_grammar.render_entry("first", {"name": "First"}) + vendor_grammar.MANIFEST_END)
            vendor_grammar.update_manifest(root, "demo", vendor_grammar.render_entry("demo", {"name": "Old"}))
            vendor_grammar.update_manifest(root, "demo", vendor_grammar.render_entry("demo", {"name": "New"}))
            grammars = checker.load_manifest(root)["grammars"]
            self.assertEqual(list(grammars), ["first", "demo"])
            self.assertEqual(grammars["demo"], {"name": "New"})

    def test_parsers_entry_reads_install_info_and_requires(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "lua/nvim-treesitter").mkdir(parents=True)
            (root / "lua/nvim-treesitter/parsers.lua").write_text(
                "return {\n"
                "  demo = {\n    install_info = {\n      generate = true,\n      location = 'demo',\n"
                "      revision = 'v1.0.0',\n      url = 'https://example.invalid/demo',\n    },\n"
                "    requires = { 'demo_only' },\n    tier = 2,\n  },\n}\n"
            )
            entry = vendor_grammar.parsers_entry(root, "demo")
            self.assertEqual(entry, {"generate": True, "location": "demo", "revision": "v1.0.0", "url": "https://example.invalid/demo", "requires": ["demo_only"]})
            with self.assertRaises(vendor_grammar.VendorError):
                vendor_grammar.parsers_entry(root, "missing")


def run_git(directory, *arguments):
    identity = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"}
    return subprocess.run(["git", "-C", str(directory), "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *arguments], check=True, capture_output=True, encoding="utf-8", timeout=60,
                          env={**vendor_grammar.checkout_env(), **identity}).stdout.strip()


class VendorTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        base = Path(self.temp.name)
        self.repo, self.grammar, self.nvim = base / "bbr", base / "grammar", base / "nvim"
        self.commit_files(self.grammar, {"LICENSE": "MIT\n", "package-lock.json": "{}\n", "src/parser.c": "#define LANGUAGE_VERSION 15\nconst TSLanguage *tree_sitter_demo(void) {\n"})
        revision = run_git(self.grammar, "rev-parse", "HEAD")
        self.commit_files(self.nvim, {
            "lua/nvim-treesitter/parsers.lua": "return {\n  demo = {\n    install_info = {\n"
            f"      revision = '{revision}',\n      url = 'https://example.invalid/demo',\n    }},\n  }},\n}}\n".replace("}}", "}"),
            "runtime/queries/demo/highlights.scm": "(identifier) @variable\n",
        })

    def commit_files(self, directory, files):
        for path, text in files.items():
            (directory / path).parent.mkdir(parents=True, exist_ok=True)
            (directory / path).write_text(text, encoding="utf-8")
        if not (directory / ".git").exists():
            run_git(directory.parent, "init", "-q", str(directory))
        run_git(directory, "add", "-A")
        run_git(directory, "commit", "-q", "-m", "files")
        commit = run_git(directory, "rev-parse", "HEAD")
        manifest = self.repo / checker.MANIFEST
        if directory == getattr(self, "nvim", None) and manifest.is_file():
            text = re.sub(r'\.commit = "[0-9a-f]+"', f'.commit = "{commit}"', manifest.read_text(encoding="utf-8"), count=1)
            manifest.write_text(text, encoding="utf-8")
        elif directory == getattr(self, "nvim", None):
            manifest.parent.mkdir(parents=True, exist_ok=True)
            manifest.write_text(f'.{{\n    .nvim_treesitter = .{{ .commit = "{commit}" }},\n    .tree_sitter_cli = .{{ .version = "0.26.9" }},\n'
                                '    .grammars = .{\n        .other = .{ .name = "Other" },\n' + vendor_grammar.MANIFEST_END, encoding="utf-8")

    def vendor(self):
        return vendor_grammar.vendor(self.nvim, self.grammar, "demo", self.repo, display_name="Demo",
                                     matches={"filenames": None, "extensions": None, "shebangs": None}, injections=False, cli="tree-sitter")

    def test_a_tracked_change_in_a_checkout_stops_the_tool(self):
        (self.grammar / "src/parser.c").write_text("#define LANGUAGE_VERSION 14\n", encoding="utf-8")
        with self.assertRaisesRegex(vendor_grammar.VendorError, "uncommitted changes"):
            self.vendor()

    def test_a_change_outside_the_copied_files_does_not_stop_the_tool(self):
        (self.grammar / "package-lock.json").write_text("{ }\n", encoding="utf-8")
        self.vendor()

    def test_git_location_variables_of_the_caller_do_not_redirect_the_checkout(self):
        other = Path(self.temp.name) / "other"
        run_git(Path(self.temp.name), "init", "-q", str(other))
        with mock.patch.dict(os.environ, {"GIT_DIR": str(other / ".git"), "GIT_WORK_TREE": str(other)}):
            self.vendor()

    def test_the_adaptation_reads_only_the_upstream_queries(self):
        stale = self.repo / checker.VENDOR / "nvim-treesitter/queries/base/highlights.scm"
        stale.parent.mkdir(parents=True)
        stale.write_text("(comment) @stale\n", encoding="utf-8")
        self.commit_files(self.nvim, {"runtime/queries/demo/highlights.scm": "; inherits: (base)\n(identifier) @variable\n"})
        self.vendor()
        self.assertNotIn("@stale", (self.repo / checker.VENDOR / "demo/queries/highlights.scm").read_text(encoding="utf-8"))

    def test_a_raw_base_query_without_an_owner_goes(self):
        self.commit_files(self.nvim, {"runtime/queries/base/highlights.scm": "(comment) @comment\n",
                                      "runtime/queries/demo/highlights.scm": "; inherits: base\n(identifier) @variable\n"})
        vendor_grammar.update_manifest(self.repo, "demo", vendor_grammar.render_entry("demo", self.vendor()))
        base = self.repo / checker.VENDOR / "nvim-treesitter/queries/base/highlights.scm"
        self.assertTrue(base.is_file())
        self.commit_files(self.nvim, {"runtime/queries/demo/highlights.scm": "(identifier) @variable\n"})
        self.vendor()
        self.assertFalse(base.exists())

    def test_a_failed_adaptation_keeps_the_vendored_grammar(self):
        self.vendor()
        query = self.repo / checker.VENDOR / "demo/queries/highlights.scm"
        before = query.read_bytes()
        self.commit_files(self.nvim, {"runtime/queries/demo/highlights.scm": "((identifier) @variable (#unknown-predicate? @variable))\n"})
        with self.assertRaises(adapt_queries.AdaptError):
            self.vendor()
        self.assertEqual(query.read_bytes(), before)
        self.assertEqual((self.repo / checker.VENDOR / "nvim-treesitter/queries/demo/highlights.scm").read_text(encoding="utf-8"), "(identifier) @variable\n")


if __name__ == "__main__":
    unittest.main()
