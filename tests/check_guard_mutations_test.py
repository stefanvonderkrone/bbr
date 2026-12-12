"""The guard mutation table stays in step with the source."""

import contextlib
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
spec = importlib.util.spec_from_file_location("check_guard_mutations", ROOT / "tools/check_guard_mutations.py")
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


class GuardMutationSnippetsTest(unittest.TestCase):
    def test_every_snippet_matches_once_in_the_source(self):
        self.assertEqual(list(checker.snippet_problems(ROOT, checker.MUTATIONS)), [])

    def test_a_changed_guard_names_its_entry(self):
        with tempfile.TemporaryDirectory() as temp:
            Path(temp, "a.zig").write_text("if (ready) return;\n", encoding="utf-8")
            mutation = checker.Mutation("demo", "a.zig", "if (done) return;", "", "test")
            found = list(checker.snippet_problems(Path(temp), [mutation]))
        self.assertEqual(len(found), 1)
        self.assertIn("demo: the original snippet matches 0 times in a.zig", found[0])


class GuardMutationSlotsTest(unittest.TestCase):
    def test_a_second_run_gets_other_scratch_slots(self):
        with tempfile.TemporaryDirectory() as temp, contextlib.ExitStack() as first, contextlib.ExitStack() as second:
            held = list(checker.claim_slots(Path(temp), 2, first))
            other = list(checker.claim_slots(Path(temp), 2, second))
        self.assertEqual([path.name for path in held], ["0", "1"])
        self.assertEqual([path.name for path in other], ["2", "3"])


if __name__ == "__main__":
    unittest.main()
