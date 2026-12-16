#!/usr/bin/env python3
"""Reject an `errdefer <name>.destroy();` that is still in scope where `<name>` goes to Presentation.

Presentation.init and Published.create consume a loaded Session also when they fail.
So a caller that keeps `errdefer session.destroy();` in scope across the hand-over
destroys the Session twice: once inside the failed init, or once in
`presentation.deinit()` when a later `try` fails, and again in its own errdefer.
A hand-over is a `.session = <name>` field, as in an InitialReview, or `<name>` as an
argument of `Published.create` or `Published.createInputs`. Published.createInputs owns
the Session from its first line and stores it with `published.session = session`,
which is an assignment and not a hand-over.

zig fmt indents each block one level deeper. So an errdefer is in scope from its line
up to the first later line that is indented less.
"""

from bisect import bisect_right
from pathlib import Path
import re
import sys

from source_lines import zig_files

ERRDEFER = re.compile(r"^(\s*)errdefer\s+([A-Za-z_]\w*)\s*\.\s*destroy\s*\(\s*\)\s*;")
CALL = re.compile(r"\bPublished\s*\.\s*create(?:Inputs)?\s*\(")
FIX = (
    "Presentation.init and Published.create consume the Session also when they fail, so a failure destroys it twice. "
    "End the errdefer scope before the hand-over: "
    "`const session = blk: { const s = ...; errdefer s.destroy(); ...; break :blk s; };`. "
    "Clean up after the hand-over with `errdefer presentation.deinit();`."
)


def indent(line):
    return len(line) - len(line.lstrip())


def scope(lines, index):
    """The lines after the errdefer on line `index` up to the end of its block, joined, and their 1-based numbers."""
    end = index + 1
    while end < len(lines) and (not lines[end].strip() or indent(lines[end]) >= indent(lines[index])):
        end += 1
    return "\n".join(lines[index + 1:end]), range(index + 2, end + 1)


def arguments(text, start):
    depth = 0
    for position in range(start, len(text)):
        depth += {"(": 1, ")": -1}.get(text[position], 0)
        if depth == 0:
            return text[start:position]
    return text[start:]


def hand_over(text, name):
    """The offset of the first hand-over of `name` in `text`, or None."""
    use = rf"{name}\b(?!\s*[.(\[])"
    field = re.search(rf"(?:^|[{{,(\s])\.session\s*=\s*{use}", text, re.MULTILINE)
    found = [field.start()] if field else []
    found += [call.start() for call in CALL.finditer(text) if re.search(rf"\b{use}", arguments(text, call.end() - 1))]
    return min(found, default=None)


def violations(root):
    for path, lines in zig_files(root, ("src",), literals=False):
        for index, line in enumerate(lines):
            match = ERRDEFER.match(line)
            if not match:
                continue
            text, numbers = scope(lines, index)
            position = hand_over(text, match[2])
            if position is None:
                continue
            starts = [0]
            for piece in text.split("\n")[:-1]:
                starts.append(starts[-1] + len(piece) + 1)
            line_number = numbers[bisect_right(starts, position) - 1]
            yield (
                f"{path}:{index + 1}: `errdefer {match[2]}.destroy();` is still in scope at line {line_number}, "
                f"where `{match[2]}` goes to Presentation. {FIX}"
            )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("No errdefer destroys a Session after Presentation takes it.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
