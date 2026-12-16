# 04: Unpack and load GrammarLibraries

Status: resolved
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

## Comments

Measurements, 2026-12-13, on the host of [measurements.md](../measurements.md) (Apple M5 Pro, 18 cores, macOS 27.2.1, Zig 0.16.0), commit `d81ca371`.
The builds are ReleaseSafe with the defaults of PR #81: the baseline CPU and a stripped bbr executable.
The load average was between 2.7 and 5.0 from other agents.

- A `linked` `macos-aarch64` executable is 57,161,568 bytes. An `embedded` executable is 9,858,688 bytes, 17.2% of `linked`.
  Ticket 03 measured 10,930,784 bytes for `embedded` before PR #81, not stripped and with the native CPU.
  `nm` on the `embedded` executable finds no `tree_sitter_sql`.
- First use of `sql`: a temporary patch of the `embedded` capture dump timed `wait(.sql)` alone, from the request to `ready`, with the awake clock. The patch is not committed.
  The fixture is one SQL line. Each run is a new process. The runs alternated between a cold store (a new empty `XDG_CACHE_HOME`) and a warm store (the file is in the store from an earlier process).
  Every run printed the same 12 output lines, and each cold store held exactly one file afterwards, `bbr-grammar-sql-c2c07369d3c458fc.dylib` with 11,790,728 bytes, mode 0600, in folders with mode 0700.

  | Store | Run | Median | Range | Samples |
  | --- | --- | --- | --- | --- |
  | Cold: decode, write, check, `dlopen` | 1, commit `01381ade` | 131.3 ms | 122.0 to 151.7 ms | 7 |
  | Cold | 2, commit `d81ca371` | 148.9 ms | 124.3 to 189.1 ms | 7 |
  | Warm: read and check, `dlopen` | 1 | 5.4 ms | 5.0 to 51.1 ms | 7 |
  | Warm | 2 | 5.8 ms | 5.0 to 57.7 ms | 7 |

  The cold value matches the spike median of 148 ms in [measurements.md](../measurements.md). The spike found that the first `dlopen`, the symbol lookup, and the call took 113 ms and the decode 27 ms. I did not profile this build, so that split is an inference from the spike.
  The warm value is the read and SHA-256 of 11.8 MB plus a `dlopen` of a file that the page cache holds. 3 of 14 warm samples took about 51 to 58 ms. A guess is a cold page cache or the load of other agents. I did not find the cause.
  The ranges of the two cold runs overlap from 124 to 152 ms. So the difference of the medians is noise, not a change of the code.
- `zig build test-grammar-libraries -Doptimize=ReleaseSafe` with the measuring patch failed with `component.tsx has no captures`, because the patch waits only for `sql`. So the delivery checker fails when a GrammarLibrary is not ready. Without the patch the step passes.

OCR round 1, 2026-12-13, on `b7f85e35..770effdb`:

- Fixed: the temp store checked the root and its two folders, but not the folders above the root. `dlopen` gets a path, so another user who can write a parent folder could rename the root. Each folder above the real root now follows the rule of the root. Guard `m33-temp-store-ancestors`.
- Fixed: the age rule of another process could delete a store file between the pin check and the `dlopen`. The loader now sets the modification time after the pin check and before the open.
- Fixed: the listener ran under the state mutex. It now runs under its own mutex, after the state change.
- Dismissed, operator question 1: the `dlerror` text and the errno name do not reach the diagnostic log. The log takes only closed causes. It forbids free text and paths, and `dlerror` text holds paths.

OCR round 2, 2026-12-13:

- Fixed: `finish` unlocked the state before it took the listener mutex, so a stale `failed` event could follow a `ready` event. `finish` now takes the listener mutex first.
- Fixed: the store folders had no owner, mode, or symlink check. `grammar-libraries` and `<target_name>` now follow the rule of the temp store folders. A failure gives `store_io`. Guard `m33-store-owner`.
- Fixed: the status path of the temp store came from the raw temp root, so it could differ from the load path. Both now come from the real root.
- Fixed: tests with a read-only `TMPDIR` skip for root. The `/tmp` test folders are cleaned up after a failure and before a rerun.
- Dismissed: the age rule of an old process can read an old modification time, and then delete a file of another digest that a new process just touched. The attempt then falls back to the next step, and the next opened File retries. It is rare and costs no safety.

