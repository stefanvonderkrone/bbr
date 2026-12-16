import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CHECKER = Path(__file__).resolve().parents[1] / "tools/check_review_rules.py"


class ReviewRulesTest(unittest.TestCase):
    def test_stale_rules_fail_without_writing_the_target(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            rules_dir = root / ".opencodereview"
            rules_dir.mkdir()
            (rules_dir / "build_rules.py").write_text('rules = {"rule": "current"}\n', encoding="utf-8")
            target = rules_dir / "rule.json"
            for text in ('{"rule": "old"}\n', None, json.dumps({"rule": "current"}, indent=2) + "\n"):
                with self.subTest(text=text):
                    if text is None:
                        target.unlink()
                    else:
                        target.write_text(text, encoding="utf-8")
                    result = subprocess.run(
                        [sys.executable, str(CHECKER), str(root)], capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(result.returncode, 0 if text and "current" in text else 1, result.stderr)
                    if result.returncode:
                        self.assertIn("run python3 .opencodereview/build_rules.py", result.stderr)
                    self.assertEqual(target.read_text(encoding="utf-8") if target.exists() else None, text)

    def test_coderabbit_exclusions_must_match_the_ocr_excludes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            rules_dir = root / ".opencodereview"
            rules_dir.mkdir()
            rules = {"exclude": [".scratch/**", "vendors/**"]}
            (rules_dir / "build_rules.py").write_text(f"rules = {rules!r}\n", encoding="utf-8")
            (rules_dir / "rule.json").write_text(json.dumps(rules, indent=2) + "\n", encoding="utf-8")
            for filters, code in (('"!.scratch/**"\n    - "!vendors/**"', 0), ('"!.scratch/**"', 1)):
                with self.subTest(filters=filters):
                    (root / ".coderabbit.yaml").write_text(f"reviews:\n  path_filters:\n    - {filters}\n", encoding="utf-8")
                    result = subprocess.run(
                        [sys.executable, str(CHECKER), str(root)], capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(result.returncode, code, result.stderr)
                    if code:
                        self.assertIn("Only OCR skips ['vendors/**']", result.stderr)


if __name__ == "__main__":
    unittest.main()
