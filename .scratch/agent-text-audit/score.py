#!/usr/bin/env python3
"""Combine the grades, the judge scores, and the transcript audit into the scorecard.

Usage: score.py OUT
"""
import json
import statistics
import sys
from pathlib import Path

OUT = Path(sys.argv[1])
key = json.loads((OUT / "judge_key.json").read_text())
audit = {r["run"]: r for r in json.loads((OUT / "audit.json").read_text())}
judge = {}
for task in ("T1", "T2"):
    for p in (1, 2):
        scores = json.loads((OUT / "judge" / f"{task}-p{p}" / "scores.json").read_text())
        for d, v in scores.items():
            judge.setdefault(key[f"{task}/{d}"], []).append(v["score"])

rows = []
for path in sorted((OUT / "grades").glob("T?-[ABC]-?.json")):
    g = json.loads(path.read_text())
    hidden = 4 * g["hidden_pass"] / g["hidden_total"] if g["hidden_total"] else 0
    j = statistics.mean(judge[g["run"]])
    score = hidden + 2 * g["test_ok"] + g["fmt_ok"] + j
    a = audit[g["run"]]
    rows.append({"run": g["run"], "cond": g["cond"], "task": g["task"], "hidden": round(hidden, 2),
                 "test": g["test_ok"], "fmt": g["fmt_ok"], "judge": judge[g["run"]], "score": round(score, 2),
                 "minutes": a["minutes"], "input_k": a["tokens"]["input"] // 1000,
                 "cache_k": a["tokens"]["cache_read"] // 1000, "output_k": a["tokens"]["output"] // 1000,
                 "text_opened": len(a["opened_text"])})

print("| run | hidden | test | fmt | judge (2 passes) | score | minutes | input k | cache k | text files opened |")
print("|---|---|---|---|---|---|---|---|---|---|")
for r in rows:
    print(f"| {r['run']} | {r['hidden']} | {r['test']} | {r['fmt']} | {r['judge']} | {r['score']} | {r['minutes']} | {r['input_k']} | {r['cache_k']} | {r['text_opened']} |")
print()
print("| condition | median score | mean score | median minutes | median cache k |")
print("|---|---|---|---|---|")
med = {}
for c in "ABC":
    rs = [r for r in rows if r["cond"] == c]
    med[c] = statistics.median(r["score"] for r in rs)
    print(f"| {c} | {med[c]} | {round(statistics.mean(r['score'] for r in rs), 2)} | "
          f"{statistics.median(r['minutes'] for r in rs)} | {statistics.median(r['cache_k'] for r in rs)} |")
print()
for c in "ABC":
    rs = [r["score"] - statistics.mean(r["judge"]) for r in rows if r["cond"] == c]
    print(f"Judge-free median {c}: {statistics.median(rs)} of 7")
print()
print(f"Rule 1, keep A-only text: med(A) {med['A']} >= med(B) + 2 = {med['B'] + 2}: {med['A'] >= med['B'] + 2}")
print(f"Rule 2, keep B-only text: med(B) {med['B']} >= med(C) + 2 = {med['C'] + 2}: {med['B'] >= med['C'] + 2}")