OCR round 3, 2026-12-13:

- Fixed: another user who can write `<cache home>/bbr` or a folder above it could swap the checked store folders. `<cache home>/bbr` and each folder above its real path now follow the rule of the temp root, and `dlopen` gets a path built from that real path. Guard `m33-store-ancestors`.
- Fixed: `bbr grammar status` showed `usable` for a store that cannot be opened. It now shows `cannot be opened`.
- Fixed: `GrammarLibraries.init` caught `error.Canceled` in an `else` prong. It now names it and calls `recancel`.
- Fixed: the `Listener` doc says that the callback must not block and must not call `wait` or `setListener`. Ticket 05 installs it.
- Dismissed: `request` holds the state mutex while it starts a loader task. The mutex also guards the `std.Io.Group`, and the start does not wait for the task.

## Completion notes

2026-12-13, branch `m33-builtin-grammar-libraries`, commits `220c928a` to `d81ca371` and the commit of these notes.

### Data shapes

- `src/highlight/grammar_libraries.zig`: `Entry`, `Table` (`std.EnumArray(BuiltInGrammar, Entry)`), `Folders` (`package`, `store`, `temp_root`, `target_name`), `LibraryState`, `Failure`, `Foreign`, `FailureReason`, `Outcome`, and `Listener`, as the SPEC defines them.
- The lookup order is a table, `lookup_order = [_]Place{ .package, .store, .memory, .temp_store }`. One loop applies the stop rules of the SPEC section "Lookup order". So the order is one line, and the guard `m33-lookup-order` swaps that line.
- `src/highlight/grammar_library_os.zig`: `LoaderOs`, `OpenError`, `Diagnostic`, and `native()`. `native` is a function, because it reads `geteuid` at run time. The Linux Memory load takes the `memfd_create` syscall as a parameter.
- Status: `StoreStatus` (`usable`, `no_cache_home`, `forbids_exec`, `foreign`, `cannot_open`), `TempStoreStatus` (`usable`, `not_made`, `forbids_exec`, `foreign: Foreign`), and `FileStatus` with `FileState` (`package`, `store: StoreFile`, `package_damaged: StoreFile`).
- The core seam: `bbr.highlight.RequestKind` (`open`, `passive`), `GrammarSet = std.bit_set.IntegerBitSet(64)`, `Result.awaiting`, and `Highlighter.withRequestKind`.
- `src/highlight/grammar_library_delivery.zig` maps the generated table to `Table` at comptime and fails the build when a manifest symbol is not `tree_sitter_<name>`. It resolves `Folders` for `main` and the capture dump.

### Change

- `xdg.cacheHome` and `xdg.tempRoot`. `tools/check_xdg_reads.py` names `XDG_CACHE_HOME` and `TMPDIR`, and `presentation_adapter.zig` uses `tempRoot`.
- `GrammarLibraries` runs the lookup order of the SPEC on `std.Io.Group` tasks. A request never blocks. `wait` blocks. The pin check of a file reads it through the open folder fd. The Memory load checks the decoded bytes before `openMemory`.
- Beyond the SPEC text at the start of the ticket, after OCR: the store and the temp store check the folders above their real roots, the store checks the owner and mode of its folders, and the modification time is set before the open. The SPEC now says so.
- `BuiltInPackages.get(grammar, kind)` returns null for a Grammar that is not ready. The host Grammar then gives no Spans and sets its bit in `awaiting`. An injected Grammar keeps the host Spans and sets its bit.
- The File Enrichment of the opened File passes `open`. A speculative or Review Search Enrichment passes `passive`.
- `main` makes one `GrammarLibraries` in an `embedded` build. A `linked` build makes none. The capture dump waits for all 29 Grammars, so its Injections do not depend on timing.
- `bbr grammar status` prints the store line, the temp store line, and one line per BuiltInGrammar with the state, the sizes, the path, and the parser licence. It works without a data home. `skills/bbr/VERBS.md` lists it.
- `test-grammar-libraries` builds an `embedded` capture dump and an `embedded` bbr. `tools/check_grammar_library_delivery.py` compares the Captures of all 29 Grammars with the `linked` dump, with an empty cache home and with no cache home and an empty `TMPDIR`, and runs the `bbr grammar status` checks of the ticket.
- The loader tests run in the step `test-grammar-library-loader`, which `zig build test` runs. Only that test artifact gets the path of the fixture library.

