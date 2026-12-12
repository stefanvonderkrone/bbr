#!/usr/bin/env python3
"""Write one digest of every file in the source tree.

`zig build` gives this digest to each cached check as a file input, so a check
reruns when any file that it can read changes. The build outputs, the Zig
package cache, Python byte code, and Git metadata are not source files.
Usage: source_tree_digest.py ROOT OUTPUT
"""

import hashlib
import os
from pathlib import Path
import sys

NOT_SOURCE = {".git", ".zig-cache", "zig-out", "zig-pkg", "__pycache__"}


def digest(root):
    total = hashlib.sha256()
    for directory, directories, files in os.walk(root, followlinks=True):
        directories[:] = sorted(name for name in directories if name not in NOT_SOURCE)
        for name in sorted(files):
            if name in NOT_SOURCE:
                continue
            path = Path(directory, name)
            total.update(str(path.relative_to(root)).encode() + b"\0")
            content = path.read_bytes() if path.exists() else os.readlink(path).encode()
            total.update(hashlib.sha256(content).digest())
    return total.hexdigest()


def main():
    root, output = Path(sys.argv[1]), Path(sys.argv[2])
    output.write_text(digest(root) + "\n")


if __name__ == "__main__":
    main()
