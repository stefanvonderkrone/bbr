from pathlib import Path
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import convert_drops as converter
from zig_facts import executable


class ConvertDropsTest(unittest.TestCase):
    def test_4825056201_catch_format_outcomes_survive_migration(self):
        source = "fn f() void {\nknown() catch |err| return err;\nwork() catch {};\n}\n"
        path = "src/example.zig"
        digest = hashlib.sha1(b"work() catch {};").hexdigest()[:12]
        old_key = f"{path}:catch:2:{digest}"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            (root / path).write_text(source)
            with patch.object(converter, "ROOT", root), \
                    patch.object(converter, "STATE", root / "state.json"), \
                    patch.object(converter, "load_state", return_value={old_key: {"state": "reverted"}}), \
                    patch.object(converter, "analyze", return_value=(0, "")), \
                    patch.object(converter, "write_state"), \
                    patch.object(sys, "argv", ["convert_drops.py", "--group", "empty"]), \
                    patch.object(converter, "converge") as converge:
                self.assertEqual(converter.main(), 0)
                converge.assert_not_called()
                with patch.object(sys, "argv", ["convert_drops.py", "--group", "empty", "--retry"]):
                    self.assertEqual(converter.main(), 0)
                    converge.assert_called_once()

    def test_formatted_converted_prongs_still_count_as_twins(self):
        source = "fn f() void {\nwork() catch {};\nwork() catch {};\n}\n"
        before = converter.find_sites("src/example.zig", source)
        converted = source.replace(
            "catch {}", "catch |err| switch (err) {\nerror.A,\nerror.B,\n=> {},\n}", 1,
        )
        after = converter.find_sites("src/example.zig", converted)
        self.assertEqual(len(after), 1)
        self.assertEqual(after[0].key, before[1].key)

    def test_converting_an_earlier_twin_on_the_same_line_keeps_the_key(self):
        source = "fn f() void {\nwork() catch {}; work() catch {};\n}\n"
        before = converter.find_sites("src/example.zig", source)
        before[0].state, before[0].names = "resolved", ["Bad"]
        converted = source[:before[0].catch_at] + before[0].text(source) + source[before[0].end:]
        after = converter.find_sites("src/example.zig", converted)
        self.assertEqual(len(after), 1)
        self.assertEqual(after[0].key, before[1].key)

    def test_legacy_reverted_twin_survives_an_earlier_conversion(self):
        source = "fn f() void {\nwork() catch {};\nwork() catch {};\n}\n"
        before = converter.find_sites("src/example.zig", source)
        self.assertNotEqual(before[0].key, before[1].key)
        before[0].state, before[0].names = "resolved", ["Bad"]
        converted = source[:before[0].catch_at] + before[0].text(source) + source[before[0].end:]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "src").mkdir()
            (root / "src/example.zig").write_text(converted)
            with patch.object(converter, "ROOT", root), \
                    patch.object(converter, "STATE", root / "state.json"), \
                    patch.object(converter, "analyze", return_value=(0, "")), \
                    patch.object(converter, "load_state", return_value={before[1].legacy_key: {"state": "reverted"}}), \
                    patch.object(sys, "argv", ["convert_drops.py", "--group", "empty"]), \
                    patch.object(converter, "converge") as converge:
                self.assertEqual(converter.main(), 0)
                converge.assert_not_called()

    def test_earlier_captured_catches_do_not_retry_reverted_sites(self):
        source = "fn f() void {\nwork() catch {};\n}\n"
        for addition in (
            "other() catch |err| return err;\n",
            "}\nfn g() void {\nother() catch |err| return err;\n",
        ):
            with self.subTest(addition=addition), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "src").mkdir()
                path = root / "src/example.zig"
                before = converter.find_sites("src/example.zig", source)[0]
                path.write_text(source.replace("work()", addition + "work()"))
                after = converter.find_sites("src/example.zig", path.read_text())[0]
                self.assertEqual(after.key, before.key)
                with patch.object(converter, "ROOT", root), \
                        patch.object(converter, "load_state", return_value={before.key: {"state": "reverted"}}), \
                        patch.object(sys, "argv", ["convert_drops.py", "--group", "empty"]), \
                        patch.object(converter, "converge") as converge:
                    self.assertEqual(converter.main(), 0)
                    converge.assert_not_called()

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

    def test_key_migration_leaves_no_orphan_old_key(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "src").mkdir()
            source = "fn f() void { x() catch {}; }\n"
            (root / "src/example.zig").write_text(source)
            site = converter.find_sites("src/example.zig", source)[0]
            state = {site.catch_key: {"state": "reverted", "reason": "newer"},
                     site.legacy_key: {"state": "reverted", "reason": "older"}}
            with patch.object(converter, "ROOT", root), \
                    patch.object(converter, "load_state", return_value=state), \
                    patch.object(sys, "argv", ["convert_drops.py", "--list"]):
                self.assertEqual(converter.main(), 0)
            self.assertEqual(state, {site.key: {"state": "reverted", "reason": "newer"}})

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
                env=dict(os.environ, BBR_ZIG_FACTS=executable()),
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("src/example.zig:1", result.stdout)


if __name__ == "__main__":
    unittest.main()
