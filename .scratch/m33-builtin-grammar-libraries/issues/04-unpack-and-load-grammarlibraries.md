# 04: Unpack and load GrammarLibraries

Status: ready-for-agent
Blocked by: 02, 03
Spec: [M33 SPEC](../SPEC.md)

## What to build

A reviewer runs an `embedded` build and opens a File.
bbr finds the GrammarLibrary of its Grammar in the package folder or the store, or unpacks it into the store.
It checks the file against the pin, loads it, and highlights with it.
A reviewer runs `bbr grammar status` and sees the state of each BuiltInGrammar.
Follow the SPEC sections "GrammarLibrary store", "Temp store", "Lookup order", "Load from memory", "Loader states", and "Highlighting result".

- Add `GrammarLibraries` in `src/highlight/` with the `LibraryState` union, the transitions, the locking, and the lookup order of the SPEC.
  A request never blocks and never reads the disk. `wait` blocks for CLI callers.
  `GrammarLibraries` compiles in both modes and takes its table and its `LoaderOs` as parameters, as the SPEC sections "Delivery" and "Load from memory" say.
  A `linked` executable creates no `GrammarLibraries` value.
- Add `RequestKind` and pass it from each Highlighting caller. The File Enrichment of the opened File passes `open`. Every other caller passes `passive`.
- Start each loader task in an `std.Io.Group` that `GrammarLibraries` owns. `deinit` cancels and awaits it.
- Add the term GrammarLibrary to the doc comments in `src/highlight/`.
- Add `cacheHome` to `src/xdg.zig`, and add `XDG_CACHE_HOME` to `tools/check_xdg_reads.py`.
- Add the temp root helper to `src/xdg.zig`: `$TMPDIR` when it is set, absolute, and a folder, else `/tmp`.
  Make `src/tui/presentation_adapter.zig` use it instead of its own `TMPDIR orelse "/tmp"`, and add `TMPDIR` to `tools/check_xdg_reads.py`.
- `GrammarLibraries` takes the store folder and the temp root as parameters. `main` resolves both. Tests pass temporary folders.
- Find the package folder from `std.process.executableDirPath`.
- Add `LoaderOs` and `LoaderOs.native`.
  `forbidsExec` reads `ST_NOEXEC` from `statvfs` on Linux and `MNT_NOEXEC` from `statfs` on macOS. The loader asks it for the store folder or its nearest existing parent, and for the checked temp store folder.
  `openMemory` is null on macOS.
  On Linux it follows the six steps of the SPEC section "Load from memory".
  It calls `std.os.linux.memfd_create` with `MFD_CLOEXEC | MFD_EXEC`, not `std.posix.memfd_create`, which hides the errno.
  It retries once without `MFD_EXEC` only after `EINVAL`.
  `EACCES` or `EPERM` give `memory_denied`, with no other retry.
  It writes all bytes and calls `dlopen("/proc/self/fd/<fd>", RTLD_NOW | RTLD_LOCAL)`.
  The memfd stays open until the process ends.
  Define `MFD_EXEC = 0x0010` locally, because Zig 0.16 std has no constant for it.
  Make the syscall a parameter of the Linux code, so a test can return each errno.
- Add the test helper of the SPEC section "Delivery" that writes an xz stream of uncompressed LZMA2 chunks, so the fixture table needs no `xz` program.
- Add the temp store with the six steps of the SPEC section "Temp store": the root rule, `mkdirat` and `openat` with `O_NOFOLLOW`, the owner and mode check, `forbidsExec`, file work through `openat` and `renameat`, and the `dlopen` path from `F_GETPATH` or `/proc/self/fd`.
  The folder is `bbr-grammar-libraries-<euid>`. It reuses the store code with another root.
  `LoaderOs.euid` gives the expected owner, so a test can name another user.
- Add `Failure` and `Foreign`, and change `LibraryState.failed` and the readiness event to carry `Failure`.
  Expose the store folder and the temp store folder of the process for the status message.
- Add `store_noexec`, `memory_denied`, and `temp_store_foreign` to `FailureReason`.
  Step 4 of the lookup order runs only after `no_store`, `store_noexec`, `store_io`, or `open_failed`, as the SPEC says.
  Step 5 runs after these reasons and after `memory_denied`. On macOS it follows step 3.
  `out_of_memory` ends the attempt at any step.
  The diagnostic log gets the reason and the error text of each step that failed.
- One function `finishLoad(handle)` looks up `tree_sitter_<name>` with `LoaderOs.lookup`, checks for a null `TSLanguage`, and checks the ABI version against the runtime.
  The file open and the Memory load both end in it.
