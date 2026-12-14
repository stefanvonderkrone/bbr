#!/usr/bin/env python3
"""Tests for the native GrammarLibrary delivery check."""

import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

from source_lines import zig_files


TOOLS = Path(__file__).resolve().parent
CHECKER = TOOLS / "check_grammar_library_delivery.py"

FAKE = r'''
import hashlib
import os
from pathlib import Path
import sys

sys.path.insert(0, TOOLS)
from check_grammar_library_delivery import FIXTURES

target = TARGET
fault = FAULT
names = list(FIXTURES)
temp = Path(os.environ["TMPDIR"])
cache = os.environ.get("XDG_CACHE_HOME")
build_id = "0123456789abcdef"
store = Path(cache) / "bbr/grammar-libraries" / target / build_id if cache else None
if store and fault == "flat-store":
    store = store.parent
temp_store = temp / ("bbr-grammar-libraries-" + str(os.geteuid())) / target / build_id
package = Path(__file__).resolve().parent.parent / "lib/bbr/grammar-libraries" / target

def content(name):
    return ("library bytes for " + name).encode()

def filename(name):
    digest = hashlib.sha256(content(name)).hexdigest()[:16]
    return "bbr-grammar-" + name + "-" + digest + (".dylib" if target.startswith("macos") else ".so")

if len(sys.argv) > 1 and sys.argv[1] == "grammar":
    if fault == "status-write":
        temp.joinpath("status-wrote").write_bytes(b"wrong")
    no_cache = "no cache home" + (", tries memory" if target.startswith("linux") else "")
    print("store\t" + (str(store) + "\tusable" if store else "none\t" + no_cache))
    print("temp store\t" + str(temp_store) + ("\tusable" if temp_store.exists() else "\tnot made"))
    for name in names:
        file = filename(name)
        packaged = package / file
        path = (store if store else temp_store) / file
        state = "not unpacked"
        if path.exists():
            state = ("unpacked" if store else "temp unpacked") if path.read_bytes() == content(name) else "damaged"
        if packaged.exists() and fault != "ignore-package":
            if packaged.read_bytes() == content(name):
                state, path = "package", packaged
            else:
                state = "package damaged (" + state + ")"
        if fault == "status-lies" and state == "damaged":
            state = "unpacked"
        if fault == "status-missing" and name == "javascript":
            continue
        print(name + "\t" + state + "\tembedded=12\tunpacked=" + str(len(content(name))) + "\t" + str(path) + "\tMIT")
    sys.exit(0)

embedded = "embedded" in Path(__file__).name
if embedded:
    destination = store if store else temp_store if target.startswith("macos") else None
    if destination:
        destination.mkdir(parents=True, exist_ok=True, mode=0o700)
        for name in names:
            if fault == "missing-library" and name == "markdown_inline":
                continue
            destination.joinpath(filename(name)).write_bytes(content(name))
    if not store and fault == "fallback-writes":
        temp.joinpath("unexpected").write_bytes(b"wrong")

for argument in sys.argv[1:]:
    path = Path(argument)
    if not path.is_file():
        sys.exit("fixture missing")
    grammar = next((name for name, fixture in FIXTURES.items() if fixture[0] == path.name), "none")
    if grammar == "markdown_inline":
        grammar = "markdown"
    print("file\t" + argument + "\t" + grammar)
    print("0\t0\t1\t" + ("wrong" if embedded and (
        fault == "mismatch" or fault == "fallback-mismatch" and not cache
    ) else "keyword"))
'''


class GrammarLibraryDeliveryTest(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("delivery_checker", CHECKER)
        self.checker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.checker)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def invoke(self, fault="", target="linux-x86_64"):
        scripts = self.root / "tools"
        scripts.mkdir(exist_ok=True)
        source = (
            "#!" + sys.executable + "\n"
            + FAKE.replace("TOOLS", repr(str(TOOLS))).replace("TARGET", repr(target)).replace("FAULT", repr(fault))
        )
        paths = []
        for name in ("linked-dump", "embedded-dump", "embedded-bbr"):
            path = scripts / name
            path.write_text(source)
            path.chmod(0o700)
            paths.append(str(path))
        return subprocess.run(
            [sys.executable, str(CHECKER), *paths, target],
            capture_output=True, text=True, timeout=30,
        )

    def test_fixtures_cover_every_builtin_grammar(self):
        _, lines = next(zig_files(TOOLS.parent, ("src/highlight/grammar_match.zig",), literals=False))
        source = "\n".join(lines)
        enum = source.split("pub const BuiltInGrammar = enum {", 1)[1].split("pub fn name", 1)[0]
        names = set(re.findall(r"^\s+(\w+),$", enum, re.MULTILINE))
        self.assertEqual(len(names), 29)
        self.assertEqual(set(self.checker.FIXTURES), names)
        self.assertEqual(len({fixture[0] for fixture in self.checker.FIXTURES.values()}), 29)

    def test_linux_cache_memory_and_status_lifecycle_pass(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("29", result.stdout)

    def test_macos_cache_temp_store_and_status_lifecycle_pass(self):
        result = self.invoke(target="macos-aarch64")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_capture_mismatch_fails(self):
        result = self.invoke("mismatch")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("capture", result.stderr.lower())

    def test_fallback_capture_mismatch_fails(self):
        result = self.invoke("fallback-mismatch")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("capture", result.stderr.lower())

    def test_missing_grammar_library_fails(self):
        result = self.invoke("missing-library")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("markdown_inline", result.stderr)

    def test_linux_fallback_writes_fail(self):
        result = self.invoke("fallback-writes")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("TMPDIR", result.stderr)

    def test_macos_fallback_extra_files_fail(self):
        result = self.invoke("fallback-writes", target="macos-aarch64")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("TMPDIR", result.stderr)

    def test_status_must_detect_changed_store_byte(self):
        result = self.invoke("status-lies")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("damaged", result.stderr)

    def test_status_must_report_every_grammar(self):
        result = self.invoke("status-missing")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("javascript", result.stderr)

    def test_status_must_not_write_files(self):
        result = self.invoke("status-write")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("status", result.stderr)

    def test_store_without_build_folder_fails(self):
        result = self.invoke("flat-store")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("build folder", result.stderr)

    def test_package_damage_must_be_reported(self):
        result = self.invoke("ignore-package")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("package", result.stderr)


if __name__ == "__main__":
    unittest.main()
