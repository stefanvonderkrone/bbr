#!/usr/bin/env python3
"""Reject local tracker paths in build and test dependencies.

A fresh checkout has no local tracker. Tools and tests keep their inputs in
tracked paths. This check scans path literals, not computed paths. The tracker
validator must read the local tracker. Its fixtures and the verification
control fixtures create temporary tracker files, so they are exempt.
"""

import ast
from pathlib import Path
import re
import sys

from source_lines import zig_files

EXEMPT = {
    "tools/check_agent_docs.py": "validates the optional local tracker",
    "tests/check_agent_docs_test.py": "creates temporary tracker fixtures",
    "tests/verify_bbr_control_test.py": "reads only control records it creates in a temporary root",
}
SCRATCH_PATH = re.compile(r"(?:^|/)\.scratch(?:/|$)")


def python_paths(path):
    tree = ast.parse(path.read_text(encoding="utf-8"))
    # Review exclusion globs describe skipped paths, not dependency inputs.
    exclusions = {
        id(item)
        for node in ast.walk(tree) if isinstance(node, ast.Dict)
        for key, value in zip(node.keys, node.values)
        if isinstance(key, ast.Constant) and key.value == "exclude"
        for item in (value.elts if isinstance(value, (ast.List, ast.Tuple, ast.Set)) else [value])
        if isinstance(item, ast.Constant) and isinstance(item.value, str)
        and any(char in item.value for char in "*?[")
    }
    for node in ast.walk(tree):
        if isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in exclusions:
            yield node.lineno, node.value


def violations(root):
    paths = [*root.glob("tools/**/*.py"), *root.glob("tests/**/*.py")]
    for path in sorted(paths):
        relative = path.relative_to(root).as_posix()
        if relative in EXEMPT:
            continue
        for number, value in python_paths(path):
            if SCRATCH_PATH.search(value):
                yield message(relative, number)
    for path, lines in zig_files(root, ("build.zig",), literals=True):
        for number, line in enumerate(lines, 1):
            if any(SCRATCH_PATH.search(value) for value in re.findall(r'"([^"]*)"', line)):
                yield message(path, number)


def message(path, number):
    return (
        f"{path}:{number}: local tracker path in a build or test input. "
        "A fresh checkout has no local tracker. Move the input into tools/ or tests/ and update its reader."
    )


if __name__ == "__main__":
    failures = list(violations(Path(__file__).resolve().parents[1]))
    for failure in failures:
        print(failure, file=sys.stderr)
    sys.exit(bool(failures))
