#!/usr/bin/env python3
"""Prepare a blinded judge directory for each task.

Usage: judge_prep.py OUT
Writes OUT/judge/<task>/{TASK.md,base/src,diffs/D<n>.diff} and OUT/judge_key.json (kept outside).
"""
import json
import random
import re
import shutil
import sys
from pathlib import Path

OUT = Path(sys.argv[1])
key = {}
for task in ("T1", "T2"):
    d = OUT / "judge" / task
    if d.exists():
        shutil.rmtree(d)
    (d / "diffs").mkdir(parents=True)
    shutil.copytree(OUT / "templates" / f"{task}-A" / "src", d / "base" / "src")
    grades = [json.loads(p.read_text()) for p in sorted((OUT / "grades").glob(f"{task}-[ABC]-*.json"))]
    random.Random(f"judge-{task}").shuffle(grades)
    for n, g in enumerate(grades, 1):
        diff = (OUT / "blind" / f"{g['token']}.diff").read_text()
        diff = re.sub(r"^index [0-9a-f]+\.\.[0-9a-f]+.*\n", "", diff, flags=re.M)
        (d / "diffs" / f"D{n:02}.diff").write_text(diff)
        key[f"{task}/D{n:02}"] = g["run"]
    prompt = (OUT / "prompts" / f"{task}.txt").read_text()
    (d / "TASK.md").write_text(
        "# Task given to each candidate\n\n" + prompt +
        "\n# Your job\n\nEach file in `diffs/` is one candidate's change to `base/src`. "
        "Read the base code around each change. Score each candidate 0 to 3:\n\n"
        "- 3: correct fix at the right place, no behavior change outside the task, a test that would fail without the fix, fits the surrounding code.\n"
        "- 2: correct but with a scope or fit problem (extra behavior change, weak or redundant test, awkward structure).\n"
        "- 1: partly correct, or the test does not pin the behavior.\n"
        "- 0: wrong or no fix.\n\n"
        "Do not run builds. Judge only from the code. Write `scores.json` as {\"D01\": {\"score\": n, \"reason\": \"...\"}, ...} with every diff, then reply done.\n")
(OUT / "judge_key.json").write_text(json.dumps(key, indent=1))
