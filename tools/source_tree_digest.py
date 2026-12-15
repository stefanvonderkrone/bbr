#!/usr/bin/env python3
"""Write one digest of the source tree and of the tools that the checks run.

`zig build` gives this digest to each cached check as a file input, so a check
reruns when anything that it can read changes. The digest covers:

- the content of every file, except build outputs, the Zig package cache,
  Python byte code, Finder metadata, and Git metadata,
- the file list that `git ls-files -co --exclude-standard` prints, because the
  version identity test copies that list,
- the versions of Zig, Python, and Git.

Usage: source_tree_digest.py ROOT OUTPUT ZIG_VERSION
"""

import hashlib
import os
from pathlib import Path
import subprocess
import sys

NOT_SOURCE = {".git", ".zig-cache", "zig-out", "zig-pkg", "__pycache__", ".DS_Store"}


def command_output(argv, root):
    try:
        result = subprocess.run(argv, cwd=root, capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"unavailable: {error}".encode()
    return result.stdout + result.stderr + str(result.returncode).encode()


def file_bytes(path):
    """A file can disappear while the walk runs, for example an editor's temporary file."""
    try:
        return path.read_bytes()
    except OSError:
        try:
            return b"link:" + os.readlink(path).encode()
        except OSError as error:
            return f"unreadable: {error.strerror}".encode()


def digest(root, zig_version):
    total = hashlib.sha256()
    for part in (zig_version.encode(), sys.version.encode(), command_output(["git", "--version"], root),
                 command_output(["git", "ls-files", "-co", "--exclude-standard"], root)):
        total.update(hashlib.sha256(part).digest())
    visited = set()
    for directory, directories, files in os.walk(root, followlinks=True):
        real = os.path.realpath(directory)
        if real in visited:
            directories[:] = []
            continue
        visited.add(real)
        directories[:] = sorted(name for name in directories if name not in NOT_SOURCE)
        for name in sorted(files):
            if name in NOT_SOURCE:
                continue
            path = Path(directory, name)
            total.update(str(path.relative_to(root)).encode() + b"\0")
            total.update(hashlib.sha256(file_bytes(path)).digest())
    return total.hexdigest()


def main():
    root, output, zig_version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
    output.write_text(digest(root, zig_version) + "\n")


if __name__ == "__main__":
    main()
