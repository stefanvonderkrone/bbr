"""A test that launches bbr must give it a temporary cache home."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import check_test_cache_home as checker

CACHE = "XDG_" + "CACHE_HOME"
BINARY = "zig-out/bin/" + "bbr"
CONTROL = "verify-bbr/scripts/" + "control.py"


def write(root, files):
    for name, text in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


def found(files):
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        write(root, {
            "tests/cli_env.py": f'def cli_env(**variables):\n    return {{"{CACHE}": "/tmp/cache", **variables}}\n',
            ".agents/skills/" + CONTROL: f'command = ["env", "-i", "{CACHE}=/tmp/cache"]\n',
            **files,
        })
        return list(checker.violations(root))


class TestCacheHomeTest(unittest.TestCase):
    def test_each_launch_without_the_variable_fails(self):
        for name, text in (
            ("tests/run_cli_test.py", 'subprocess.run([sys.argv[1], "--help"], env={})\n'),
            ("tests/release_test.sh", f"./{BINARY} --version\n"),
            ("tests/launch.zig", "fn launch() !void {\n    _ = try std.process.run(gpa, io, .{ .argv = argv });\n}\n"),
        ):
            with self.subTest(name=name):
                messages = found({name: text})
                self.assertEqual(len(messages), 1)
                self.assertIn(name, messages[0])
                self.assertIn(CACHE, messages[0])

    def test_a_variable_named_only_in_a_comment_fails(self):
        for name, text in (
            ("tests/run_cli_test.py", f"subprocess.run([sys.argv[1]], env={{}})  # {CACHE}\n"),
            ("tests/run_cli_test.py", "# env=cli_env()\nsubprocess.run([sys.argv[1]], env={})\n"),
            ("tests/release_test.sh", f"./{BINARY} --version  # {CACHE}\n"),
            ("tests/release_test.sh", f"# {CACHE}=/tmp/cache\n./{BINARY} --version\n"),
        ):
            with self.subTest(name=name, text=text):
                messages = found({name: text})
                self.assertEqual(len(messages), 1)
                self.assertIn(name, messages[0])

    def test_each_launch_with_the_variable_passes(self):
        for name, text in (
            ("tests/run_cli_test.py", 'subprocess.run([sys.argv[1], "--help"], env=cli_env())\n'),
            ("tests/run_cli_test.py", f'subprocess.run([sys.argv[1]], env={{"{CACHE}": temporary}})\n'),
            ("tests/release_test.sh", f'{CACHE}="$tmp/cache" ./{BINARY} --version\n'),
            ("tests/run_cli_test.py", f'subprocess.run([sys.argv[1]], env={{"#": "", "{CACHE}": temporary}})\n'),
            ("tests/release_test.sh", f'echo " # "; {CACHE}="$tmp/cache" ./{BINARY} --version\n'),
            ("tests/launch.zig", f'fn launch() !void {{\n    try env.put("{CACHE}", cache_home);\n    _ = try std.process.run(gpa, io, .{{ .argv = argv }});\n}}\n'),
            ("tests/tui_ci_test.py", f'subprocess.check_output([ROOT / ".agents/skills/{CONTROL}", "launch"])\n'),
        ):
            with self.subTest(name=name, text=text):
                self.assertEqual(found({name: text}), [])

    def test_a_file_that_launches_no_bbr_passes(self):
        self.assertEqual(found({"tests/plain_test.py": 'subprocess.run(["git", "status"])\n'}), [])

    def test_a_launcher_without_the_variable_fails(self):
        messages = found({"tests/cli_env.py": "def cli_env(**variables):\n    return variables\n"})
        self.assertEqual(len(messages), 1)
        self.assertIn("tests/cli_env.py", messages[0])

    def test_repository_tests_set_the_cache_home(self):
        self.assertEqual(list(checker.violations(Path(__file__).resolve().parents[1])), [])


if __name__ == "__main__":
    unittest.main()
