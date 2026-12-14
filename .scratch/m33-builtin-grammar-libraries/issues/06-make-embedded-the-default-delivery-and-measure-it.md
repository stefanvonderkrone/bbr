# 06: Make embedded the default delivery and measure it

Status: resolved
Blocked by: 04, 05
Spec: [M33 SPEC](../SPEC.md)

## What to build

The release ships the small executable.
bbr unpacks a GrammarLibrary into the store on the first use of its Grammar.

- Make `embedded` the default of `-Dgrammar-delivery` for every target that the SPEC section "Delivery" allows.
  Every other target keeps `linked` as the default, so `zig build` still works there.
- Today `exe_tests` and about 20 other test artifacts use `exe.root_module`, and `test-user-grammar` runs the `exe` artifact.
  Give the tests their own `linked` root module and their own `linked` executable, so the new default does not reach them.
  Every test module keeps `linked`.
- `.github/workflows/release.yml` already runs `zig build -Doptimize=ReleaseSafe`, so it gets the new default with no change.
  Check that its archive step still packs only `bbr` and `THIRD_PARTY_NOTICES`.
- Every test that runs the `bbr` executable sets `XDG_CACHE_HOME` to a temporary folder, so no test writes into the user's cache.
  Add a check under `tools/` that fails when a file under `tests/` launches `bbr` and does not set `XDG_CACHE_HOME`, and run it in `zig build test`.
  Prove that it fails on one test file without the variable.
- Update `README.md` and `FEATURES.md`.
  Describe the store and its size, that deleting it is safe, the package folder and `-Dinstall-grammar-libraries=true` for packagers, `bbr grammar status`, and the `linked` build.
  Describe what bbr does when the store cannot load: the Memory load on Linux, then the temp store in `$TMPDIR` or `/tmp` on both OSes, then plain text with one status message.
  Say that bbr never uses a temp store folder that another user owns, and how to remove such a folder.
- Take the measurements of the brief that the spike could not take, and add them to [measurements.md](../measurements.md):
  - Executable size of `linked` and `embedded` for each of the four release targets, from cross builds on one host.
  - Time to first frame and time to first answered input, before and after. They must not change, because the loader runs only on use.
  - Time to the first Spans of a C++ File with an empty store, and with a store that holds the file.
    Split it into unpack, check, first open, and query preparation.
  - On Linux, the same with no cache home, so the Memory load runs. Split it into decode, check, memfd write and `dlopen`, and query preparation.
  - On macOS, the same with no cache home, so the temp store runs. Measure the first process and a second process, which must skip the unpack.
  - Steady-state Highlighting cost with the existing `bbr-bench` cases. It must not change.
  Follow the `benchmark-checklist` skill and explain each number.
- Operator decision, 2026-12-14: before `dlopen`, set the modification time of the store file only when it is older than 1 day.
  Ticket 05 measured that the touch on every load costs about 40 ms on each warm start on macOS (`dlopen` 38.5 ms with the touch, 0.3 ms without).
  The 30-day age rule stays safe, because a used file gets a new time at least once a day.
  Keep the guard against the age rule deleting a file in use, adapt it, and add a test with a clock seam that fails before the change.

## Check

- `zig build test` passes. Check the exit code.
- `zig build test-grammar-libraries` passes on the host.
- `zig build test --summary all` lists no step of the liblzma encoder. Check the exit code.
- A default `zig build -Doptimize=ReleaseSafe` on the host makes an `embedded` executable. With an empty `XDG_CACHE_HOME`, it opens a C++ File and shows plain text, then Spans.
  `bbr grammar status` then prints `unpacked` for `cpp` and `not unpacked` for a Grammar that no File used.
- The steady-state benchmarks differ from the `linked` build by less than their run-to-run range.
- The executable size on `macos-aarch64` is within 1% of the xz spike, 11,071,872 bytes, or the comments explain the difference.

## Comments

OCR round 1, 2026-12-14, on `8c14fd30..a8b061c5`:

- Fixed: `tools/check_test_cache_home.py` also counted `XDG_CACHE_HOME` in a comment. It now reads Python through `tokenize` and shell text without comments.
- Fixed: the `verify-bbr` skill named `-Dgrammar-delivery=embedded` as its example, which is now the default.
- Fixed: the names of the two touch tests. The README now names the status lines of a `linked` build.
- Dismissed: the README size, about 9.9 MB instead of about 57 MB. The ticket 06 measurements give 9,924,352 and 57,194,400 bytes.
- Dismissed: a check per launch instead of per file. `cli_env` adds the variable to every CLI check, so the file check covers only files that do not use it.
- Dismissed: the 60 s command timeout of the `verify-bbr` launch. A cold build of the default was already close to it before ticket 06, and a warm cache builds in seconds.

