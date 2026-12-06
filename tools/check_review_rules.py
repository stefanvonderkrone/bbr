#!/usr/bin/env python3
"""Reject stale generated review rules without writing rule.json.

The review agent reads the JSON, so it must match the Python source of truth.
"""

import json
from pathlib import Path
import runpy
import sys


def violations(root):
    directory = root / ".opencodereview"
    rules = runpy.run_path(str(directory / "build_rules.py"))["rules"]
    expected = json.dumps(rules, indent=2, ensure_ascii=False) + "\n"
    target = directory / "rule.json"
    if not target.is_file() or target.read_text(encoding="utf-8") != expected:
        yield (
            ".opencodereview/rule.json: generated review rules are stale. "
            "Edit .opencodereview/build_rules.py, then run python3 .opencodereview/build_rules.py and commit both files. "
            "The review agent must read the rules that the generator defines."
        )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    return bool(found)


if __name__ == "__main__":
    sys.exit(main())
