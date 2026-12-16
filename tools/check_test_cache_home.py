#!/usr/bin/env python3
"""Reject a test that launches bbr without a temporary XDG_CACHE_HOME.

bbr unpacks GrammarLibraries into its cache home, so a test without the
variable can write into the cache of the user who runs it.

A file under tests/ launches bbr when one of these holds:
- its name ends in _cli_test.py, because `zig build test-cli` passes it the bbr executable;
- it names zig-out/bin/bbr;
- it is a Zig file that starts a process, because build.zig passes such a program the bbr executable.
A file sets the variable when its code, comments left out, names XDG_CACHE_HOME or calls cli_env, which adds a temporary one.
The CI tests launch bbr through the verify-bbr control script, whose command sets the variable.
The check requires the variable in cli_env.py and in that script too.
"""

import io
from pathlib import Path
import sys
import tokenize

from source_lines import zig_files

VARIABLE = "XDG_CACHE_HOME"
LAUNCHERS = (Path("tests/cli_env.py"), Path(".agents/skills/verify-bbr/scripts/control.py"))
EXEMPT = {
    "tests/release_validation_test.sh": "writes a stub zig-out/bin/bbr and never runs the real executable",
}
PROCESS_STARTS = ("std.process.run(", "std.process.spawn(", "std.process.Child")


def launch(relative, text):
    if relative.name.endswith("_cli_test.py"):
        return "gets the bbr executable from `zig build test-cli`"
    if "zig-out/bin/bbr" in text:
        return "runs zig-out/bin/bbr"
    if relative.suffix == ".zig" and any(start in text for start in PROCESS_STARTS):
        return "starts a process and gets the bbr executable from build.zig"
    return None


def python_code(text):
    lines = text.splitlines(keepends=True)
    for token in reversed(list(tokenize.generate_tokens(io.StringIO(text).readline))):
        if token.type == tokenize.COMMENT:
            (row, start), (_, end) = token.start, token.end
            lines[row - 1] = lines[row - 1][:start] + lines[row - 1][end:]
    return "".join(lines)


def shell_code(text):
    """The text without `#` comments. A `#` starts a comment outside quotes, at the start of a word."""
    kept, quote, index = [], None, 0
    while index < len(text):
        char = text[index]
        if quote != "'" and char == "\\":
            kept.append(text[index : index + 2])
            index += 2
            continue
        if char in "'\"" and quote in (None, char):
            quote = None if quote else char
        elif char == "#" and quote is None and (index == 0 or text[index - 1].isspace() or text[index - 1] == ";"):
            index = text.find("\n", index)
            if index < 0:
                break
            continue
        kept.append(char)
        index += 1
    return "".join(kept)


CODE = {".py": python_code, ".sh": shell_code}


def script_texts(root):
    """Each launcher and each Python or shell file under tests/ with its code, comments left out. Zig files come from zig_files."""
    paths = [root / launcher for launcher in LAUNCHERS]
    paths += sorted(path for path in (root / "tests").rglob("*") if path.is_file() and path.suffix in CODE)
    for path in dict.fromkeys(paths):
        if path.is_file():
            yield path.relative_to(root), CODE[path.suffix](path.read_text(encoding="utf-8"))


def violations(root):
    texts = list(script_texts(root))
    texts += [(path, "\n".join(lines)) for path, lines in zig_files(root, ("tests",), literals=True)]
    for relative, text in texts:
        if relative in LAUNCHERS:
            if VARIABLE not in text:
                yield (
                    f"{relative}: gives bbr its environment in tests but does not set {VARIABLE}. "
                    "Set it to a temporary folder, so no test writes into the cache of the user."
                )
            continue
        how = launch(relative, text)
        if how and relative.as_posix() not in EXEMPT and VARIABLE not in text and "cli_env(" not in text:
            yield (
                f"{relative}: {how} but does not set {VARIABLE}. "
                f"Set {VARIABLE} to a temporary folder in the environment of each bbr process, "
                "or build the environment with cli_env from tests/cli_env.py, so the test does not write into the cache of the user."
            )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("Tests that launch bbr set XDG_CACHE_HOME.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