- One function checks a file and opens it.
  It reads the file, compares its size and SHA-256 with the pin, then calls `LoaderOs.openFile` on the same path and `finishLoad`.
  `native.openFile` calls `std.c.dlopen` and copies the `std.c.dlerror` text into the `Diagnostic` on failure.
  `Installation.load` in `src/highlight/user_grammar.zig` shows the same steps for a UserGrammar.
  Every step of the lookup order uses this function, also right after an unpack.
  A successful load sets the modification time of a store file to now.
- The unpack streams `std.compress.xz.Decompress` into a `.partial-` file with mode 0600, in folders with mode 0700.
  It hashes the decoder output while it writes, as the SPEC section "Lookup order" says.
  It renames the file to `file_name`, then applies the age rule of the SPEC section "GrammarLibrary store".
- The Memory load decodes with the same decoder into memory and checks the size and the SHA-256 before `openMemory`.
- `BuiltInPackages.get` reads only a `ready` state.
  For a Grammar that is not ready, it makes a request and returns a value that says so.
  Then `highlightBuiltIn` and `appendLayer` set the bit of that Grammar in `awaiting`.
- Add `GrammarSet` and `awaiting` to the core `Result`, as the SPEC defines them.
- The capture dump and other CLI paths call `wait` before they highlight, so their output does not depend on timing.
- Add `bbr grammar status` as the SPEC section "Commands" describes it, with the store line, the temp store line, and the license of each parser.
  Add the verb to `skills/bbr/VERBS.md`.
- The TUI shows plain text for a File whose Grammar is not ready. Ticket 05 adds the Spans later.

## Check

- `zig build test` passes. Check the exit code.
- The build step `test-grammar-libraries` of ticket 03 also builds an `embedded` capture dump.
  The step runs it with an empty temporary `XDG_CACHE_HOME` and highlights one fixture per BuiltInGrammar.
  The output must equal the output of the `linked` capture dump.
- Loader tests run in `zig build test` with a temporary store and package folder, the fixture table, and the counting `LoaderOs`:
  - An empty store gets `file_name` with mode 0600 in a folder with mode 0700, and the state becomes `ready`.
  - A store file with one changed byte is replaced by an unpack. The state becomes `ready`, and no open ran on the changed file.
  - A package file with one changed byte is skipped. The loader uses the store, and the package file stays as it was.
  - A good package file is used, and the store stays empty.
  - After an unpack, a store file of another digest for the same Grammar with a modification time 31 days old is deleted. One 29 days old stays. A file of another Grammar stays.
  - A `.partial-` file 2 hours old is deleted after an unpack. One 1 minute old stays.
  - With `openMemory` null and a temp root that forbids executable mappings, no cache home and no package file give `failed(.{ .store = .no_store, .temp_store = .store_noexec })`. A `passive` request then starts nothing. An `open` request starts a new attempt.
  - A `deinit` during an unpack returns, and the store keeps no `file_name` with wrong bytes.
  - Ten concurrent requests for one Grammar start one loader task.
  - The fallback cases and the temp store cases of the SPEC section "Tests", with the counting `LoaderOs`.
- The OS tests of the SPEC section "Tests" run with `LoaderOs.native`: a Memory load of the fixture library on Linux, `forbidsExec` on `/proc` and a temporary folder, and the owner check on a folder and a symlink.
- On every runner, the build step `test-grammar-libraries` also runs the `embedded` capture dump with `XDG_CACHE_HOME` and `HOME` unset and `TMPDIR` set to an empty folder.
  Its output equals the `linked` capture dump.
  On Linux, `TMPDIR` stays empty, because the Memory load runs. On macOS, `TMPDIR` holds the temp store with 29 files.
- A test checks that a highlight of a Grammar that is not ready returns no Spans and sets its bit in `awaiting`.
- A test checks that a Markdown File keeps its host Spans when the Grammar of a fence is not ready.
- A CLI test checks that `bbr grammar status` prints `not unpacked`, then `unpacked` after a load, then `damaged` after one byte changes.
  On macOS only, with `XDG_CACHE_HOME` and `HOME` unset and `TMPDIR` set to an empty folder, it prints `temp unpacked` after a load, and the temp store line shows `usable`. On Linux the Memory load runs instead, so a loader test covers this state with the counting `LoaderOs`.
  A package file with one changed byte prints `package damaged`.
- `tools/check_guard_mutations.py` gets an entry for the pin check before `openFile`, one for the pin check before `openMemory`, and one for the owner check of the temp store. Each entry names the build step that runs the loader tests, and it fails when its check is removed. The entry for `openMemory` names the `unpack_mismatch` fallback test. The entry for the owner check names the `.owner` test.
- The entries `m27-lazy-reuse` and `m27-lazy-init` still match the code after this ticket and ticket 02. Update their snippets when the code moves.
- `python3 tools/check_agent_docs.py` and `python3 tools/check_xdg_reads.py` pass.
