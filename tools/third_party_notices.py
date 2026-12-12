#!/usr/bin/env python3
"""Write THIRD_PARTY_NOTICES with the licence of every vendored component and Zig package that bbr links.

Usage: third_party_notices.py <repository root> <output file> [--zig-package NAME HASH LICENCE LICENCE_FILE]...

Run it through `zig build notices`. The build passes one --zig-package for each licence file
of each entry of zig_packages in build.zig: the package name, its hash, the label of the
licence, and the licence file. The files of one package form one section, in the given order.
The vendored manifests are the source of truth for the vendored components.
Every BuiltInGrammar must list one LICENSE file.
A missing licence stops the script and writes no output.
Keep THIRD_PARTY_NOTICES with each copy of bbr that you distribute.
"""

import argparse
from pathlib import Path
import sys

from check_vendored_grammars import MANIFEST, VENDOR, ZonError, load_manifest, parse_zon

REGEX_MANIFEST = Path("vendors/regex-manifest.zig.zon")
RULE = "=" * 80
HEADER = """Third-party notices for bbr

The bbr binary includes the third-party software below.
Each section names a component, its source, and its licence text.
"""


class NoticeError(Exception):
    pass


def _source(entry):
    revision = entry.get("tag") or entry.get("release")
    commit = entry.get("commit") or entry.get("revision")
    pin = ", ".join(part for part in (revision, f"commit {commit}" if commit else None) if part)
    return f"{entry['repository']} ({pin})" if pin else entry["repository"]


def notices(root):
    """The (component, source, licence path) triples, with paths relative to root."""
    manifest = load_manifest(root)
    regex = parse_zon((root / REGEX_MANIFEST).read_text(encoding="utf-8"))
    found = [
        ("tree-sitter runtime", _source(manifest["runtime"]), VENDOR / "runtime/LICENSE"),
        ("nvim-treesitter queries", _source(manifest["nvim_treesitter"]), VENDOR / "nvim-treesitter/LICENSE"),
        ("RE2", _source(regex["re2"]), Path("vendors/re2/LICENSE")),
        ("Abseil", _source(regex["abseil"]), Path("vendors/abseil/LICENSE")),
    ]
    for key, entry in manifest["grammars"].items():
        licences = [file["path"] for file in entry["files"] if Path(file["path"]).name == "LICENSE"]
        if len(licences) != 1:
            raise NoticeError(f"{MANIFEST}: .{key}.files lists no LICENSE or more than one")
        found.append((f"{entry['name']} Grammar", _source(entry), VENDOR / licences[0]))
    return found


def _licence(file, shown):
    try:
        return file.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        raise NoticeError(f"{shown}: licence file is missing") from None


def render(root, zig_packages=()):
    sections = [HEADER]
    for component, source, path in notices(root):
        sections.append(_section(component, source, path, _licence(root / path, path)))
    packages = {}
    for name, package_hash, label, file in zig_packages:
        hash_seen, files = packages.setdefault(name, (package_hash, []))
        if hash_seen != package_hash:
            raise NoticeError(f"Zig package {name}: two hashes {hash_seen} and {package_hash}")
        files.append(f"File: {label}\n\n{_licence(Path(file), f'Zig package {name}: {label}')}\n")
    for name, (package_hash, files) in packages.items():
        sections.append(f"{RULE}\n{name} Zig package\nSource: build.zig.zon hash {package_hash}\n{RULE}\n\n" + "\n".join(files))
    return "\n".join(sections)


def _section(component, source, path, text):
    return f"{RULE}\n{component}\nSource: {source}\nFile: {path}\n{RULE}\n\n{text}\n"


def main():
    parser = argparse.ArgumentParser(prog="third_party_notices.py")
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--zig-package",
        action="append",
        default=[],
        nargs=4,
        metavar=("NAME", "HASH", "LICENCE", "LICENCE_FILE"),
    )
    arguments = parser.parse_args()
    root, output = arguments.root, arguments.output
    try:
        text = render(root, arguments.zig_package)
    except (NoticeError, ZonError, KeyError, OSError) as error:
        sys.exit(f"third_party_notices: {error}")
    output.write_text(text, encoding="utf-8")


if __name__ == "__main__":
    main()
