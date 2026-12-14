#!/usr/bin/env python3
"""Keep border corners, junctions, thumbs, and the Scroll Marks ◆ and ━ in the shared View painter.

One painter joins borders and draws scroll bars from the layout tree, so hit
testing and paint use the same geometry instead of separate hand-written glyphs.
The Scroll Marks ✎, ●, and ✓ also mark Drafts, Threads, and tallies in other
text, so the check cannot reject them.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files
from source_lines import production

PAINTERS = (Path("src/tui/render.zig"), Path("src/tui/app.zig"))
GLYPHS = re.compile("[\u250c-\u254b\u2552-\u2570\u2503\u25c6\u2501]")
FIX = (
    "Declare a border, a rule, or a Title on a View in src/tui/layouts.zig and paint it with view_paint.paint. "
    "To join a content row into a border, call view_paint.join. "
    "To show a thumb, declare view.Scrollbar. To show a Scroll Mark, call view_paint.drawMarkColumn. "
    "Shared geometry keeps paint and hit testing together."
)


def violations(root):
    for relative, lines in zig_files(root, PAINTERS, literals=True):
        for number, line in production(lines):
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
    print("Only src/tui/view_paint.zig paints border corners, junctions, thumbs, and the Scroll Marks ◆ and ━.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
