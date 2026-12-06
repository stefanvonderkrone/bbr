#!/usr/bin/env python3
"""Require inclusive byte limits because reader limits reject equality.

A file whose size equals the advertised maximum must still be readable.
Pass one more byte to the reader's exclusive limit.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files
from source_lines import block_end, test_blocks


def violations(root):
    for path, lines in zig_files(root, ("src",), literals=False):
        source = "\n".join(lines)
        tests = list(test_blocks(source))
        for match in re.finditer(r"\.\s*(?:readFileAlloc|allocRemaining)\s*\(", source):
            if any(start <= match.start() < end for start, end in tests):
                continue
            call = source[match.end():block_end(source, match.end() - 1) - 1]
            # Test helpers can live outside a test block.
            if re.search(r"\b(?:testing|std\s*\.\s*testing)\s*\.\s*(?:io|allocator)\b", call):
                continue
            for limit in re.finditer(r"\.limited\s*\(", call):
                value = call[limit.end():block_end(call, limit.end() - 1) - 1].strip()
                expression = value
                if re.fullmatch(r"\w+", value):
                    declaration = re.search(rf"\bconst\s+{re.escape(value)}\s*=\s*([^;]+);", source[:match.start()])
                    if declaration:
                        expression = declaration[1]
                if not re.search(r"(?<!\+)\+\s*1\b", expression):
                    number = source.count("\n", 0, match.start()) + 1
                    yield (
                        f"{path}:{number}: bounded read has no inclusive byte limit. "
                        "Pass .limited(max_bytes + 1). A named limit must add 1 before this call. "
                        "The reader rejects a file whose size equals its limit."
                    )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    return bool(found)


if __name__ == "__main__":
    sys.exit(main())
