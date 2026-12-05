#!/usr/bin/env python3
"""Reject source tests outside the explicit import chain.

An unreferenced test can compile in its file but never run in the test gate.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files
from source_lines import test_blocks

ROOTS = ("src/root.zig", "src/main.zig")
IMPORT = re.compile(r'_\s*=\s*@import\s*\(\s*"([^"]+\.zig)"\s*\)')


def violations(root):
    raw = dict(zig_files(root, ("src",), literals=True))
    masked = dict(zig_files(root, ("src",), literals=False))
    graph = {}
    has_tests = set()
    for path, lines in masked.items():
        source = "\n".join(lines)
        spans = list(test_blocks(source))
        if spans:
            has_tests.add(path)
        # Literal masking changes columns, but keeps line numbers.
        original = "\n".join(raw[path])
        import_lines = {
            source.count("\n", 0, match.start())
            for match in re.finditer(r'_\s*=\s*@import\s*\(\s*""\s*\)', source)
        }
        selected = set()
        for start, end in spans:
            selected.update(range(source.count("\n", 0, start), source.count("\n", 0, end) + 1))
        imports = []
        for match in IMPORT.finditer(original):
            number = original.count("\n", 0, match.start())
            if number in selected and number in import_lines:
                imports.append((root / path.parent / match[1]).resolve().relative_to(root.resolve()))
        graph[path] = imports
    reached = set()
    pending = [Path(name) for name in ROOTS]
    while pending:
        path = pending.pop()
        if path in reached:
            continue
        reached.add(path)
        pending.extend(graph.get(path, ()))
    for path in sorted(has_tests - reached):
        yield (
            f"{path}: tests have no explicit import chain from src/root.zig or src/main.zig. "
            'Add test { _ = @import("relative/path.zig"); } in a reached file of the same module. '
            "A normal import does not satisfy this check. An unreachable test never runs in the test gate."
        )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    return bool(found)


if __name__ == "__main__":
    sys.exit(main())
