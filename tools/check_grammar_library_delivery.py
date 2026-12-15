#!/usr/bin/env python3
"""Compare native linked and embedded Captures and check GrammarLibrary status.

Arguments are the linked dump, embedded dump, embedded bbr, and target name.
Grammar status rows have six tab-separated fields: tag, state, embedded=N,
unpacked=N, path, and license. Store rows start with store or temp store and
name the build folder, `<target_name>/<build_id>`.
"""

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


FIXTURES = {
    "tsx": ("component.tsx", 'const App = () => <main className="card">Hello</main>;\n'),
    "typescript": ("nested.ts", "interface Box<T> { value: T }\nconst box: Box<string> = { value: 'x' };\n"),
    "javascript": ("valid.js", "const answer = value ?? 42;\nconsole.log(answer);\n"),
    "css": ("style.css", ".card:hover { color: rgb(1, 2, 3); }\n"),
    "go": ("main.go", 'package main\nfunc main() { println("hello") }\n'),
    "bash": ("run.sh", '#!/bin/bash\nname=world\necho "hello ${name}"\n'),
    "json": ("data.json", '{"nested": {"ready": true}, "items": [1, 2]}\n'),
    "yaml": ("config.yaml", "service:\n  enabled: true\n  ports: [80, 443]\n"),
    "zig": ("main.zig", 'const std = @import("std");\npub fn main() void { const answer: u32 = 42; _ = answer; }\n'),
    "c": ("point.c", "struct Point { int x; };\nint main(void) { return 42; }\n"),
    "cpp": ("box.cpp", "template<class T> struct Box { T value; };\nint main() { return 42; }\n"),
    "rust": ("main.rs", 'fn main() { let answer: u32 = 42; println!("{}", answer); }\n'),
    "odin": ("main.odin", 'package main\nimport "core:fmt"\nmain :: proc() { fmt.println("hello") }\n'),
    "java": ("Greeter.java", 'class Greeter { public static void main(String[] args) { System.out.println("hello"); } }\n'),
    "kotlin": ("Greeter.kt", 'fun main() { val answer = 42; println("hello $answer") }\n'),
    "groovy": ("build.gradle", "plugins { id 'java' }\nversion = '1.0'\n"),
    "c_sharp": ("Greeter.cs", 'class Greeter { static void Main() { System.Console.WriteLine("hello"); } }\n'),
    "python": ("run.py", "def add(a: int, b: int) -> int:\n    return a + b\n"),
    "ruby": ("add.rb", "def add(a, b)\n  a + b\nend\n"),
    "swift": ("App.swift", 'struct Greeter { let name: String }\nprint("hello")\n'),
    "sql": ("query.sql", "SELECT id, name FROM users WHERE active = true ORDER BY id;\n"),
    "toml": ("Cargo.toml", '[package]\nname = "hello"\nversion = "1.0"\n'),
    "dockerfile": ("Dockerfile", 'FROM alpine:3.20\nRUN echo "hello"\n'),
    "make": ("Makefile", 'all: hello\n\t@echo "hello"\n'),
    "html": ("index.html", '<style>.card { color: red; }</style>\n<script>const answer = 42;</script>\n<p class="card">Hello</p>\n'),
    "xml": ("logo.svg", '<svg xmlns="http://www.w3.org/2000/svg"><path d="M0 0"/></svg>\n'),
    "markdown_inline": ("inline.md", "**bold** and `code` and [link](https://example.invalid)\n"),
    "markdown": ("README.md", "# Title\n\nText with **bold**.\n\n```javascript\nconst answer = 42;\n```\n"),
    "php": ("index.php", '<?php\nfunction greet($name) { return "Hello " . $name; }\necho greet("world");\n'),
}

LIBRARY_NAME = re.compile(r"bbr-grammar-(.+)-([0-9a-f]{16})\.(so|dylib)")
BUILD_ID = re.compile(r"[0-9a-f]{16}")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(command, environment, cwd):
    result = subprocess.run(command, env=environment, cwd=cwd, capture_output=True, timeout=120)
    require(
        result.returncode == 0,
        f"{command[0]} exited {result.returncode}:\n{result.stderr.decode(errors='replace')}",
    )
    return result.stdout


def snapshot(folder):
    if not folder.exists():
        return None
    return {
        str(path.relative_to(folder)): (
            path.stat().st_mode, path.stat().st_size, path.stat().st_mtime_ns,
            hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None,
        )
        for path in (folder, *sorted(folder.rglob("*")))
    }