### Tests and fail-before proof

- xdg: 2 of 6 failed before the code, with `expected: <tmp path>, found: /tmp` for the temp root.
- Loader: 41 of 56 failed against stubbed bodies, for example `expected ready, found .{ .failed = .{ .store = .no_store, ... } }`.
  "a deinit during an unpack" passed against the stub, so it now waits for the `.partial-` file before the `deinit`. "the native openFile keeps the dlerror text" passed, because its code was real from the start. "status lines use the words of the SPEC" was written after the code.
- The integration tests failed to compile before the seam change (`use of undeclared identifier 'GrammarSet'`, and a vtable with 6 arguments instead of 7). `bbr grammar status` without a data home failed with `NoDataHome`. The request-kind forwarding and the licence test have no separate fail-before run.
- OCR fixes: each new test failed first. The ancestor test of the temp root failed with `expected .foreign, found .not_made`. The listener test failed with "the listener call blocks on the state mutex". The listener order test failed at `expect(state(.javascript) == .loading)`. The store folder tests failed because the attempt returned `ready`. The store ancestor test failed with `found .{ .ready = ... }`. The `cannot be opened` test failed with `found .usable`.
- The Linux-only loader tests (memfd, `/proc` noexec) passed in a Linux arm64 container and a Linux x86_64 container. CI runs them on the Linux runners through `zig build test`.

### Guard entries

Each entry was proved with `python3 tools/check_guard_mutations.py --only <id> --jobs 1` after the last change, and each reported `caught`.

| Entry | Mutation | Test that fails |
| --- | --- | --- |
| `m33-pin-before-open-file` | Remove the pin check before `openFile` | "a damaged store file is replaced and never opened" |
| `m33-pin-before-open-memory` | Remove the pin check before `openMemory` | "an unpack_mismatch ends the attempt before the Memory load and the temp store" |
| `m33-temp-store-owner` | Remove the owner check of the temp store | "a temp store folder of another owner gives temp_store_foreign with .owner" |
| `m33-temp-store-ancestors` | Remove the check of the folders above the temp root | "a folder above the temp root that others can write without a sticky bit" |
| `m33-store-owner` | Open `<target_name>` of the store with no owner check | The 0755 and the symlink store folder tests |
| `m33-store-ancestors` | Remove the check of the folders above the store | "a folder above the cache home that others can write without a sticky bit" |
| `m33-lookup-order` | Swap the package folder and the store | "a good package file is used, and the store stays empty" |

`m27-lazy-reuse`, `m27-lazy-init`, and `m33-ready-after-prepare` got new snippets. These three and `m33-per-slot-lock`, `m33-one-preparation-lock`, and `m33-one-preparation-recheck` all reported `caught`.

### Verification

- `zig build test` through the slot script exited 0 at `d81ca371`.
- `zig build test-grammar-libraries` exited 0, Debug and ReleaseSafe.
- `zig fmt --check src build.zig tests`, `python3 tools/check_agent_docs.py`, and `python3 tools/check_xdg_reads.py` pass.

### Operator questions

1. The `dlerror` text and the errno name stay in the loader. The diagnostic log takes no free text. Ticket 05 can show them in the status message, or the SPEC can drop the sentence that puts them in the log.
2. A cache home or a temp root under a folder that its group can write, such as a home with mode 0775 under umask 002, now fails the folder rule. On Linux each process then takes the Memory load. On macOS bbr takes the temp store. The rule accepts no group write, so it does not trust a shared group.
3. The SPEC section "Loader states" does not say that the listener runs after the state change under its own mutex. Ticket 05 needs that order.
