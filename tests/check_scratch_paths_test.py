"""A fresh checkout must not need a local migration script."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import check_scratch_paths as checker


class ScratchPathsTest(unittest.TestCase):
    def test_exclusion_calls_and_comprehensions_are_not_literal_patterns(self):
        tracker = "." + "scratch"
        for value in (
            f'[p.read_text() for p in Path().glob("{tracker}/*.txt")]',
            f'list(Path().glob("{tracker}/*.txt"))',
        ):
            with self.subTest(value=value), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "build.zig").write_text("")
                (root / "tests").mkdir()
                (root / "tests/example_test.py").write_text(f'rules = {{"exclude": {value}}}\n')
                self.assertEqual(len(list(checker.violations(root))), 1)

    def test_exclusion_glob_passes_but_tracker_read_still_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "build.zig").write_text("")
            (root / "tests").mkdir()
            path = root / "tests/example_test.py"
            tracker = "." + "scratch"
            path.write_text(f'rules = {{"exclude": ["{tracker}/**"]}}\n')
            self.assertEqual(list(checker.violations(root)), [])
            path.write_text(path.read_text() + f'(ROOT / "{tracker}/tracker.json").read_text()\n')
            self.assertEqual(len(list(checker.violations(root))), 1)

    def test_tracker_script_read_fails_but_tracked_script_passes(self):
        for folder, count in (("." + "scratch", 1), ("tools", 0)):
            with self.subTest(folder=folder), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "build.zig").write_text("")
                (root / "tests").mkdir()
                (root / "tests/example_test.py").write_text(
                    f'script = ROOT / "{folder}/migration/convert.py"\nscript.read_text()\n')
                self.assertEqual(len(list(checker.violations(root))), count)

    def test_build_paths_and_split_path_components_fail(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "tools").mkdir()
            (root / "tools/example.py").write_text('path = ROOT / ".' + 'scratch" / "input"\n')
            (root / "build.zig").write_text('const path = b.path(".' + 'scratch/input");\n')
            self.assertEqual(len(list(checker.violations(root))), 2)

    def test_repository_has_no_local_tracker_inputs(self):
        self.assertEqual(list(checker.violations(Path(__file__).resolve().parents[1])), [])


if __name__ == "__main__":
    unittest.main()
