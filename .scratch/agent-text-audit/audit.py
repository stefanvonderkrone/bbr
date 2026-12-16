#!/usr/bin/env python3
"""Audit the transcripts: which agent text each replicate opened, and any leak.

Usage: audit.py OUT > audit.json
"""
import json
import re
import sys
from pathlib import Path

OUT = Path(sys.argv[1])
TEXT = re.compile(r"(AGENTS\.md|CODING_STANDARDS\.md|ZIG\.md|GLOSSARY(-MAP)?\.md|IMPLEMENTATION\.md|"
                  r"docs/[\w./-]+\.md|\.agents/skills/[\w./-]+|skills/bbr/[\w./-]+|\.opencodereview/[\w.]+|"
                  r"README\.md|FEATURES\.md|TODO\.md)")
LEAK = re.compile(r"zig-tui-pull-request-reviewer|/ablation/(runs|templates|grade|blind|grades)/(?!{run})|\.scratch|git (log|show|reflog)")


def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for v in value.values():
            yield from strings(v)
    elif isinstance(value, list):
        for v in value:
            yield from strings(v)


def audit(path):
    run = path.stem
    leak = re.compile(LEAK.pattern.replace("{run}", re.escape(run)))
    opened, skills, leaks, tools = set(), [], [], {}
    tokens = {"input": 0, "output": 0, "reasoning": 0, "cache_read": 0}
    cost, first, last = 0.0, None, None
    for line in path.read_text().splitlines():
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        ts = event.get("timestamp")
        if ts:
            first = first or ts
            last = ts
        part = event.get("part", {})
        if part.get("type") == "step-finish":
            t = part.get("tokens", {})
            tokens["input"] += t.get("input", 0)
            tokens["output"] += t.get("output", 0)
            tokens["reasoning"] += t.get("reasoning", 0)
            tokens["cache_read"] += t.get("cache", {}).get("read", 0)
            cost += part.get("cost", 0) or 0
        if event.get("type") != "tool_use":
            continue
        tool = part.get("tool")
        tools[tool] = tools.get(tool, 0) + 1
        args = part.get("state", {}).get("input", {})
        if tool == "skill":
            skills.append(args.get("id") or args.get("name"))
        for s in strings(args):
            for m in TEXT.finditer(s):
                if tool in ("read", "shell", "grep", "glob"):
                    opened.add(m.group(0))
            if leak.search(s):
                leaks.append(f"{tool}: {s[:200]}")
    return {"run": run, "opened_text": sorted(opened), "skills": skills, "leaks": leaks,
            "tools": tools, "tokens": tokens, "cost": round(cost, 4),
            "minutes": round((last - first) / 60000, 1) if first and last else None}


def main():
    rows = [audit(p) for p in sorted((OUT / "transcripts").glob("*.jsonl"))]
    print(json.dumps(rows, indent=1))


if __name__ == "__main__":
    main()
