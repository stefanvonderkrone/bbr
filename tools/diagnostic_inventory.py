import pathlib
import re
import sys

from source_lines import zig_files, production


def sites(root):
    for path, lines in zig_files(root, ["src"], literals=False):
        owner = "file"
        for number, line in production(lines):
            match = re.search(r"\bfn\s+(\w+)\s*\(", line)
            if match:
                owner = match[1]
            if re.search(r"\bcatch\b|\belse\s*\|[^|]*\||\bsqlite3_\w+\s*\(", line):
                yield str(path), owner, number, line.strip()


if __name__ == "__main__":
    print("file\towner\tline\tboundary")
    for row in sites(pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")):
        print("\t".join(map(str, row)))
