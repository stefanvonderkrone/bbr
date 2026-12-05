"""Regression checks for the agent-document validator."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import check_agent_docs as checker


class AgentDocsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for name in ("AGENTS.md", "docs/reference.md"):
            self.write(name, "# Documentation\n")

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def ticket(self, number, status="ready-for-agent", blockers="none", kind=""):
        self.write(f".scratch/feature/issues/{number:02}-ticket.md",
                   f"# Ticket\n\n**Status:** {status}\n{kind}**Blocked by:** {blockers}\n")

    def test_valid_links_and_historical_metadata(self):
        self.ticket(1, status="done")
        self.ticket(2, status="completed", blockers="01 - First ticket")
        self.write(".scratch/feature/SPEC.md", "Status: resolved\n")
        self.write("AGENTS.md", "[Reference](docs/reference.md#entry-points)\n"
                   "[Web](https://example.com/absent)\n`[Example](absent.md)`\n"
                   "```md\n[Example](absent.md)\n```\n")
        self.assertEqual(checker.check(self.root), [])

    def test_broken_link_and_invalid_status(self):
        self.write("AGENTS.md", "[Missing](missing.md)\n")
        self.ticket(1, status="typo")
        errors = "\n".join(checker.check(self.root))
        self.assertIn("broken link missing.md", errors)
        self.assertIn("invalid or missing Status: 'typo'", errors)

    def test_missing_blocker_and_cycle(self):
        self.ticket(1, blockers="02; 03 - Missing ticket")
        self.ticket(2, blockers="01")
        errors = "\n".join(checker.check(self.root))
        self.assertIn("missing blocker 03", errors)
        self.assertIn("dependency cycle", errors)

    def test_stale_open_spec(self):
        self.ticket(1, status="resolved")
        self.write(".scratch/feature/SPEC.md", "Status: ready-for-agent\n")
        self.assertTrue(any("spec is still open" in e for e in checker.check(self.root)))

    def test_integrated_acceptance_can_keep_spec_claimed(self):
        self.ticket(1, status="resolved")
        self.write(".scratch/feature/SPEC.md", "Status: claimed\n")
        self.assertEqual(checker.check(self.root), [])

    def test_premature_spec_closure(self):
        self.ticket(1)
        self.write(".scratch/feature/SPEC.md", "Status: resolved\n")
        self.assertTrue(any("unfinished implementation" in e for e in checker.check(self.root)))

    def test_decisions_do_not_close_spec(self):
        self.ticket(1, status="resolved", kind="Type: grilling\n")
        self.write(".scratch/feature/SPEC.md", "Status: ready-for-agent\n")
        self.assertEqual(checker.check(self.root), [])

    def test_separate_implementation_directory(self):
        self.ticket(1, status="resolved")
        self.write(".scratch/decisions/SPEC.md",
                   "Status: resolved\nImplementation directory: ../feature\n")
        self.assertEqual(checker.check(self.root), [])

    def test_section_blockers(self):
        self.ticket(1, status="resolved")
        self.write(".scratch/feature/issues/02-ticket.md",
                   "Status: ready-for-agent\n\n## Blocked by\n\n- 01 - First ticket\n")
        self.assertEqual(checker.check(self.root), [])

    def test_linked_blockers_and_paths_with_spaces(self):
        self.ticket(1, status="resolved")
        self.ticket(2, blockers="[01 - First ticket](01-ticket.md)")
        self.write("docs/space name.md", "# Reference\n")
        self.write("AGENTS.md", '[Reference](<docs/space name.md> "Title")\n')
        self.assertEqual(checker.check(self.root), [])

    def test_period_separated_blockers(self):
        self.ticket(1, blockers="02 - First. 03 - Second.")
        self.ticket(2, status="resolved")
        errors = "\n".join(checker.check(self.root))
        self.assertIn("missing blocker 03", errors)

    def test_empty_or_mixed_none_blockers_fail(self):
        self.ticket(1, blockers="")
        self.ticket(2, blockers="none, 99")
        errors = "\n".join(checker.check(self.root))
        self.assertIn("missing Blocked by", errors)
        self.assertIn("invalid blocker: 'none'", errors)
        self.assertIn("missing blocker 99", errors)

    def test_reference_style_links(self):
        self.write("AGENTS.md", "[Missing][ref]\n\n[ref]: absent.md\n")
        self.assertTrue(any("broken link absent.md" in e for e in checker.check(self.root)))

    def test_footnote_text_is_not_a_reference_destination(self):
        self.write("AGENTS.md", "Text[^note].\n\n[^note]: [Reference](docs/reference.md)\n")
        self.assertEqual(checker.check(self.root), [])

    def test_agents_md_above_the_size_cap_explains_what_to_keep(self):
        self.write("AGENTS.md", "x" * (checker.AGENTS_MD_CAP + 1))
        errors = "\n".join(checker.check(self.root))
        self.assertIn("AGENTS.md: 5,001 bytes, above the cap of 5,000", errors)
        self.assertIn("Every session loads AGENTS.md", errors)
        self.assertIn("Put checked rules in their checks", errors)

    def test_agents_md_at_the_size_cap_passes(self):
        self.write("AGENTS.md", "x" * checker.AGENTS_MD_CAP)
        self.assertEqual(checker.check(self.root), [])

    def test_two_adrs_with_one_number_fail(self):
        self.write("docs/adr/0016-first.md", "# First\n")
        self.write("docs/adr/0017-second.md", "# Second\n")
        self.write("docs/adr/0017-third.md", "# Third\n")
        errors = "\n".join(checker.check(self.root))
        self.assertIn("docs/adr/0017-third.md: ADR number 0017 is also used by 0017-second.md", errors)
        self.assertIn("only sees one tree", errors)
        self.assertNotIn("0016", errors)

    def test_two_adrs_with_one_number_and_different_zero_padding_fail(self):
        self.write("docs/adr/0017-first.md", "# First\n")
        self.write("docs/adr/017-second.md", "# Second\n")
        errors = "\n".join(checker.check(self.root))
        self.assertIn("docs/adr/017-second.md: ADR number 017 is also used by 0017-first.md", errors)


    def test_historical_tracker_links_outside_tracker_are_not_checked(self):
        self.write(".scratch/feature/notes.md",
                   "[Old rule](../../docs/removed.md)\n[Old root](../../../removed.md)\n"
                   "[Encoded](%2e%2e/%2e%2e/docs/removed.md)\n")
        self.assertEqual(checker.check(self.root), [])

    def test_tracker_links_within_tracker_still_fail(self):
        self.write(".scratch/feature/notes.md",
                   "[Missing](../other/missing.md)\n[Reference][old]\n\n[old]: missing.md\n")
        errors = "\n".join(checker.check(self.root))
        self.assertIn("broken link ../other/missing.md", errors)
        self.assertIn("broken link missing.md", errors)

    def test_skill_links_do_not_get_the_historical_tracker_exception(self):
        self.write(".agents/skills/example/SKILL.md", "[Missing](../../../missing.md)\n")
        self.assertTrue(any("broken link" in e for e in checker.check(self.root)))

if __name__ == "__main__":
    unittest.main()
