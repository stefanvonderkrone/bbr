#!/usr/bin/env python3
"""Fail when a struct field outside a Frame owner holds a `Nav`.

A `Nav` holds visual row numbers, and a row number is valid only in the
Presentation Frame where it was taken. State that outlives a Frame stores a
`frame.NavigationAnchor`, which holds the rows by identity, and resolves it
against the Frame that reads it. Only the containers in `FRAME_OWNERS` hold a
`Nav` beside the rows of its own Frame. Test blocks and `*_test.zig` files
are not production state.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files
from source_lines import line_facts

SOURCES = (Path("src"),)
FRAME_OWNERS = {
    # The Frame itself: `navigation` beside `visual_rows`.
    (Path("src/tui/frame.zig"), "Projection"),
    # The published Frame: `navigation` beside `visual_rows`, replaced together at each admission.
    (Path("src/tui/presentation.zig"), "Published"),
    # A value snapshot of one Frame: `navigation` beside `buffer` and `frame`.
    (Path("src/tui/presentation.zig"), "ReviewProjection"),
}
NAV = re.compile(r"\bNav\b")
FIX = (
    "A Nav holds row numbers of one Frame. Store a frame.NavigationAnchor "
    "(NavigationAnchor.capture) and resolve it against the Frame that reads it."
)


def violations(root):
    for relative, lines in zig_files(root, SOURCES, literals=False):
        if relative.name.endswith("_test.zig"):
            continue
        facts = line_facts(lines)
        reported = []
        functions = facts.select("function")
        for node in sorted(facts.select("field"), key=lambda n: n["span"]["start"]):
            field = node["field"]
            if node["in_test"] or field["callback"] or "type" not in field:
                continue
            if any(start <= node["span"]["start"] < end for start, end in reported):
                continue
            ty = facts.ref(field["type"])
            text = facts.text(ty)
            # A multiline container reports its fields. An inline stored type reports once at its owner.
            if "container" in ty and "\n" in text:
                continue
            start = ty["span"]["start"]
            characters = list(text)
            for function in functions:
                span = function["span"]
                if start <= span["start"] and span["end"] <= ty["span"]["end"]:
                    characters[span["start"] - start:span["end"] - start] = " " * (span["end"] - span["start"])
            text = "".join(characters)
            if NAV.search(text):
                container = node.get("owner_container", f"the file struct of {relative.name}")
                if (relative, container) not in FRAME_OWNERS:
                    yield f"{relative}:{node['span']['line']}: the field `{field['name']}` of `{container}` holds a `Nav`. {FIX}"
                reported.append((node["span"]["start"], node["span"]["end"]))


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("Only a Frame owner holds a Nav field.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
