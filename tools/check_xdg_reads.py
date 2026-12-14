#!/usr/bin/env python3
"""Resolve XDG bases and the temp root through one owner so empty or relative paths never become homes."""

from pathlib import Path
import sys

from source_lines import zig_files
from source_lines import production

OWNER = Path("src/xdg.zig")
VARIABLES = ('"XDG_CONFIG_HOME"', '"XDG_DATA_HOME"', '"XDG_STATE_HOME"', '"XDG_CACHE_HOME"', '"TMPDIR"')
FIX = {
    '"XDG_CONFIG_HOME"': "xdg.configHome or xdg.configFile",
    '"XDG_DATA_HOME"': "xdg.dataHome",
    '"XDG_STATE_HOME"': "xdg.stateHome",
    '"XDG_CACHE_HOME"': "xdg.cacheHome",
    '"TMPDIR"': "xdg.tempRoot",
}


def violations(root):
    for relative, lines in zig_files(root, ("src",), literals=True):
        if relative == OWNER:
            continue
        for number, line in production(lines):
            if "env.put(" in line:
                continue
            for variable in VARIABLES:
                if variable in line:
                    yield f"{relative}:{number}: reads {variable}. Use {FIX[variable]} from src/xdg.zig, which ignores an empty or relative path."


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("Only src/xdg.zig reads XDG_CONFIG_HOME, XDG_DATA_HOME, XDG_STATE_HOME, XDG_CACHE_HOME, and TMPDIR.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