OCR round 2, 2026-12-14, on `8c14fd30..429857de`:

- Fixed: ADR-0020 kept the 5% archive shrink of the flate spike and the unstripped Linux executable. It now has the ticket 06 sizes.
- Fixed: README and ADR-0020 said that the age rule deletes files that no bbr used for 30 days. The rule reads the modification time, which a load refreshes once a day, so they now say so.
- Fixed: FEATURES.md now says "a dynamic glibc", as the README and `build.zig` do.
- Dismissed, nitpicks of the check: a variable only in a docstring, an apostrophe in a shell heredoc, and a missing `control.py`. No test under `tests/` has these shapes, and a move of `control.py` breaks the CI tests that call it.

OCR round 3, 2026-12-14, on `8c14fd30..fe734a1e`:

- Fixed in the docs, operator question: the age rule runs only for the Grammar that a process unpacks. So after an upgrade, the file of a Grammar that no later build unpacks stays. README, ADR-0020, and the SPEC said that the store holds only the builds of the last 30 days. They now describe the real rule and say that deleting the store removes old files. The rule comes from ticket 04. No code changed.
- Fixed: the doc comment of `applyAgeRule`, the comment of the touch, and the README sentence on the touch, which applies to store and temp store files only.
- Fixed: these notes said that the release step checks the Captures of the shipped executable. It checks its `bbr grammar status`. The Capture comparison uses the `embedded` capture dump.

## Completion notes

2026-12-14, branch `m33-builtin-grammar-libraries`, commits `ce15b4c6` to `feea838b`, the OCR round 3 commit, and the commits of these notes.

### Data shapes

- `LoaderOs.now`: the clock of the touch rule and of the age rule. `native()` reads the real clock, and the test `Counting` sets it.
- `FileCheck` is a union. `matches` holds the modification time from the stat of the pin check, so the touch rule needs no second stat.
- `Bbr` in `build.zig` holds what every bbr executable shares. `Bbr.executable(b, delivery)` makes the installed `exe`, the tests' `test_exe`, and the `embedded` exe of `test-grammar-libraries`. A delivery that matches `exe` reuses it, so no executable compiles twice.

### Change

- `-Dgrammar-delivery` defaults to `embedded` when `supportsGrammarLibraries` accepts the target, else to `linked`.
- Every test artifact and every test run uses `test_exe`, which is always `linked`. The steps `run` and `check-*` keep the installed `exe`.
  `zig build test` with the default, with `-Dgrammar-delivery=embedded`, and with `-Dgrammar-delivery=linked` runs the same 112 steps. No step names liblzma, `xz_pack`, `bbr-grammar-`, or the pack run.
- The operator decision of 2026-12-14: the loader sets the modification time of a store or temp store file before its open only when the file is older than 1 day. The SPEC says so.
- `tests/cli_env.py` adds a temporary `XDG_CACHE_HOME` to every CLI check. `tools/check_test_cache_home.py` fails for a file under `tests/` that launches `bbr` and does not set `XDG_CACHE_HOME`. It ignores comments. `zig build test` runs it.
  The first run found three gaps, which the same commit fixed: `tests/cli_env.py`, `tests/grammar_cli_integration.zig`, and `tests/validate_release.sh`.
- `release.yml` runs `zig build test-grammar-libraries -Doptimize=ReleaseSafe` before the release build. That step reuses the installed `exe` and runs its `bbr grammar status` checks with an empty cache home. Its Capture comparison uses the `embedded` capture dump of the same build. The archive still holds only `bbr` and `THIRD_PARTY_NOTICES`, and a default build installs nothing under `zig-out/lib`.
- `ci.yml` does not change. Its Linux "Build bbr" step now builds `embedded`. The `*_ci_test.py` files launch bbr through `control.py` of `verify-bbr`, which sets `XDG_CACHE_HOME`.
- `README.md` has the section "GrammarLibraries". `FEATURES.md` lists M33. The `verify-bbr` skill names `linked` as its example build argument.

