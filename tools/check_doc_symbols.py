#!/usr/bin/env python3
"""Check code names in AGENTS.md, the bbr skill references, the zig skill references, and the verify-bbr skill references.

Stale names send readers to code that does not exist. Keep names current or
give a document-scoped reason for a non-code name in the allowlist.
"""
from pathlib import Path
import re
import sys

from source_lines import zig_files

IDENTIFIER = re.compile(r"[A-Za-z_]\w*")
SYMBOL = re.compile(r"(?<!`)`(\.?[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)(?:\(\))?`(?!`)")
CONTAINER = re.compile(
    r"\b(?:const|var)\s+([A-Za-z_]\w*)\s*(?::\s*type\s*)?=\s*"
    r"(?:(?:extern|packed)\s+)?(?:struct|union|enum|error)\b[^{]*\{"
)
FILE_EXTENSIONS = {
    "zig", "md", "py", "json", "jsonc", "toml", "zon", "txt", "sh",
    "html", "yml", "yaml", "c", "h", "cc", "scm", "jsonl", "ansi",
}
EXTERNAL_MODULES = {"std", "vaxis", "zf", "c"}


def source_names(root):
    identifiers = set()
    containers = {}
    for _, lines in zig_files(root, ("src",), literals=False):
        source = "\n".join(lines)
        identifiers.update(IDENTIFIER.findall(source))
        for match in CONTAINER.finditer(source):
            depth = 1
            end = match.end()
            while depth and end < len(source):
                depth += {"{": 1, "}": -1}.get(source[end], 0)
                end += 1
            containers.setdefault(match[1], set()).update(
                IDENTIFIER.findall(source[match.end():end])
            )
    return identifiers, containers


def markdown_lines(path):
    with path.open(encoding="utf-8") as document:
        yield from enumerate(document, 1)


DOCUMENT_GLOBS = ("skills/bbr/**/*.md", ".agents/skills/zig/**/*.md", ".agents/skills/verify-bbr/**/*.md")


def violations(root):
    identifiers, containers = source_names(root)
    documents = [root / "AGENTS.md"]
    for pattern in DOCUMENT_GLOBS:
        found = sorted(root.glob(pattern))
        if not found:
            yield f"{pattern}: no document matches. Restore the documents, or remove the pattern from DOCUMENT_GLOBS in tools/check_doc_symbols.py."
        documents.extend(found)
    allowlist = root / "tools/doc_symbols_allowlist.txt"
    allowed = set()
    if allowlist.is_file():
        for number, line in markdown_lines(allowlist):
            if line.strip() and not line.startswith("#"):
                fields = line.strip().split("|", 2)
                if len(fields) != 3 or not fields[2].strip():
                    yield f"tools/doc_symbols_allowlist.txt:{number}: write `path | name | reason`, with a reason."
                    continue
                allowed.add((fields[0].strip(), fields[1].strip()))
    used = set()
    for path in documents:
        if not path.is_file():
            yield f"{path.relative_to(root)}: the document is missing. Restore it, or update the document list in tools/check_doc_symbols.py."
            continue
        fence = None
        for number, line in markdown_lines(path):
            marker = re.match(r" {0,3}(`{3,}|~{3,})(.*)$", line)
            if marker:
                run, rest = marker.groups()
                if fence is None:
                    fence = run
                elif run[0] == fence[0] and len(run) >= len(fence) and not rest.strip():
                    fence = None
                continue
            if fence is not None:
                continue
            for match in SYMBOL.finditer(line):
                name = match[1]
                parts = name.lstrip(".").split(".")
                if name == "error.X":
                    continue
                if (str(path.relative_to(root)), name) in allowed:
                    used.add((str(path.relative_to(root)), name))
                    continue
                if parts[-1] in FILE_EXTENSIONS or parts[0] in EXTERNAL_MODULES:
                    continue
                if parts[0] in {"bbr", "tui"}:
                    parts = parts[1:]
                missing = any(part not in identifiers for part in parts)
                if len(parts) >= 2 and parts[-2] in containers:
                    missing |= parts[-1] not in containers[parts[-2]]
                if missing:
                    yield (
                        f"{path.relative_to(root)}:{number}: `{name}` names no current symbol. "
                        "Rename it to the current symbol or remove it so readers can find the code."
                    )
    for path, name in sorted(allowed - used):
        yield f"tools/doc_symbols_allowlist.txt: `{name}` in {path} is not used. Remove the entry."


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("Document code names match the Zig source.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
