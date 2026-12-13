#!/usr/bin/env python3
"""Reject source tests outside the explicit import chain.

An unreferenced test can compile in its file but never run in the test gate.
"""

from pathlib import Path
import sys

from source_lines import zig_files
from source_lines import line_facts

# The GrammarLibrary loader is the root of its own test artifact, `test-grammar-library-loader`,
# because only that artifact gets the path of the fixture GrammarLibrary.
ROOTS = ("src/root.zig", "src/main.zig", "src/highlight/grammar_libraries_test.zig")


def violations(root):
    graph = {}
    has_tests = set()
    for path, lines in zig_files(root, ("src",), literals=True):
        facts = line_facts(lines)
        if facts.tests:
            has_tests.add(path)
        imports = []
        for node in facts.select(tag="assign"):
            if not node["in_test"] or facts.text(facts.ref(node["lhs"])).strip() != "_":
                continue
            rhs = facts.ref(node["rhs"])
            if rhs.get("builtin") != "@import" or len(rhs["args"]) != 1:
                continue
            argument = facts.ref(rhs["args"][0])
            if argument["tag"] != "string_literal":
                continue
            imported = facts.text(argument)[1:-1]
            if imported.endswith(".zig"):
                imports.append((root / path.parent / imported).resolve().relative_to(root.resolve()))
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
            f"{path}: tests have no explicit import chain from {', '.join(ROOTS)}. "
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
