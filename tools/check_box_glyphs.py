#!/usr/bin/env python3
"""Keep border corners and junctions in the shared View painter.

One painter joins borders from the layout tree, so hit testing and paint
use the same geometry instead of separate hand-written borders.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files

PAINTERS = (Path("src/tui/render.zig"), Path("src/tui/app.zig"))
GLYPHS = re.compile("[\u250c-\u254b\u2552-\u2570]")
TEST_START = re.compile(r"^test\b.*\{\s*$")
FIX = (
    "Declare a border, a rule, or a Title on a View in src/tui/layouts.zig and paint it with view_paint.paint. "
    "To join a content row into a border, call view_paint.join. Shared geometry keeps paint and hit testing together."
)


def violations(root):
    for relative, lines in zig_files(root, PAINTERS, literals=True):
        in_test = False
        for number, line in enumerate(lines, 1):
            if in_test:
                in_test = line != "}"
                continue
            if TEST_START.match(line):
                in_test = True
                continue
            match = GLYPHS.search(line)
            if match:
                yield f"{relative}:{number}: writes the box glyph {match.group()}. {FIX}"


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("Only src/tui/view_paint.zig paints border corners and junctions.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