def status(binary, environment, cwd, folders):
    before = [snapshot(folder) for folder in folders]
    output = run([str(binary), "grammar", "status"], environment, cwd).decode()
    require(before == [snapshot(folder) for folder in folders], "grammar status changed a GrammarLibrary folder")
    rows = {}
    headers = {}
    for line in output.splitlines():
        fields = line.split("\t")
        if fields[0] in ("store", "temp store"):
            require(fields[0] not in headers, f"duplicate status header {fields[0]}")
            headers[fields[0]] = fields[1:]
            continue
        require(len(fields) == 6, f"expected six status fields: {line!r}")
        grammar, state, embedded, unpacked, path, license_name = fields
        require(grammar in FIXTURES, f"unknown status Grammar {grammar}")
        require(grammar not in rows, f"duplicate status Grammar {grammar}")
        embedded_label, _, embedded = embedded.partition("=")
        unpacked_label, _, unpacked = unpacked.partition("=")
        require(embedded_label == "embedded" and embedded.isdecimal() and int(embedded) > 0, f"{grammar} has no embedded size")
        require(unpacked_label == "unpacked" and unpacked.isdecimal() and int(unpacked) > 0, f"{grammar} has no unpacked size")
        require(bool(license_name.strip()), f"{grammar} has no parser license")
        rows[grammar] = (state, path, int(unpacked))
    require(set(rows) == set(FIXTURES), f"status Grammar mismatch: missing {sorted(set(FIXTURES) - set(rows))}")
    require(set(headers) == {"store", "temp store"}, "status needs store and temp store lines")
    return rows, headers


def expect_states(rows, expected, overrides=None):
    for grammar, (state, _, _) in rows.items():
        wanted = (overrides or {}).get(grammar, expected)
        if wanted == "package damaged":
            require(
                state.startswith("package damaged") and "not unpacked" in state,
                f"{grammar} status {state!r}, expected package damaged with store not unpacked",
            )
        else:
            require(state == wanted, f"{grammar} status {state!r}, expected {wanted!r}")


def expect_header(headers, label, expected):
    require(
        headers[label] and headers[label][-1] == expected,
        f"{label} status {headers[label]!r}, expected {expected!r}",
    )


def expect_paths(rows, files):
    for grammar, path in files.items():
        _, shown, size = rows[grammar]
        require(Path(shown).resolve() == path.resolve(), f"{grammar} status path {shown!r}, expected {path}")
        if path.exists():
            require(size == path.stat().st_size, f"{grammar} status size differs from {path}")


def library_files(folder, extension):
    require(folder.is_dir(), f"GrammarLibrary folder missing: {folder}")
    files = {}
    for path in folder.iterdir():
        match = LIBRARY_NAME.fullmatch(path.name)
        require(path.is_file() and match is not None, f"unexpected GrammarLibrary file {path}")
        grammar, pin, actual_extension = match.groups()
        require(grammar in FIXTURES and grammar not in files, f"unexpected or duplicate GrammarLibrary {grammar}")
        require(actual_extension == extension, f"wrong GrammarLibrary extension: {path}")
        require(hashlib.sha256(path.read_bytes()).hexdigest().startswith(pin), f"{grammar} file does not match its pin")
        files[grammar] = path
    require(set(files) == set(FIXTURES), f"missing GrammarLibraries: {sorted(set(FIXTURES) - set(files))}")
    return files


def capture(binary, paths, environment, cwd):
    output = run([str(binary), *map(str, paths)], environment, cwd)
    captures = {}
    current = None
    for line in output.decode().splitlines():
        fields = line.split("\t")
        if fields[0] == "file":
            require(len(fields) == 3 and fields[1] not in captures, f"invalid capture header {line!r}")
            current = fields[1]
            captures[current] = [fields[2], 0]
        else:
            require(current is not None and len(fields) == 4, f"invalid capture row {line!r}")
            captures[current][1] += 1
    require(set(captures) == set(map(str, paths)), "capture output does not cover every fixture")
    for grammar, (filename, _) in FIXTURES.items():
        host, count = captures[str(cwd / filename)]
        expected_host = "markdown" if grammar == "markdown_inline" else grammar
        require(host == expected_host, f"{filename} selects {host}, expected {expected_host}")
        require(count > 0, f"{filename} has no captures")
    return output


def build_folder(header, target_folder):
    """The build folder that a status line names. It must be the only build folder in its target folder."""
    folder = Path(header[0])
    require(folder.parent == target_folder and BUILD_ID.fullmatch(folder.name) is not None,
            f"status names {folder}, expected a build folder in {target_folder}")
    return folder


def damage(path):
    with path.open("r+b") as file:
        first = file.read(1)
        require(bool(first), f"cannot damage empty GrammarLibrary {path}")
        file.seek(0)
        file.write(bytes([first[0] ^ 1]))


