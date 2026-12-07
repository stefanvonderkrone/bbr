"""Code names in the retained agent and CLI references must stay current."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import check_doc_symbols as checker


class DocSymbolsTest(unittest.TestCase):
    def check(self, document, source="", path="AGENTS.md", allowlist="", documents=True):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            placeholders = (("skills/bbr/SKILL.md", ""), (".agents/skills/zig/SKILL.md", ""),
                            (".agents/skills/verify-bbr/SKILL.md", "")) if documents else ()
            for name, text in (
                ("AGENTS.md", ""), *placeholders, ("src/example.zig", source),
                ("tools/doc_symbols_allowlist.txt", allowlist), (path, document),
            ):
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(text)
            return list(checker.violations(root))

    def test_retained_documents_check_dotted_undotted_and_tag_names(self):
        source = "const Item = struct { field: usize, }; const State = enum { ready };"
        for path in ("AGENTS.md", "skills/bbr/SKILL.md", "skills/bbr/VERBS.md"):
            with self.subTest(path=path):
                self.assertEqual(self.check("Use `Item.field`, `State.ready`, `.ready`, and `Item`.", source, path), [])
                for name in ("Item.missing", "Missing", ".missing"):
                    found = self.check(f"Use `{name}`.", source, path)
                    self.assertEqual(len(found), 1)
                    self.assertIn(f"{path}:1: `{name}`", found[0])

    def test_container_member_must_belong_to_that_container(self):
        found = self.check("Use `Item.other`.", "const Item = struct { field: usize }; const other = 1;")
        self.assertEqual(len(found), 1)

    def test_comments_and_literals_do_not_declare_symbols(self):
        found = self.check("Use `missing`.", '// missing\nconst name = "missing";')
        self.assertEqual(len(found), 1)

    def test_fenced_examples_external_names_and_paths_do_not_count(self):
        self.assertEqual(self.check(
            "```zig\n`missing`\n```\n~~~\n`other`\n~~~\n"
            "Use `std.mem.eql`, `vaxis.Cell`, `error.X`, and `src/file.zig`.\n"
        ), [])

    def test_allowlist_is_scoped_to_the_document_and_needs_a_reason(self):
        allowed = "skills/bbr/SKILL.md | Example | User input, not a symbol.\n"
        self.assertEqual(self.check("Use `Example`.", path="skills/bbr/SKILL.md", allowlist=allowed), [])
        found = self.check("Use `Example`.", allowlist=allowed)
        self.assertTrue(any("AGENTS.md:1: `Example`" in message for message in found))
        found = self.check("Use `Example`.", allowlist="AGENTS.md | Example | \n")
        self.assertTrue(any("write `path | name | reason`" in message for message in found))
        self.assertTrue(any("AGENTS.md:1: `Example`" in message for message in found))

    def test_an_unused_allowlist_entry_fails(self):
        found = self.check("No names.", allowlist="AGENTS.md | Example | User input.\n")
        self.assertEqual(len(found), 1)
        self.assertIn("`Example` in AGENTS.md is not used", found[0])

    def test_a_document_pattern_without_a_match_fails(self):
        found = self.check("No names.", documents=False)
        self.assertEqual(len(found), len(checker.DOCUMENT_GLOBS))
        self.assertTrue(all("no document matches" in message for message in found))

    def test_bbr_and_tui_prefixes_resolve_source_names(self):
        self.assertEqual(self.check("Use `bbr.Item.field` and `tui.Item.field`.",
                                    "const Item = struct { field: usize };"), [])


if __name__ == "__main__":
    unittest.main()
