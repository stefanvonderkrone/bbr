"""Regression checks for the live bbr run denial checker and the ocr-review deny rules."""

import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "tools"
sys.path.insert(0, str(TOOLS))
spec = importlib.util.spec_from_file_location("check_live_run_denial", TOOLS / "check_live_run_denial.py")
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


def ocr_review_rules():
    text = re.sub(r"^\s*//.*$", "", (ROOT / "opencode.jsonc").read_text(encoding="utf-8"), flags=re.MULTILINE)
    rules = json.loads(text)["agents"]["ocr-review"]["permissions"]
    return [("shell", rule["resource"], rule["effect"]) for rule in rules if rule["action"] in ("shell", "*")]


class MatchesTest(unittest.TestCase):
    def test_trailing_space_star_also_matches_no_arguments(self):
        self.assertTrue(checker.matches("shell", "bbr *", "bbr"))
        self.assertTrue(checker.matches("shell", "bbr *", "bbr demo"))
        self.assertFalse(checker.matches("shell", "bbr *", "bbrx"))

    def test_each_subcommand_is_matched_on_its_own(self):
        rules = [("shell", "./bbr *", "deny")]
        for command in ["cd /tmp/checkout&&./bbr demo", "cd x;./bbr demo", "true|./bbr", "true||./bbr", "true&./bbr", "true\n./bbr"]:
            self.assertEqual(checker.decision(rules, "shell", command), "deny", command)
        self.assertEqual(checker.decision(rules, "shell", "echo './bbr; x'"), "allow")
        self.assertEqual(checker.decision(rules, "shell", "echo x\\;./bbr demo"), "allow")

    def test_a_redirection_to_a_file_descriptor_is_not_a_separator(self):
        self.assertEqual(checker.subcommands("zig build test 2>&1"), ["zig build test 2>&1"])
        self.assertEqual(checker.subcommands("zig build test <&3"), ["zig build test <&3"])
        self.assertEqual(checker.subcommands("zig build test &> /tmp/log"), ["zig build test &> /tmp/log"])
        self.assertEqual(checker.subcommands("zig build test &>>/tmp/log"), ["zig build test &>>/tmp/log"])
        self.assertEqual(checker.subcommands("zig build test >| /tmp/log"), ["zig build test >| /tmp/log"])

    def test_the_whole_text_of_a_compound_command_is_not_matched(self):
        rules = [("shell", "*sh -c *bbr*", "deny")]
        self.assertEqual(checker.decision(rules, "shell", "sh -c true; echo bbr"), "allow")
        self.assertEqual(checker.decision(rules, "shell", "sh -c 'true; bbr'"), "deny")

    def test_last_matching_rule_wins(self):
        rules = [("read", "*.env.*", "deny"), ("read", "*.env.example", "allow")]
        self.assertEqual(checker.decision(rules, "read", ".env.example"), "allow")
        self.assertEqual(checker.decision(rules, "read", ".env.local"), "deny")


class FailuresTest(unittest.TestCase):
    def test_the_repo_rules_pass(self):
        self.assertEqual(checker.failures(checker.top_level_rules(ROOT)), [])

    def test_a_missing_deny_rule_fails(self):
        rules = [rule for rule in checker.top_level_rules(ROOT) if rule[1] != "*zig build run *"]
        self.assertIn("opencode.jsonc must deny: zig build run", checker.failures(rules))

    def test_only_a_path_to_the_bbr_executable_is_a_bbr_path(self):
        rules = checker.top_level_rules(ROOT)
        for command in [
            "gh pr create --repo stefanvonderkrone/bbr --base main",
            "gh run list --repo stefanvonderkrone/bbr",
            "cd /tmp/src/bbr && zig build test",
            "gh pr list --repo robin/bbr",
            "cd ~/src/robin/bbr && zig build test",
        ]:
            self.assertEqual(checker.decision(rules, "shell", command), "allow", command)
        for command in [
            "/usr/local/bin/bbr --help",
            "bin/bbr demo",
            "timeout 5 bin/bbr demo",
            "./bbr",
            "timeout 5 ./bbr demo",
            "FOO=1 ./bbr demo",
            "bbr review",
        ]:
            self.assertEqual(checker.decision(rules, "shell", command), "deny", command)

    def test_a_deny_rule_over_an_allowed_command_fails(self):
        rules = checker.top_level_rules(ROOT) + [("shell", "zig build *", "deny")]
        self.assertIn("opencode.jsonc must not deny: zig build test --summary all", checker.failures(rules))


class BuildStepsTest(unittest.TestCase):
    def test_a_failed_step_listing_names_the_cause(self):
        failure = subprocess.CalledProcessError(1, ["zig", "build", "-l"], stderr="build.zig:1:1: error: expected token")
        with mock.patch.object(checker.subprocess, "run", side_effect=failure):
            with self.assertRaises(SystemExit) as raised:
                checker.build_steps(ROOT)
        self.assertIn("build.zig:1:1: error: expected token", str(raised.exception.code))


class OcrReviewRulesTest(unittest.TestCase):
    def test_background_file_options_are_denied(self):
        rules = ocr_review_rules()
        self.assertEqual(checker.decision(rules, "shell", "ocr delegate preview -B notes.md"), "deny")
        self.assertEqual(checker.decision(rules, "shell", "ocr delegate preview --background-file notes.md"), "deny")

    def test_rg_context_lines_stay_allowed(self):
        self.assertEqual(checker.decision(ocr_review_rules(), "shell", "rg -B 3 pattern src"), "allow")


if __name__ == "__main__":
    unittest.main()