### Tests and fail-before proof

- "M33 loader a store or temp store file used within the last day keeps its modification time" failed before the rule with `expected 1699913660000000000, found 1700000000000000000`.
- "M33 loader a store or temp store file older than 1 day gets the clock's time before its open" replaces the 31-day test of ticket 04. It could not compile before the clock seam. The guard `m33-touch-old-file` shows that it fails without the touch.
- `tests/check_test_cache_home_test.py` failed with `ModuleNotFoundError` before the tool. Its comment-only cases failed with `AssertionError: 0 != 1` before the comment fix.
- Without `XDG_CACHE_HOME` in `tests/grammar_cli_integration.zig`, the check exited 1 and named the file.

### Guard entries

| Entry | Mutation | Result |
| --- | --- | --- |
| `m33-touch-old-file` | Never touch | caught |
| `m33-touch-once-a-day` | Touch on every open | caught |
| `m33-pin-before-open-file` | New snippet for the changed switch | caught |

### Verification

- `zig build test` through the slot script exited 0 at `429857de`.
- `zig build test-grammar-libraries` exited 0, Debug and ReleaseSafe.
- A default `zig build -Doptimize=ReleaseSafe` makes an `embedded` executable of 9,924,352 bytes with no `tree_sitter_sql`.
  With an empty `XDG_CACHE_HOME`, the C++ File showed plain text and then Spans in 14 of 14 runs. `bbr grammar status` then printed `unpacked` for `cpp` and `not unpacked` for `sql`.
- `zig fmt --check src build.zig tests`, `python3 tools/check_agent_docs.py`, and the leak check pass.

### Measurements

[measurements.md](../measurements.md), section "Ticket 06: embedded default", holds the tables.

- Size, linked to embedded: `macos-aarch64` 57,194,400 to 9,924,352 bytes, `macos-x86_64` 57,320,621 to 10,576,303, `linux-x86_64` 57,719,912 to 11,072,248, `linux-aarch64` 57,070,240 to 9,901,048. The gzip size of the archive shrinks 23 to 24%.
- The Check asks for the `macos-aarch64` size within 1% of the spike, 11,071,872 bytes, or an explanation. It is 10.4% smaller. The strip of PR #81 explains it: the same build without the strip is 11,239,200 bytes, 1.5% above the spike. The stream sum equals the spike to the byte. That the remaining 167 KB is the loader and re-highlight code of tickets 04 to 06 is an inference.
- `zig build test` shows no measurable difference: cold 142.19 s before and 140.63 s after (medians, 5 and 4 runs, ranges overlap). Warm 74.39 s and 74.53 s (5 runs each, ranges overlap).
- A fresh ReleaseSafe build takes 5.6 s more (65.07 s against 59.43 s). The new release step adds 30.11 s.
- The time to the first frame and to the first answered input does not change. All ranges overlap.
- First Spans of the C++ File, small and large: cold 318.9 and 368.9 ms, warm 209.9 and 269.5 ms, `linked` 207.8 and 259.1 ms.
  The warm `dlopen` now takes 0.23 to 0.29 ms, against 38.5 ms in ticket 05. No warm run touched the file.
  Cold split: unpack 33 ms, pin check 2.5 ms, first `dlopen` 78 ms, query preparation 85 ms.
- macOS without a cache home: the first process unpacks into the temp store (`dlopen` 70.7 ms). The second process skipped the unpack in 7 of 7 pairs (`dlopen` 0.22 ms).
- Linux arm64 without a cache home, Memory load: decode 19.2 ms, pin check 13.3 ms, memfd write and `dlopen` 0.67 ms, query preparation 84.0 ms.
- The steady-state `bbr-bench` cases differ from `linked` by less than their run-to-run range in 13 of 13 cases.

### Follow-ups outside M33

- Operator question from OCR round 3: an old build's file of a Grammar that no later build unpacks stays in the store. The default is to keep the rule of the SPEC and to document it. Ask for a code change if the age rule must cover every `bbr-grammar-*` file of the folder on each unpack.

- The baseline `aarch64-linux` CPU has no `sha2` feature, so each Linux pin check runs SHA-256 in software, about 11 ms more per check of `cpp`. A run-time CPU check could remove it.
- A large warm File still gets its Spans 13.7 ms later than `linked`. A guess for the cause is the wait of the re-highlight for the first admission. Nothing probed it.
