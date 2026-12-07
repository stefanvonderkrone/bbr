#!/usr/bin/env python3
"""List the agent-facing text files of the repo with their size and section counts.

Usage: python3 .scratch/agent-text-audit/inventory.py [ROOT] > inventory.tsv
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()

GROUPS = [
    ("root-instructions", re.compile(r"^(AGENTS|CLAUDE)\.md$")),
    ("agent-guides", re.compile(r"^docs/agents/")),
    ("checked-rules", re.compile(r"^docs/rules/")),
    ("standards", re.compile(r"^CODING_STANDARDS\.md$")),
    ("language-notes", re.compile(r"^ZIG\.md$")),
    ("glossary", re.compile(r"(^|/)GLOSSARY(-MAP)?\.md$")),
    ("navigation", re.compile(r"^docs/code-navigation\.md$|/IMPLEMENTATION\.md$")),
    ("adr", re.compile(r"^docs/adr/")),
    ("operations-docs", re.compile(r"^docs/[^/]+\.md$")),
    ("repo-skill", re.compile(r"^(\.agents/skills/(verify-bbr|zig|code-review|open-code-review-delegate)|skills/)")),
    ("vendored-skill", re.compile(r"^\.agents/skills/")),
    ("review-rules", re.compile(r"^\.opencodereview/")),
    ("product-docs", re.compile(r"^(README|FEATURES|TODO)\.md$")),
]


def tracked():
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files"], capture_output=True, text=True, check=True).stdout
    for line in out.splitlines():
        if line.startswith((".scratch/", "vendors/", "zig-pkg/", "src/tui/emoji-fixture/")):
            continue
        if line.endswith((".md", ".mdc")) or line == ".opencodereview/rule.json":
            yield line


def group(path):
    for name, pattern in GROUPS:
        if pattern.search(path):
            return name
    return None


def main():
    print("group\tpath\tbytes\tsections\tenforcement_paragraphs\tno_check_notes")
    totals = {}
    for path in sorted(tracked()):
        name = group(path)
        if name is None:
            continue
        text = (ROOT / path).read_text(errors="replace")
        size = len(text.encode())
        sections = len(re.findall(r"^#{2,3} ", text, re.M))
        enforced = len(re.findall(r"^Enforcement:", text, re.M))
        unchecked = len(re.findall(r"^No check:", text, re.M))
        totals.setdefault(name, [0, 0])
        totals[name][0] += 1
        totals[name][1] += size
        print(f"{name}\t{path}\t{size}\t{sections}\t{enforced}\t{unchecked}")
    print()
    print("group\tfiles\tbytes")
    for name, (files, size) in sorted(totals.items(), key=lambda kv: -kv[1][1]):
        print(f"{name}\t{files}\t{size}")


if __name__ == "__main__":
    main()
