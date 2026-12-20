"""The guard mutation table stays in step with the source."""

from concurrent.futures import ThreadPoolExecutor
import contextlib
import importlib.util
import io
import os
import queue
import re
import signal
import subprocess
from pathlib import Path
import sys
import tempfile
import textwrap
import time
import unittest
import unittest.mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
SCRIPT = ROOT / "tools/check_guard_mutations.py"
spec = importlib.util.spec_from_file_location("check_guard_mutations", SCRIPT)
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


def fake_entry(name):
    return checker.Mutation(name, "a.zig", "", "", "grammars", 1)


class FakeBuilds:
    """Builds that take a set time on a fake clock and stop at the time limit like `Builds.run`."""

    def __init__(self, runs, copy_seconds=0.0):
        self.runs = runs
        self.copy_seconds = copy_seconds
        self.now = 0.0
        self.mutation = None

    def monotonic(self):
        return self.now

    def scratch_copy(self, root, scratch, mutation):
        self.now += self.copy_seconds
        self.mutation = mutation

    def run_step(self, builds, scratch, cache, step, timeout):
        seconds, code = self.runs[self.mutation.id if self.mutation else None]
        if seconds > timeout:
            self.now += timeout
            return checker.TIMED_OUT, f"timed out after {timeout} s", timeout
        self.now += seconds
        return code, "", seconds

    def report(self, runs, **options):
        slots = queue.Queue()
        slots.put(Path("slot"))
        problems = []
        out = io.StringIO()
        with unittest.mock.patch.multiple(checker, scratch_copy=self.scratch_copy, run_step=self.run_step), \
                unittest.mock.patch.object(checker, "time", self), contextlib.redirect_stdout(out):
            checker.report(runs, slots, Path("root"), Path("cache"), problems, **options)
        return out.getvalue(), problems