def check(linked_dump, embedded_dump, embedded_bbr, target):
    os_name = target.split("-", 1)[0]
    require(os_name in ("macos", "linux"), f"unsupported GrammarLibrary target {target}")
    extension = "dylib" if os_name == "macos" else "so"
    with tempfile.TemporaryDirectory(prefix="bbr-grammar-delivery-") as directory:
        root = Path(directory).resolve()
        cache, temp = root / "cache", root / "temp"
        cache.mkdir()
        temp.mkdir()
        environment = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "LC_ALL": "C", "TMPDIR": str(temp), "XDG_CACHE_HOME": str(cache)}
        paths = []
        for filename, source in FIXTURES.values():
            path = root / filename
            path.write_text(source)
            paths.append(path)
        store_target = cache / "bbr/grammar-libraries" / target
        folders = [cache, temp]
        rows, headers = status(embedded_bbr, environment, root, folders)
        expect_states(rows, "not unpacked")
        expect_header(headers, "store", "usable")
        expect_header(headers, "temp store", "not made")
        store = build_folder(headers["store"], store_target)
        require(not list(cache.iterdir()) and not list(temp.iterdir()), "initial status made a GrammarLibrary folder")
        initial_rows = rows

        baseline = capture(linked_dump, paths, environment, root)
        actual = capture(embedded_dump, paths, environment, root)
        require(actual == baseline, "cached embedded captures differ from linked captures")
        require(list(store_target.iterdir()) == [store], f"unexpected store target entries: {list(store_target.iterdir())}")
        files = library_files(store, extension)
        expect_paths(initial_rows, files)
        rows, _ = status(embedded_bbr, environment, root, folders)
        expect_states(rows, "unpacked")
        expect_paths(rows, files)

        damage(files["javascript"])
        rows, _ = status(embedded_bbr, environment, root, folders)
        expect_states(rows, "unpacked", {"javascript": "damaged"})
        expect_paths(rows, files)
        require(capture(embedded_dump, paths, environment, root) == baseline, "repaired embedded captures differ from linked captures")
        files = library_files(store, extension)
        rows, _ = status(embedded_bbr, environment, root, folders)
        expect_states(rows, "unpacked")

        fallback_temp = root / "fallback-temp"
        fallback_temp.mkdir()
        fallback_environment = {key: value for key, value in environment.items() if key != "XDG_CACHE_HOME"}
        fallback_environment["TMPDIR"] = str(fallback_temp)
        actual = capture(embedded_dump, paths, fallback_environment, root)
        require(actual == baseline, "fallback embedded captures differ from linked captures")
        user_store = fallback_temp / f"bbr-grammar-libraries-{os.geteuid()}"
        if os_name == "linux":
            require(not list(fallback_temp.iterdir()), "Linux Memory load wrote into TMPDIR")
        else:
            require(list(fallback_temp.iterdir()) == [user_store], "unexpected macOS TMPDIR entries")
            require(list(user_store.iterdir()) == [user_store / target], "unexpected macOS TMPDIR target folders")
            rows, headers = status(embedded_bbr, fallback_environment, root, [fallback_temp])
            temp_build = build_folder(headers["temp store"], user_store / target)
            require(list((user_store / target).iterdir()) == [temp_build], "unexpected macOS TMPDIR build folders")
            temp_files = library_files(temp_build, extension)
            expect_states(rows, "temp unpacked")
            expect_paths(rows, temp_files)
            expect_header(headers, "store", "no cache home")
            expect_header(headers, "temp store", "usable")

        prefix = root / "package"
        package = prefix / "lib/bbr/grammar-libraries" / target
        package.mkdir(parents=True)
        (prefix / "bin").mkdir()
        packaged_bbr = prefix / "bin/bbr"
        shutil.copy2(embedded_bbr, packaged_bbr)
        for path in files.values():
            shutil.copy2(path, package / path.name)
        damage(package / files["javascript"].name)
        package_cache = root / "package-cache"
        package_cache.mkdir()
        package_environment = {**environment, "XDG_CACHE_HOME": str(package_cache)}
        rows, _ = status(packaged_bbr, package_environment, root, [package, package_cache, temp])
        expect_states(rows, "package", {"javascript": "package damaged"})
        expect_paths(rows, {grammar: package / path.name for grammar, path in files.items() if grammar != "javascript"})
        require(not list(package_cache.iterdir()), "package status unpacked into its cache")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("linked_dump", type=Path)
    parser.add_argument("embedded_dump", type=Path)
    parser.add_argument("embedded_bbr", type=Path)
    parser.add_argument("target")
    args = parser.parse_args()
    try:
        check(args.linked_dump.resolve(), args.embedded_dump.resolve(), args.embedded_bbr.resolve(), args.target)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f"GrammarLibrary delivery check failed: {error}", file=sys.stderr)
        return 1
    print(f"All {len(FIXTURES)} GrammarLibraries have equal Captures and the expected delivery and status states.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
