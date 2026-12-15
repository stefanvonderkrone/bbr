#!/usr/bin/env python3
"""Pin dependency URLs to full commits so upstream moves do not change a build."""

from pathlib import Path
import re
import sys

from source_lines import zig_files


def violations(root):
    for path, lines in zig_files(root, ("build.zig.zon",), literals=True):
        source = "\n".join(lines)
        for match in re.finditer(r'\.url\s*=\s*"([^"]*)"', source):
            if not re.search(r"#[0-9a-fA-F]{40}$", match[1]):
                number = source.count("\n", 0, match.start()) + 1
                yield (
                    f"{path}:{number}: dependency URL has no full commit hash. "
                    "Pin .url to a commit with # followed by 40 hexadecimal digits, then update .hash. Upstream moves must not change this build."
                )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    return bool(found)


if __name__ == "__main__":
    sys.exit(main())
