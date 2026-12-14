"""The guard mutation table stays in step with the source."""

from concurrent.futures import ThreadPoolExecutor
import contextlib
import importlib.util
import os
import signal
import subprocess
from pathlib import Path
import sys
import tempfile
import textwrap
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
SCRIPT = ROOT / "tools/check_guard_mutations.py"
spec = importlib.util.spec_from_file_location("check_guard_mutations", SCRIPT)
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


class GuardMutationShardsTest(unittest.TestCase):
    def test_every_entry_lands_in_exactly_one_shard(self):
        for count in range(1, 9):
            shards = [checker.shard(checker.MUTATIONS, index, count) for index in range(1, count + 1)]
            ids = [m.id for shard in shards for m in shard]
            self.assertEqual(sorted(ids), sorted(m.id for m in checker.MUTATIONS), f"{count} shards")
            self.assertTrue(all(shards), f"{count} shards leave a shard empty")

    def test_a_shard_outside_the_count_is_refused(self):
        for value in ["0/3", "4/3", "1/0", "3", "a/b"]:
            run = subprocess.run([sys.executable, str(SCRIPT), "--shard", value], capture_output=True, text=True)
            self.assertEqual(run.returncode, 2, value)
            self.assertIn(f"--shard: want I/N with 1 <= I <= N, not {value!r}", run.stderr, value)
            self.assertNotIn("passes", run.stdout, value)


class GuardMutationSlotsTest(unittest.TestCase):
    def test_a_second_run_gets_other_scratch_slots(self):
        with tempfile.TemporaryDirectory() as temp, contextlib.ExitStack() as first, contextlib.ExitStack() as second:
            held = list(checker.claim_slots(Path(temp), 2, first))
            other = list(checker.claim_slots(Path(temp), 2, second))
        self.assertEqual([path.name for path in held], ["0", "1"])
        self.assertEqual([path.name for path in other], ["2", "3"])


class GuardMutationBuildsTest(unittest.TestCase):
    """A build that is stopped must not leave a child that writes into a reused slot."""

    def start_build_with_a_child(self, builds, temp):
        # A relative name, because a temporary path can hold a space. The build runs in `temp`.
        pid_file = Path(temp, "child.pid")
        script = "sleep 60 & echo $! > child.pid; wait"
        return pid_file, lambda: builds.run(["sh", "-c", script], temp, dict(os.environ))

    def wait_for(self, pid_file):
        deadline = time.monotonic() + 10
        while not pid_file.exists() or not pid_file.read_text().strip():
            if time.monotonic() > deadline:
                self.fail(f"{pid_file} never appeared")
            time.sleep(0.05)

    def assert_gone(self, pid_file):
        pid = int(pid_file.read_text())
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(0.05)
        self.fail(f"child {pid} still runs")

    def test_a_timeout_stops_the_build_and_its_children(self):
        with tempfile.TemporaryDirectory() as temp:
            pid_file, build = self.start_build_with_a_child(checker.Builds(timeout=1), temp)
            code, output = build()
            self.assertIsNone(code)
            self.assertIn("timed out after 1 s", output)
            self.assertEqual(checker.verdict(checker.MUTATIONS[0], code, output), "BROKEN")
            self.assert_gone(pid_file)

    def test_stop_all_stops_a_running_build_and_refuses_new_ones(self):
        builds = checker.Builds()
        with tempfile.TemporaryDirectory() as temp:
            pid_file, build = self.start_build_with_a_child(builds, temp)
            with ThreadPoolExecutor(max_workers=1) as pool:
                running = pool.submit(build)
                self.wait_for(pid_file)
                builds.stop_all()
                code, _ = running.result(timeout=10)
            self.assertNotEqual(code, 0)
            self.assert_gone(pid_file)
            self.assertEqual(builds.run(["true"], temp, dict(os.environ)), (None, "stopped before the start"))


    def test_sigterm_stops_the_running_builds_before_the_tool_exits(self):
        """An outer timeout sends SIGTERM to the tool, not to the builds in their own sessions."""
        with tempfile.TemporaryDirectory() as temp:
            pid_file = Path(temp, "child.pid")
            driver = textwrap.dedent(f"""
                import importlib.util, os, queue, sys
                from pathlib import Path
                spec = importlib.util.spec_from_file_location("checker", {str(SCRIPT)!r})
                checker = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(checker)
                temp = Path({temp!r})
                checker.scratch_copy = lambda root, scratch, mutation: None
                checker.run_step = lambda builds, scratch, cache, step: (
                    *builds.run(["sh", "-c", "sleep 60 & echo $! > child.pid; wait"], temp, dict(os.environ)), 0.0)
                checker.stop_on_sigterm()
                slots = queue.Queue()
                slots.put(temp)
                checker.report([(None, "step")], slots, temp, temp, [])
            """)
            tool = subprocess.Popen([sys.executable, "-c", driver])
            try:
                self.wait_for(pid_file)
                tool.send_signal(signal.SIGTERM)
                self.assertNotEqual(tool.wait(timeout=10), 0)
            finally:
                tool.kill()
            self.assert_gone(pid_file)


if __name__ == "__main__":
    unittest.main()
