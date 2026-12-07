#!/usr/bin/env python3
"""Fail when code uses the action error fields of Presentation outside their helpers.

A shown action error records the path that set it. A completion of background
work clears only an error of its own path, and a user action clears any error.
`showErrorFor` and `clearError` apply that rule, and `finishEvent` shows the
failure of a maintenance step when its event ends without a message. A raw
write of `action_error` would skip those rules. All of them read the origin
from `event_origin`. `dispatch` sets it from its input, and `withErrorOrigin`
sets it for one piece of work, so a raw write of `event_origin` would give an
error the wrong origin.

Code outside the test blocks reads `action_error` only in its writers,
`clearErrorExcept`, and `projection`. A read in other code decides whether a
message shows, and that decision belongs to `finishEvent`. The same code uses
`maintenance_failures` only in `settleMaintenance`, `showMaintenanceError`, and
`finishEvent`, so each failed step goes through `failMaintenance` or
`showMaintenanceError` and only a later run of the same step recovers it. Both
rules read every function outside the top-level test blocks, and only a
method of Presentation counts as a helper. Outside the Presentation body, a
read through `projection().action_error` passes.

A `withErrorOrigin` call in Presentation names its origin as an enum literal.
A copied origin, such as the origin of a saved error that the code shows
again, can drop a field of the copy without a compile error.

Each rule reads the code text joined across lines, so a line break inside an
access does not hide it. A struct literal field such as `.action_error = ...`
is not an access of the Presentation field.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files
from source_lines import line_facts, production, production_code

SOURCES = (Path("src/tui/presentation.zig"),)
# A member access: an expression, then `.`, then the field name.
ACCESS = r"[\w)\]*?]\s*\.\s*(?P<name>{field})\b"
# Outside the Presentation body, a test helper or a benchmark reads the shown
# error through `projection()`. Inside the body, that read is a hand-kept message.
PROJECTION_READ = r"(?<!projection\()"


def listed(names):
    """The names as an English list, such as `a, b, and c`."""
    if len(names) < 3:
        return " and ".join(names)
    return f"{', '.join(names[:-1])}, and {names[-1]}"


def helper_start(helpers):
    return re.compile(rf"^\s*(?:pub\s+)?fn\s+(?:{'|'.join(helpers)})\(")


# Writes anywhere in the file, the tests included.
WRITES = tuple(
    (
        field,
        helper_start(helpers),
        re.compile(ACCESS.format(field=field) + r"\s*=(?!=)"),
        f"writes {field} outside {listed(helpers)}. {fix}",
    )
    for field, helpers, fix in (
        (
            "action_error",
            ("showErrorFor", "clearError", "finishEvent"),
            "Call showError(err), showErrorFor(err, key), or clearError() instead. All take the origin of the event that runs.",
        ),
        (
            "event_origin",
            ("dispatch", "withErrorOrigin"),
            "Run the work through withErrorOrigin(origin, work, args) instead. It restores the origin of the event.",
        ),
    )
)
# Every access outside the test blocks.
ACCESSES = tuple(
    (
        field,
        helper_start(helpers),
        re.compile(ACCESS.format(field=field)),
        f"{verb} {field} outside {listed(helpers)}. {fix}",
    )
    for field, verb, helpers, fix in (
        (
            "action_error",
            "reads",
            ("showErrorFor", "clearError", "clearErrorExcept", "finishEvent", "projection"),
            "To report a failed maintenance step, call failMaintenance(step, operation, err, source) or "
            "showMaintenanceError(step, err). finishEvent shows it when the event ends without a message.",
        ),
        (
            "maintenance_failures",
            "uses",
            ("settleMaintenance", "showMaintenanceError", "finishEvent"),
            "Call failMaintenance(step, operation, err, source) for a failure, or "
            "settleMaintenance(step, operation, outcome, source) when a later run of the step can recover it.",
        ),
    )
)


PRESENTATION = re.compile(r"^pub const Presentation = struct \{")
ORIGIN_CALL = re.compile(r"(?<!fn )withErrorOrigin\((?!\s*\.[A-Za-z_]\w*\s*,)")
ORIGIN_MESSAGE = (
    "passes a withErrorOrigin origin that is not an enum literal. Name the path, such as "
    "withErrorOrigin(.review_search, work, args). To keep a shown error after a failure, "
    "call failMaintenance instead of showing a saved copy again."
)
MISSING_MESSAGE = (
    "has no line `pub const Presentation = struct {`, so the withErrorOrigin check reads nothing. "
    "Update PRESENTATION in tools/check_action_errors.py to the new name of the struct."
)


def presentation_span(lines):
    """The first and the last line index of the Presentation struct body."""
    for start, line in enumerate(lines):
        if PRESENTATION.match(line):
            for node in line_facts(lines).select("container"):
                if node.get("container") == "Presentation" and node["span"]["line"] == start + 1:
                    return start, node["span"]["end_line"] - 1
    return None


def outside_tests(lines):
    """Each line number outside the top-level test blocks."""
    for number, _ in production(lines):
        yield number


def literal_origin_violations(relative, lines, span):
    start, end = span
    text = "\n".join(lines[start : end + 1])
    found = []
    for match in ORIGIN_CALL.finditer(text):
        number = start + 1 + text.count("\n", 0, match.start())
        found.append((str(relative), number, f"{relative}:{number}: {ORIGIN_MESSAGE}"))
    return found


def outside_helpers(lines, helpers):
    """Each line number outside the bodies of the helper functions.

    Only direct methods of a file-level container count here. The caller
    restricts the exemption to the Presentation span when it checks that file.
    """
    excluded = set()
    facts = line_facts(lines)
    containers = facts.select("container")
    for node in facts.functions:
        fn = node["function"]
        owners = [container for container in containers if container["span"]["start"] <= node["span"]["start"]
                  and node["span"]["end"] <= container["span"]["end"]]
        if (len(owners) == 1 and not node.get("owner_fn") and not node.get("block")
                and not node["in_test"] and helpers.match(f"fn {fn['name']}(")):
            excluded.update(range(node["span"]["line"], fn["body"]["end_line"] + 1))
    yield from (number for number in range(1, len(lines) + 1) if number not in excluded)


def matches(lines, helpers, pattern, numbers, span):
    """The line and the column of each match in the text of `numbers` outside the helpers, joined across lines."""
    outside = set(outside_helpers(lines, helpers))
    kept = {number for number in numbers if number in outside or not span[0] < number <= span[1] + 1}
    text = "\n".join(line if number in kept else "" for number, line in enumerate(lines, 1))
    for match in pattern.finditer(text):
        start = match.start("name")
        yield 1 + text.count("\n", 0, start), start - text.rfind("\n", 0, start)


def violations(root):
    found = []
    for relative, lines in zig_files(root, ("src/tui",), literals=False, comments=True):
        # Test blocks and their free helpers do not override a production event.
        span = presentation_span(lines) if relative.name == "presentation.zig" else (0, len(lines) - 1)
        if span is None:
            found.append((str(relative), 1, f"{relative}:1: {MISSING_MESSAGE}"))
            continue
        for node in line_facts(lines).select("call"):
            call = node["call"]
            if node["in_test"] or call["chain"][-1] != "withErrorOrigin":
                continue
            index = call["members"][-1]["line"] - 1
            if not span[0] <= index <= span[1]:
                continue
            code, _, comment = lines[index].partition("//")
            previous = lines[index - 1].lstrip() if index else ""
            if not comment.strip() and not (previous.startswith("//") and previous.lstrip("/").strip()):
                found.append((str(relative), index + 1,
                    f"{relative}:{index + 1}: withErrorOrigin has no reason comment. "
                    "Add a comment on this line or directly above it. Name why this work belongs to another path "
                    "and which completion must clear its error."))
    for relative, lines in zig_files(root, SOURCES, literals=False):
        span = presentation_span(lines)
        if span is None:
            missing = (str(relative), 1, f"{relative}:1: {MISSING_MESSAGE}")
            if missing not in found:
                found.append(missing)
            continue
        found.extend(literal_origin_violations(relative, lines, span))
        everywhere = set(range(1, len(lines) + 1))
        written = set()
        for field, helpers, pattern, message in WRITES:
            for place in matches(lines, helpers, pattern, everywhere, span):
                written.add(place)
                found.append((str(relative), place[0], f"{relative}:{place[0]}: {message}"))
        production = set(outside_tests(lines))
        read_lines = production_code(lines)
        body = set(range(span[0] + 1, span[1] + 2))
        for field, helpers, pattern, message in ACCESSES:
            exempt = re.compile(PROJECTION_READ + pattern.pattern)
            places = set(matches(read_lines, helpers, pattern, production & body, span))
            places |= set(matches(read_lines, helpers, exempt, production - body, span))
            for place in sorted(places - written):
                found.append((str(relative), place[0], f"{relative}:{place[0]}: {message}"))
    return [message for _, _, message in sorted(found)]


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = violations(root)
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print(
        "Only showErrorFor, clearError, and finishEvent write action_error, and only they, clearErrorExcept, and projection read it. "
        "Only dispatch and withErrorOrigin write event_origin. "
        "Only settleMaintenance, showMaintenanceError, and finishEvent use maintenance_failures. "
        "Each withErrorOrigin call in Presentation names an enum literal."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