class GuardMutationSnippetsTest(unittest.TestCase):
    def test_every_snippet_matches_once_in_the_source(self):
        self.assertEqual(list(checker.snippet_problems(ROOT, checker.MUTATIONS)), [])

    def test_a_changed_guard_names_its_entry(self):
        with tempfile.TemporaryDirectory() as temp:
            Path(temp, "a.zig").write_text("if (ready) return;\n", encoding="utf-8")
            mutation = checker.Mutation("demo", "a.zig", "if (done) return;", "", "test", 1)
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

    def test_the_slowest_entry_gets_a_shard_of_its_own(self):
        entries = [checker.Mutation(name, "a.zig", "", "", "step", seconds)
                   for name, seconds in [("quick-1", 10), ("quick-2", 10), ("quick-3", 10), ("slow", 30)]]
        with unittest.mock.patch.dict(checker.BASELINE_SECONDS, {"step": 0}):
            shards = [[m.id for m in checker.shard(entries, index, 2)] for index in (1, 2)]
        self.assertEqual(shards, [["slow"], ["quick-1", "quick-2", "quick-3"]])

    def test_every_step_has_a_baseline_time(self):
        self.assertEqual({m.step for m in checker.MUTATIONS} - set(checker.BASELINE_SECONDS), set(),
                         "add the step to BASELINE_SECONDS in tools/check_guard_mutations.py")

    def test_every_ci_shard_ends_inside_the_run_budget_on_a_slow_runner(self):
        """Shard 7/8 ran out of the 1700 s budget on slow runners in PRs 89, 91 and 93. On the CI runs of
        the shard split by count, a shard took up to 2.29 times its `shard_seconds` divided by the jobs."""
        workflow = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        count = len(re.search(r"shard: \[([\d, ]+)\]", workflow).group(1).split(","))
        jobs, budget = map(int, re.search(r"--jobs (\d+) --budget (\d+)", workflow).groups())
        for index in range(1, count + 1):
            slow_runner = 2.3 * checker.shard_seconds(checker.shard(checker.MUTATIONS, index, count)) / jobs
            self.assertLess(slow_runner, budget, f"shard {index}/{count} needs about {slow_runner:.0f} s on a slow runner. "
                            "Add a shard in .github/workflows/ci.yml.")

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

    def start_build_with_a_child(self, builds, temp, timeout=60):
        # A relative name, because a temporary path can hold a space. The build runs in `temp`.
        pid_file = Path(temp, "child.pid")
        script = "sleep 60 & echo $! > child.pid; wait"
        return pid_file, lambda: builds.run(["sh", "-c", script], temp, dict(os.environ), timeout)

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
            pid_file, build = self.start_build_with_a_child(checker.Builds(), temp, timeout=1)
            code, output = build()
            self.assertIs(code, checker.TIMED_OUT)
            self.assertIn("timed out after 1 s", output)
            self.assertEqual(checker.verdict(checker.MUTATIONS[0], code, output), "TIMEOUT")
            self.assertEqual(checker.verdict(None, code, output), "TIMEOUT")
            self.assert_gone(pid_file)

    def test_a_hung_entry_fails_the_run_with_its_id_and_the_next_entry_still_runs(self):
        """A test that waits without a deadline hangs its build. The shard must still end, and
        name the entry, well before the CI job limit."""
        hung = checker.Mutation("hung-entry", "a.zig", "", "", "hang", 1)
        quick = checker.Mutation("quick-entry", "a.zig", "", "", "fail", 1)
        commands = {"base": "exit 0", "hang": "sleep 60", "fail": "exit 1"}
        timeouts = {}

        with tempfile.TemporaryDirectory() as temp:
            def run_step(builds, scratch, cache, step, timeout):
                timeouts[step] = timeout
                started = time.monotonic()
                return *builds.run(["sh", "-c", commands[step]], temp, dict(os.environ), timeout), time.monotonic() - started

            slots = queue.Queue()
            slots.put(Path(temp))
            problems = []
            out = io.StringIO()
            started = time.monotonic()
            with unittest.mock.patch.multiple(checker, scratch_copy=lambda root, scratch, mutation: None, run_step=run_step,
                                              ENTRY_TIMEOUT=1, BASELINE_TIMEOUT=5), contextlib.redirect_stdout(out):
                checker.report([(None, "base"), (hung, "hang"), (quick, "fail")], slots, Path(temp), Path(temp), problems)
        self.assertLess(time.monotonic() - started, 30)
        self.assertEqual(timeouts, {"base": 5, "hang": 1, "fail": 1})
        self.assertEqual(problems, ["hung-entry"])
        self.assertIn("TIMEOUT   hung-entry", out.getvalue())
        self.assertIn("did not end within 1 s", out.getvalue())
        self.assertIn("caught    quick-entry", out.getvalue())

    def test_a_slow_runner_gives_its_entries_more_time_and_still_names_a_hang(self):
        """PR 85 run 49524998152: the baseline took 341.9 s, and m27-lazy-init, about 2.1 times its baseline, hit 600 s."""
        builds = FakeBuilds({None: (341.9, 0), "slow-entry": (730.0, 1), "hung-entry": (float("inf"), 1)})
        # The entry comes first, so only a run that waits for the baseline gives it the longer limit.
        out, problems = builds.report([(fake_entry("slow-entry"), "grammars"), (None, "grammars"), (fake_entry("hung-entry"), "grammars")])
        self.assertIn("caught    slow-entry (730.0s)", out)
        self.assertIn("TIMEOUT   hung-entry", out)
        self.assertIn("did not end within 1026 s. A test waits without a deadline", out)
        self.assertEqual(problems, ["hung-entry"])

    def test_a_hang_that_meets_the_run_budget_names_every_entry_that_did_not_end(self):
        builds = FakeBuilds({None: (500.0, 0), "hung-entry": (float("inf"), 1), "quick-entry": (100.0, 1)})
        out, problems = builds.report([(None, "grammars"), (fake_entry("hung-entry"), "grammars"), (fake_entry("quick-entry"), "grammars")],
                                      budget=1700)
        self.assertIn("TIMEOUT   hung-entry (1200.0s)", out)
        self.assertIn("did not end, because the run budget of 1700 s ran out", out)
        self.assertIn("the build did not start", out)
        self.assertIn("TIMEOUT   quick-entry (0.0s)", out)
        self.assertEqual(problems, ["hung-entry", "quick-entry"])

    def test_no_build_runs_past_the_run_budget_when_the_scratch_copy_is_slow(self):
        builds = FakeBuilds({None: (800.0, 0), "quick-entry": (350.0, 1), "late-entry": (10.0, 1)}, copy_seconds=300.0)
        out, problems = builds.report([(None, "grammars"), (fake_entry("quick-entry"), "grammars"), (fake_entry("late-entry"), "grammars")],
                                      budget=1700)
        self.assertIn("TIMEOUT   quick-entry (300.0s)", out)
        self.assertIn("did not end, because the run budget of 1700 s ran out", out)
        self.assertEqual(problems, ["quick-entry", "late-entry"])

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
            self.assertEqual(builds.run(["true"], temp, dict(os.environ), 60), (None, "stopped before the start"))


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
                checker.run_step = lambda builds, scratch, cache, step, timeout: (
                    *builds.run(["sh", "-c", "sleep 60 & echo $! > child.pid; wait"], temp, dict(os.environ), timeout), 0.0)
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
