from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import convert_drops as converter


class ConvertDropsTest(unittest.TestCase):
    def test_reverted_twin_keeps_its_key_and_requires_retry(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "src").mkdir()
            path = root / "src/example.zig"
            path.write_text("fn f() void {\nfirst()\n catch {};\nsecond()\n catch {};\n}\n")
            before = converter.find_sites("src/example.zig", path.read_text())

            def convert(files, sites, *_):
                sites[0].state, sites[0].names = "resolved", ["Bad"]
                converter.revert(sites[1], "fixture")

            with patch.object(converter, "ROOT", root), patch.object(converter, "STATE", root / "state.json"), \
                    patch.object(sys, "argv", ["convert_drops.py", "--group", "empty"]), \
                    patch.object(converter, "analyze", return_value=(0, "")), \
                    patch.object(converter.subprocess, "run"), \
                    patch.object(converter, "converge", side_effect=convert) as converge:
                self.assertEqual(converter.main(), 0)
                after = converter.find_sites("src/example.zig", path.read_text())
                self.assertEqual(after[0].key, before[1].key)
                converge.reset_mock()
                self.assertEqual(converter.main(), 0)
                converge.assert_not_called()
                with patch.object(sys, "argv", ["convert_drops.py", "--group", "empty", "--retry"]), \
                        patch.object(converter, "converge") as retry:
                    self.assertEqual(converter.main(), 0)
                    self.assertEqual([site.key for site in retry.call_args.args[1]], [before[1].key])

    def verify_change(self, old, new, renamed=False):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "src").mkdir()
            path = root / "src/example.zig"
            path.write_text(old)
            for args in (["init", "-q"], ["add", "."],
                         ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
                          "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture"]):
                subprocess.run(["git", *args], cwd=root, check=True, capture_output=True, timeout=5)
            if renamed:
                path = path.rename(root / "src/renamed.zig")
            path.write_text(new)
            subprocess.run(["git", "add", "-A"], cwd=root, check=True, capture_output=True, timeout=5)
            with patch.object(converter, "ROOT", root):
                return converter.verify("HEAD")

    def test_verify_rejects_renames_with_or_without_code_changes(self):
        old = "fn f() void { x() catch {}; }\n" * 20
        for new in (old, old + "const changed = true;\n"):
            with self.subTest(changed=new != old):
                self.assertEqual(self.verify_change(old, new, renamed=True), 1)

    def test_verify_requires_the_original_handler_boundary(self):
        self.assertEqual(self.verify_change(
            "fn f() u8 { return fallible() catch 0 | 2; }",
            "fn f() u8 { return fallible() catch |err| switch (err) { error.Bad => 0 | 2 }; }",
        ), 1)
        self.assertEqual(self.verify_change(
            "fn f() u8 { return fallible() catch 0; }",
            "fn f() u8 { return fallible() catch |err| switch (err) { error.Bad => 0 }; }",
        ), 0)
        self.assertEqual(self.verify_change(
            "fn f() u8 { return fallible() catch 0 + 2; }",
            "fn f() u8 { return fallible() catch |err| switch (err) { error.Bad => 0 } + 2; }",
        ), 1)
        self.assertEqual(self.verify_change(
            "fn f() u8 { return fallible() catch 0; }",
            "fn f() u8 { return fallible() catch |err| switch (err) { error.Bad => 0; } }",
        ), 1)
        self.assertEqual(self.verify_change(
            "fn f() void { fallible() catch { return; }; }",
            "fn f() void { fallible() catch |err| switch (err) { error.Bad => { return; }, }; }",
        ), 0)

    def test_existing_reverted_outcomes_still_require_retry(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "src").mkdir()
            source = "fn f() void { x() catch {}; }\n"
            (root / "src/example.zig").write_text(source)
            site = converter.find_sites("src/example.zig", source)[0]
            with patch.object(converter, "ROOT", root), \
                    patch.object(converter, "load_state", return_value={site.legacy_key: {"state": "reverted"}}), \
                    patch.object(sys, "argv", ["convert_drops.py", "--group", "empty"]), \
                    patch.object(converter, "converge") as converge:
                self.assertEqual(converter.main(), 0)
                converge.assert_not_called()

    def test_format_and_final_analysis_timeouts_restore_source(self):
        for stage in ("format", "analysis"):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "src").mkdir()
                path = root / "src/example.zig"
                original = "fn f() void { x() catch {}; }\n"
                path.write_text(original)

                def convert(files, sites, *_):
                    sites[0].state, sites[0].names = "resolved", ["Bad"]

                timeout = subprocess.TimeoutExpired(stage, 300)
                with patch.object(converter, "ROOT", root), patch.object(converter, "STATE", root / "state.json"), \
                        patch.object(sys, "argv", ["convert_drops.py", "--group", "empty"]), \
                        patch.object(converter, "converge", side_effect=convert), \
                        patch.object(converter.subprocess, "run", side_effect=timeout if stage == "format" else None), \
                        patch.object(converter, "analyze", side_effect=timeout if stage == "analysis" else None):
                    with self.assertRaises(subprocess.TimeoutExpired):
                        converter.main()
                self.assertEqual(path.read_text(), original)
                self.assertFalse((root / "state.json").exists())

    def test_list_reads_the_current_checker_findings(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            shutil.copytree(ROOT / "tools", root / "tools", ignore=shutil.ignore_patterns("__pycache__"))
            script = root / "tools/convert_drops.py"
            self.assertTrue((script.parent / "check_build.zig").is_file())
            (root / "src").mkdir()
            (root / "src/example.zig").write_text("fn f() void { x() catch {}; }\n")
            result = subprocess.run(
                [sys.executable, str(script), "--list"],
                cwd=root, text=True, capture_output=True,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("src/example.zig:1", result.stdout)


if __name__ == "__main__":
    unittest.main()
