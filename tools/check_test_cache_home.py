#!/usr/bin/env python3
"""Reject a test that launches bbr without a temporary XDG_CACHE_HOME.

bbr unpacks GrammarLibraries into its cache home, so a test without the
variable can write into the cache of the user who runs it.

A file under tests/ launches bbr when one of these holds:
- its name ends in _cli_test.py, because `zig build test-cli` passes it the bbr executable;
- it names zig-out/bin/bbr;
- it is a Zig file that starts a process, because build.zig passes such a program the bbr executable.
A file sets the variable when it names XDG_CACHE_HOME or calls cli_env, which adds a temporary one.
The CI tests launch bbr through the verify-bbr control script, whose command sets the variable.
The check requires the variable in cli_env.py and in that script too.
"""

from pathlib import Path
import sys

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


def script_texts(root):
    """Each launcher and each Python or shell file under tests/ with its text. Zig files come from zig_files."""
    paths = [root / launcher for launcher in LAUNCHERS]
    paths += sorted(path for path in (root / "tests").rglob("*") if path.is_file() and path.suffix in (".py", ".sh"))
    for path in dict.fromkeys(paths):
        if path.is_file():
            yield path.relative_to(root), path.read_text(encoding="utf-8")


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
