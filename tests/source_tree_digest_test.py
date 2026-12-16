"""The source tree digest changes exactly when a cached check could read something new."""

import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "tools/source_tree_digest.py"
spec = importlib.util.spec_from_file_location("source_tree_digest", SCRIPT)
digest_tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(digest_tool)


class SourceTreeDigestTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        # The developer's Git configuration and repository variables must not reach the fixture.
        config_home = self.root.parent / (self.root.name + "-xdg")
        config_home.mkdir()
        self.addCleanup(config_home.rmdir)
        environment = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "XDG_CONFIG_HOME": str(config_home)})
        environment.start()
        self.addCleanup(environment.stop)
        for name in [name for name in os.environ if name.startswith("GIT_CONFIG_KEY_") or name.startswith("GIT_CONFIG_VALUE_")]:
            os.environ.pop(name)
        for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS"):
            os.environ.pop(name, None)
        (self.root / "src").mkdir()
        (self.root / "src/a.zig").write_text("const a = 1;\n", encoding="utf-8")

    def digest(self, zig_version="0.16.0"):
        return digest_tool.digest(self.root, zig_version)

    def test_a_changed_source_file_changes_the_digest(self):
        before = self.digest()
        (self.root / "src/a.zig").write_text("const a = 2;\n", encoding="utf-8")
        self.assertNotEqual(before, self.digest())

    def test_a_new_or_deleted_file_changes_the_digest(self):
        before = self.digest()
        (self.root / "src/b.zig").write_text("", encoding="utf-8")
        with_new = self.digest()
        self.assertNotEqual(before, with_new)
        (self.root / "src/b.zig").unlink()
        self.assertEqual(before, self.digest())

    def test_another_zig_version_changes_the_digest(self):
        self.assertNotEqual(self.digest("0.16.0"), self.digest("0.17.1"))

    def test_build_outputs_and_byte_code_do_not_change_the_digest(self):
        before = self.digest()
        for name in digest_tool.NOT_SOURCE:
            (self.root / name).mkdir()
            (self.root / name / "output").write_text("built", encoding="utf-8")
        (self.root / "src/__pycache__").mkdir()
        (self.root / "src/__pycache__/a.pyc").write_bytes(b"\0")
        self.assertEqual(before, self.digest())

    def test_a_file_behind_a_directory_link_is_part_of_the_digest(self):
        outside = tempfile.TemporaryDirectory()
        self.addCleanup(outside.cleanup)
        Path(outside.name, "c.zig").write_text("const c = 1;\n", encoding="utf-8")
        (self.root / "linked").symlink_to(outside.name, target_is_directory=True)
        before = self.digest()
        Path(outside.name, "c.zig").write_text("const c = 2;\n", encoding="utf-8")
        self.assertNotEqual(before, self.digest())

    def test_a_file_that_git_starts_to_ignore_changes_the_digest(self):
        """The version identity test copies the files that git lists, so the list is an input."""
        git = ["git", "-C", str(self.root), "-c", "init.defaultBranch=main"]
        subprocess.run([*git, "init", "-q"], check=True, timeout=60)
        before = self.digest()
        (self.root / ".git/info").mkdir(exist_ok=True)
        (self.root / ".git/info/exclude").write_text("src/a.zig\n", encoding="utf-8")
        self.assertNotEqual(before, self.digest())

    def test_a_link_cycle_and_a_broken_link_do_not_stop_the_digest(self):
        (self.root / "src/loop").symlink_to(self.root / "src", target_is_directory=True)
        (self.root / "src/missing.zig").symlink_to(self.root / "nowhere.zig")
        before = self.digest()
        os.unlink(self.root / "src/missing.zig")
        (self.root / "src/missing.zig").symlink_to(self.root / "elsewhere.zig")
        self.assertNotEqual(before, self.digest())


if __name__ == "__main__":
    unittest.main()
