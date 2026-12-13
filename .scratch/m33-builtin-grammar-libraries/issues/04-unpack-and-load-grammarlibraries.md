# 04: Unpack and load GrammarLibraries

Status: ready-for-agent
Blocked by: 02, 03
Spec: [M33 SPEC](../SPEC.md)

## What to build

A reviewer runs an `embedded` build and opens a File.
bbr finds the GrammarLibrary of its Grammar in the package folder or the store, or unpacks it into the store.
It checks the file against the pin, loads it, and highlights with it.
A reviewer runs `bbr grammar status` and sees the state of each BuiltInGrammar.
Follow the SPEC sections "GrammarLibrary store", "Lookup order", "Loader states", and "Highlighting result".

- Add `GrammarLibraries` in `src/highlight/` with the `LibraryState` union, the transitions, the locking, and the lookup order of the SPEC.
  A request never blocks and never reads the disk. `wait` blocks for CLI callers.
  `GrammarLibraries` compiles in both modes and takes its table and its open function as parameters, as the SPEC section "Delivery" says.
  A `linked` executable creates no `GrammarLibraries` value.
- Add `RequestKind` and pass it from each Highlighting caller. The File Enrichment of the opened File passes `open`. Every other caller passes `passive`.
- Start each loader task in an `std.Io.Group` that `GrammarLibraries` owns. `deinit` cancels and awaits it.
- Add the term GrammarLibrary to the doc comments in `src/highlight/`.
- Add `cacheHome` to `src/xdg.zig`, and add `XDG_CACHE_HOME` to `tools/check_xdg_reads.py`.
- Find the package folder from `std.process.executableDirPath`.
- One function checks a file and opens it.
  It reads the file, compares its size and SHA-256 with the pin, then calls `std.c.dlopen` on the same path, looks up `tree_sitter_<name>`, checks for a null `TSLanguage`, and checks the ABI version against the runtime.
  On a `dlopen` failure it keeps the `std.c.dlerror` text.
  `Installation.load` in `src/highlight/user_grammar.zig` shows the same steps for a UserGrammar.
  Every step of the lookup order uses this function, also right after an unpack.
  A successful load sets the modification time of a store file to now.
- The unpack streams `std.compress.flate.Decompress` into a `.partial-` file with mode 0600, in folders with mode 0700.
  It renames the file to `file_name`, then applies the age rule of the SPEC section "GrammarLibrary store".
- `BuiltInPackages.get` reads only a `ready` state.
  For a Grammar that is not ready, it makes a request and returns a value that says so.
  Then `highlightBuiltIn` and `appendLayer` set the bit of that Grammar in `awaiting`.
- Add `GrammarSet` and `awaiting` to the core `Result`, as the SPEC defines them.
- The capture dump and other CLI paths call `wait` before they highlight, so their output does not depend on timing.
- Add `bbr grammar status` as the SPEC section "Commands" describes it, with the license of each parser.
  Add the verb to `skills/bbr/VERBS.md`.
- The TUI shows plain text for a File whose Grammar is not ready. Ticket 05 adds the Spans later.

## Check

- `zig build test` passes. Check the exit code.
- The build step `test-grammar-libraries` of ticket 03 also builds an `embedded` capture dump.
  The step runs it with an empty temporary `XDG_CACHE_HOME` and highlights one fixture per BuiltInGrammar.
  The output must equal the output of the `linked` capture dump.
- Loader tests run in `zig build test` with a temporary store and package folder, the fixture table, and the counting open function:
  - An empty store gets `file_name` with mode 0600 in a folder with mode 0700, and the state becomes `ready`.
  - A store file with one changed byte is replaced by an unpack. The state becomes `ready`, and no open ran on the changed file.
  - A package file with one changed byte is skipped. The loader uses the store, and the package file stays as it was.
  - A good package file is used, and the store stays empty.
  - After an unpack, a store file of another digest for the same Grammar with a modification time 31 days old is deleted. One 29 days old stays. A file of another Grammar stays.
  - A `.partial-` file 2 hours old is deleted after an unpack. One 1 minute old stays.
  - No cache home and no package file give `failed(no_store)`. A `passive` request then starts nothing. An `open` request starts a new attempt.
  - A `deinit` during an unpack returns, and the store keeps no `file_name` with wrong bytes.
  - Ten concurrent requests for one Grammar start one loader task.
- A test checks that a highlight of a Grammar that is not ready returns no Spans and sets its bit in `awaiting`.
- A test checks that a Markdown File keeps its host Spans when the Grammar of a fence is not ready.
- A CLI test checks that `bbr grammar status` prints `not unpacked`, then `unpacked` after a load, then `damaged` after one byte changes.
  A package file with one changed byte prints `package damaged`.
- `tools/check_guard_mutations.py` gets an entry for the pin check before `dlopen`. The entry names the build step that runs the loader tests, and it fails when the check is removed.
- The entries `m27-lazy-reuse` and `m27-lazy-init` still match the code after this ticket and ticket 02. Update their snippets when the code moves.
- `python3 tools/check_agent_docs.py` and `python3 tools/check_xdg_reads.py` pass.
