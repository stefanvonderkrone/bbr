# 04: Load GrammarLibraries from local folders

Status: ready-for-agent
Blocked by: 02, 03
Spec: [M33 SPEC](../SPEC.md)

## What to build

A developer runs a `library` build from `zig-out/bin/bbr`, or with `BBR_GRAMMAR_DIR` set.
bbr highlights with the local GrammarLibraries.
A reviewer runs `bbr grammar status` and sees the state of each BuiltInGrammar.

- Add `GrammarLibraries` in `src/highlight/` with the `LibraryState` union, the transitions, the locking, and the lookup order of the SPEC.
  A request never blocks and never reads the disk. `wait` blocks for CLI callers.
  A `linked` build has no `GrammarLibraries`.
  This ticket has no download, so a release build finds only files in the store and the package folder.
- Add the term GrammarLibrary to the doc comments in `src/highlight/`.
- The loader checks the size and the SHA-256 of a file against its pin, then opens it with `std.DynLib.open`, looks up `tree_sitter_<name>`, and checks the ABI version against the runtime.
  The check and the open use the same file, one right after the other.
- Read `BBR_GRAMMAR_DIR` where bbr reads its other environment variables. Find the store path through `src/xdg.zig`.
- `BuiltInPackages.get` reads only a `ready` state.
  For a Grammar that is not ready, it makes a request and returns a value that says so.
  Then `highlightBuiltIn` and `appendLayer` set the bit of that Grammar in `awaiting`.
- Add `GrammarSet` and `awaiting` to the core `Result`, as the SPEC defines them.
- The capture dump and other CLI paths call `wait` before they highlight, so their output does not depend on timing.
- Add `bbr grammar status` as the SPEC describes it, with the license of each parser.
  Add the verb to `skills/bbr/VERBS.md`.
- The TUI shows plain text for a File whose Grammar is not ready. Ticket 05 adds the Spans later.

## Check

- `zig build test` passes. Check the exit code.
- A new build step builds `library` mode and sets `BBR_GRAMMAR_DIR` to the built libraries.
  It highlights one fixture per BuiltInGrammar through the capture dump.
  The output must equal the output of the `linked` build. CI runs the step on each runner.
- A test changes one byte of a copied GrammarLibrary. It checks three things:
  - The state becomes `failed(digest_mismatch)`.
  - `std.DynLib.open` never ran on the file.
  - `bbr grammar status` prints `damaged`.
- A test checks that a highlight of a Grammar that is not ready returns no Spans and sets its bit in `awaiting`.
- A test checks that a Markdown File keeps its host Spans when the Grammar of a fence is not ready.
- `python3 tools/check_agent_docs.py` passes.
- `tools/check_guard_mutations.py` gets an entry for the pin check before `std.DynLib.open`, and the entry fails when the check is removed.
- `python3 tools/check_xdg_reads.py` passes.
