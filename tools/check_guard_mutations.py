#!/usr/bin/env python3
"""Fail when a guard's tests still pass after the guard is removed.

Each mutation removes or weakens one guard in a scratch copy of the tree.
The named `zig build` step must then fail with a test failure.
Add an entry for each guard that a ticket adds.
Each worker reuses one scratch path under `.zig-cache/guard-mutations/`. The Zig cache keys the
C and C++ objects by source path, so a fixed path lets each mutation reuse them.
All scratch builds share the `.zig-cache` of the checkout. CI runs this tool in its own job.
Usage: check_guard_mutations.py [--only ID] [--jobs N]
"""

import argparse
from collections import namedtuple
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import time

Mutation = namedtuple("Mutation", "id file original mutated step")

HIGHLIGHTER = "src/highlight/tree_sitter_highlighter.zig"
PREDICATES = "src/highlight/query_predicates.zig"
MUTATIONS = [
    Mutation("m27-parent-range-clip", HIGHLIGHTER,
             "if (parent.ranges.len == 0) return",
             "if (true or parent.ranges.len == 0) return",
             "test-builtin-grammars"),
    Mutation("m27-capture-clip", HIGHLIGHTER,
             "if (layer.ranges.len == 0) {",
             "if (true or layer.ranges.len == 0) {",
             "test-builtin-grammars"),
    Mutation("m27-offset-utf8-boundary", HIGHLIGHTER,
             "if (start >= end or !predicate_mod.utf8Boundary(content, start) or !predicate_mod.utf8Boundary(content, end)) return;",
             "if (start >= end) return;",
             "test-builtin-grammars"),
    Mutation("m27-injection-depth", HIGHLIGHTER,
             "if (layer.depth == max_injection_depth) continue;",
             "if (layer.depth == max_injection_depth + 1) continue;",
             "test-builtin-grammars"),
    Mutation("m27-include-children", HIGHLIGHTER,
             "if (settings.include_children) return",
             "if (false and settings.include_children) return",
             "test-builtin-grammars"),
    Mutation("m27-combined", HIGHLIGHTER,
             "if (settings.combined) {",
             "if (false and settings.combined) {",
             "test-builtin-grammars"),
    Mutation("m27-lazy-reuse", HIGHLIGHTER,
             "if (slot.*) |*package| return package;",
             "if (false) return &slot.*.?;",
             "test-builtin-grammars"),
    Mutation("m27-lazy-init", HIGHLIGHTER,
             "return .{ .registry = registry, .packages = .{ .allocator = allocator, .io = io, .diagnostic = diagnostic_handle.withLeaf(null) } };",
             "var self: TreeSitterHighlighter = .{ .registry = registry, .packages = .{ .allocator = allocator, .io = io, .diagnostic = diagnostic_handle.withLeaf(null) } }; "
             "for (std.meta.tags(BuiltInGrammar)) |grammar| _ = self.packages.get(grammar) catch {}; return self;",
             "test-builtin-grammars"),
    Mutation("m27-predicate-negation", PREDICATES,
             "== predicate.negated) return false;",
             "== false) return false;",
             "test-builtin-grammars"),
    Mutation("m27-parent-only", PREDICATES,
             "if (operands.parent_only) return false;",
             "if (false and operands.parent_only) return false;",
             "test-builtin-grammars"),
]

# A fixed version keeps the build independent of Git, which the scratch copy lacks.
VERSION = {"SOURCE_DATE_EPOCH": "0", "BBR_VERSION_COMMIT": "0" * 40, "BBR_VERSION_SEQUENCE": "0", "BBR_VERSION_DIRTY": "1"}
SKIP = {".git", ".zig-cache", "zig-out"}


def scratch_copy(root, scratch, mutation):
    """Copies the top-level entry that holds the mutated file and links the rest."""
    shutil.rmtree(scratch, ignore_errors=True)
    scratch.mkdir(parents=True)
    copied = Path(mutation.file).parts[0] if mutation else None
    for entry in root.iterdir():
        if entry.name in SKIP:
            continue
        if entry.name == copied:
            shutil.copytree(entry, scratch / entry.name, symlinks=True)
        else:
            (scratch / entry.name).symlink_to(entry)
    if mutation:
        path = scratch / mutation.file
        path.write_text(path.read_text().replace(mutation.original, mutation.mutated))


def run_step(scratch, cache, step):
    env = {k: v for k, v in os.environ.items() if not k.startswith("BITBUCKET_")} | VERSION
    started = time.monotonic()
    result = subprocess.run(["zig", "build", step, "--cache-dir", str(cache)], cwd=scratch, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return result.returncode, result.stdout, time.monotonic() - started


def verdict(mutation, code, output):
    if mutation is None:
        return "passes" if code == 0 else "BROKEN"
    if code == 0:
        return "SURVIVED"
    # A compile error is not a caught mutation, because no test ran.
    return "BROKEN" if "compilation error" in output else "caught"


def snippet_problems(root, mutations):
    """`zig build test` runs this through tests/check_guard_mutations_test.py, so a stale entry fails before CI."""
    for mutation in mutations:
        count = (root / mutation.file).read_text(encoding="utf-8").count(mutation.original)
        if count != 1:
            yield (f"{mutation.id}: the original snippet matches {count} times in {mutation.file}, not once. "
                   "Update the entry in tools/check_guard_mutations.py.")


def main():
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Fail when a guard's tests still pass after the guard is removed.")
    parser.add_argument("--only", metavar="ID", help="run one mutation and its baseline")
    parser.add_argument("--jobs", type=int, default=2, help="concurrent zig builds (default 2). Each build uses all cores.")
    arguments = parser.parse_args()
    selected = MUTATIONS
    if arguments.only:
        selected = [m for m in MUTATIONS if m.id == arguments.only]
        if not selected:
            sys.exit(f"no mutation with id {arguments.only}. Known ids: {', '.join(m.id for m in MUTATIONS)}")
    problems = list(snippet_problems(root, selected))
    if problems:
        sys.exit("\n".join(problems))

    # The baseline proves each step passes unmutated, so a failure under a mutation comes from the mutation.
    runs = [(None, step) for step in sorted({m.step for m in selected})] + [(m, m.step) for m in selected]
    cache = root / ".zig-cache"
    slots = queue.Queue()
    for slot in range(max(1, arguments.jobs)):
        slots.put(cache / "guard-mutations" / str(slot))
    started = time.monotonic()

    def run(index):
        mutation, step = runs[index]
        scratch = slots.get()
        try:
            scratch_copy(root, scratch, mutation)
            return run_step(scratch, cache, step)
        finally:
            slots.put(scratch)

    with ThreadPoolExecutor(max_workers=slots.qsize()) as pool:
        for (mutation, step), (code, output, seconds) in zip(runs, pool.map(run, range(len(runs)))):
            name = mutation.id if mutation else f"baseline {step}"
            result = verdict(mutation, code, output)
            print(f"{result:<9} {name} ({seconds:.1f}s)", flush=True)
            if result == "SURVIVED":
                print(f"  `zig build {step}` passes without the guard in {mutation.file}. Add a test that fails without it.")
            elif result == "BROKEN":
                print(f"  `zig build {step}` does not reach the tests. Fix the entry or the tree:\n{output[-3000:]}")
            if result in ("SURVIVED", "BROKEN"):
                problems.append(name)
    print(f"total {time.monotonic() - started:.1f}s")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
