# Upgrade to Zig 0.17.1

Status: needs-triage
Type: task
Blocked by: none

## Problem

bbr builds with Zig 0.16.0.
Zig 0.17.0 was released on 2026-10-01 and Zig 0.17.1 on 2026-11-02 ([download index](https://ziglang.org/download/index.json)).
The download index links 0.17.1 to the 0.17.0 release notes. I found no separate 0.17.1 notes.
The operator decided on 2026-12-12 to plan the upgrade as its own ticket.
The compile-speed note ranks it as change 6 ([compile-speed note](../../build-speed/research/andrew-kelley-compile-speed.md)).

This ticket plans the upgrade. It does not change code.
I did not run `zig build` with Zig 0.17.1.
Statements about the 0.17.1 standard library come from the 0.17.1 source tag on Codeberg ([`lib/std` at 0.17.1](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std)).

### What bbr gains

- `zig build` runs `build.zig` in a small configurer process. The maker process is built once for each Zig install, with optimizations ([Separate the Maker Process](https://ziglang.org/download/0.17.0/release-notes.html#Separate-the-Maker-Process-from-the-Configurer-Process)).
- `zig build` skips the configurer when the configuration cache is pure and the inputs did not change ([Configure Cache Poisoning](https://ziglang.org/download/0.17.0/release-notes.html#Introduce-the-Concept-of-Configure-Cache-Poisoning)). bbr runs `zig build` many times in CI and in its test scripts, so each call can save the configure time.
- Cache hits are 5 to 10% faster. The cache files use a binary format that is about 25% smaller ([Cache System Reworked](https://ziglang.org/download/0.17.0/release-notes.html#Cache-System-Reworked)).
- `addPassthruArgs()` keeps the run arguments out of the configuration. A change of `zig build run -- <args>` no longer rebuilds the build script ([Run Step: Passthru Args](https://ziglang.org/download/0.17.0/release-notes.html#Run-Step-Passthru-Args)).
- Incremental compilation works for "most projects targeting x86_64-linux" with `zig build -fincremental --watch` ([Incremental Compilation](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation)). The new ELF linker is "capable in practice of building the vast majority of Zig projects targeting x86_64-linux" ([ELF](https://ziglang.org/download/0.17.0/release-notes.html#ELF)). The compile-speed note cites a devlog entry that shows a project with C code and libc rebuilding in about 30 ms. In 0.16.0, the new ELF linker could not link libc, so bbr could not use this mode with a binary on Linux.
- The build system can track configure-time file and directory reads with `dependOnFileContents`, `dependOnFileMetadata`, `dependOnDirectoryContents`, and `dependOnDirectoryMetadata` (same section as the cache poisoning).
- LLVM 22.1.8 replaces the LLVM of 0.16.0. This covers Clang, libc++, and libc++abi ([LLVM 22](https://ziglang.org/download/0.17.0/release-notes.html#LLVM-22)). Effect on bbr compile time is not measured.

### What bbr does not gain

- No incremental linking on macOS. A new Mach-O linker is future work ([Incremental Compilation](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation)).
- No self-hosted aarch64 backend. "Progress towards this is blocked on Linker enhancements" ([aarch64 Backend](https://ziglang.org/download/0.17.0/release-notes.html#aarch64-Backend)). So `macos-aarch64`, `linux-aarch64`, and the local Apple silicon builds keep LLVM for Zig code.
- No CI gain from incremental compilation. Incremental compilation without `--watch` is future work (same section). Each CI run is one-shot.
- No faster release code. LLVM loop vectorization stays disabled in 0.17 ([Loop Vectorization Disabled](https://ziglang.org/download/0.17.0/release-notes.html#Loop-Vectorization-Disabled-to-Work-Around-Regression)).
- ZLS does not work with 0.17.0 because of the maker and configurer split ([Build Server Protocol](https://ziglang.org/download/0.17.0/release-notes.html#Build-Server-Protocol)). Editor support for contributors can get worse.

## What breaks

Counts come from `grep` on branch `build-speed` and on `origin/main` at commit `f27c2601`. They can change before the upgrade starts.

### `@cImport`

Zig 0.17.0 removes `@cImport`. It also deprecates `std.Build.Step.TranslateC` in favor of the `translate-c` package ([C Translation Moving to External Package](https://ziglang.org/download/0.17.0/release-notes.html#C-Translation-Moving-to-External-Package)).
`b.addTranslateC` still exists in the 0.17.1 `std/Build.zig`.

bbr has three `@cImport` blocks:

| File | Header |
| --- | --- |
| `src/persist/sqlite_store.zig` | `sqlite3.h` |
| `src/highlight/query_regex.zig` | `bbr_re2.h` |
| `src/highlight/query_predicates.zig` | `tree_sitter/api.h` |

Replace each block with a module from `b.addTranslateC` in `build.zig`, and import that module.
`b.addTranslateC` also works on Zig 0.16.0, so this step can land before the toolchain change (compile-speed note, change 5).

The `translate-c` package is the long-term path. Its `zig-0.17.x` branch has version 2.0.2 and depends on `arocc` ([translate-c `build.zig.zon`](https://codeberg.org/ziglang/translate-c/src/branch/zig-0.17.x/build.zig.zon)).
Two new Zig packages trip the `zig_packages` check from pull request 76 (see "THIRD_PARTY_NOTICES and the uucode licence pin"). Each one needs an entry and its licence. Triage must decide between `b.addTranslateC` now and the package now.

### Build API

| Change in 0.17 | bbr use | Source |
| --- | --- | --- |
| `b.args` is gone. Use `run.addPassthruArgs()`. | 10 `if (b.args) \|args\| ... .addArgs(args)` lines in `build.zig` | [Run Step: Passthru Args](https://ziglang.org/download/0.17.0/release-notes.html#Run-Step-Passthru-Args) |
| `b.build_root` (Directory) becomes `b.root` (Path). | 2 uses. `runGit` passes `b.build_root.path` to `git -C`. The test script scan opens `tests` through `b.build_root.handle`. | [Build System](https://ziglang.org/download/0.17.0/release-notes.html#Build-System) |
| `OptimizeMode` becomes `Optimize`. The tags become `debug`, `safe`, `fast`, and `small`. A `==` against an old tag name does not compile. | `build.zig` compares `optimize == .Debug` for `bench_optimize`. `src/diagnostics.zig` compares `builtin.mode == .Debug`. | [Rename lang.OptimizeMode](https://ziglang.org/download/0.17.0/release-notes.html#Rename-codelangOptimizeModecode-to-codelangOptimizecode) |
| `@typeInfo` returns struct-of-arrays. `Struct`, `Enum`, and `Union` have `field_names` and `field_types` or `field_values`, not `fields`. | `addTreeSitter` loops over `@typeInfo(...).@"struct".fields` | [Struct-Of-Arrays Style](https://ziglang.org/download/0.17.0/release-notes.html#Struct-Of-Arrays-Style-for-codestdlangTypecode) |
| `runAllowFail` is deprecated in favor of `runFallible`. | `runGit` | 0.17.1 `std/Build.zig` |
| `addArtifactArg` and `addDirectoryArg` are deprecated in favor of the `...Arg2` forms. `addFileArg` and `addOutputFileArg` still exist. | 23 `addArtifactArg` and `addDirectoryArg` calls on `build-speed` | [Build System](https://ziglang.org/download/0.17.0/release-notes.html#Build-System), 0.17.1 `std/Build/Step/Run.zig` |
| `Fmt` step `paths` become `LazyPath` lists through `b.pathList`. | 1 `b.addFmt` call | [Fmt Step: Options](https://ziglang.org/download/0.17.0/release-notes.html#Fmt-Step-Options) |

`addPassthruArgs()` marks the Run step as having side effects, so it disables caching of that step (0.17.1 `std/Build/Step/Run.zig`).
Check that no cacheable check step from the `build-speed` ticket gets `addPassthruArgs()`.

### Configure cache poisoning

The configuration cache helps only when the configure logic is pure.
`build.zig` does work at configure time that the cache does not see:

- `resolveVersion` runs `git log`, `git rev-parse`, `git for-each-ref`, and `git status` through `runGit`.
- On a macOS host, `build` runs `xcrun --show-sdk-path` through `b.run`.
- The test script scan lists the `tests` directory to make one Run step for each test script.
- `resolveVersion` and the CLI tests read environment variables, such as `SOURCE_DATE_EPOCH` and `PATH`.

In the 0.17.1 source, `findProgram` calls `poisonCache()`. `b.run`, `runFallible`, and `runAllowFail` do not.
So the risk is not lost caching. The risk is a stale configuration. A cached configuration can keep the version line of an old commit, and it can miss a new test script.
I did not confirm whether the configuration cache keys on environment variables.

Fixes to decide in triage:

- Version. Call `b.graph.poisonCache()` in `resolveVersion` when it runs `git`. Or move the Git queries into a Run step at make time. Poisoning gives up the configuration cache for every build that has no explicit version metadata.
- Test scan. Call `b.dependOnDirectoryContents` on `tests`.
- `xcrun`. Accept the risk, poison the cache on macOS, or track the SDK path with `dependOnFileMetadata`.
- `zig build --cache-poison=disallowed` panics at each poisoning call ([Configure Cache Poisoning](https://ziglang.org/download/0.17.0/release-notes.html#Introduce-the-Concept-of-Configure-Cache-Poisoning)). Use it to find the calls.

### Run step response files

The 0.17.0 notes list a regression. "The separation of maker process and configurer process breaks response file use cases for std.Build.Step.Run" ([Notable Regressions](https://ziglang.org/download/0.17.0/release-notes.html#Notable-Regressions), issue 36444).
`build.zig` passes no `@file` argument to a Run step. The notices step on `origin/main` passes a long argument list. Whether bbr meets this regression is not confirmed. Watch for it in step 5.

### Language and standard library

| Change in 0.17 | bbr use | Effect | Source |
| --- | --- | --- | --- |
| `std.meta.fields` is a `@compileError`. | 8 lines in 6 files under `src/tui` and `src/highlight` | Compile error | 0.17.1 `std/meta.zig` |
| `@typeInfo(...).@"struct".fields` and `.@"enum".fields` are gone. | 13 lines in `src/tui/presentation.zig`, `src/tui/presentation_runtime.zig`, `src/diagnostics.zig`, and `src/bitbucket/client.zig` | Compile error | [Struct-Of-Arrays Style](https://ziglang.org/download/0.17.0/release-notes.html#Struct-Of-Arrays-Style-for-codestdlangTypecode) |
| Array multiplication `a ** n` is removed. Use `@splat`. | 22 lines in 9 files under `src` | Compile error | [Array Multiplication Syntax Removed](https://ziglang.org/download/0.17.0/release-notes.html#Array-Multiplication-Syntax-Removed) |
| `EnumSet.initEmpty` is removed. Use `.empty`. | 6 calls | Compile error | [Deprecations](https://ziglang.org/download/0.17.0/release-notes.html#Deprecations) |
| `@hasDecl` returns `true` only for public declarations. | A test helper in `src/tui/presentation.zig` checks `@hasDecl(Case, ...)` for `initWithLocks`, `empty_queue`, `done`, `quiet_fallbacks`, `showsFailure`, and `messages`. The file declares 29 of these without `pub`. | No compile error. The helper skips those branches, and the tests can pass without testing anything. | [@hasDecl Returns true Only for Public Declarations](https://ziglang.org/download/0.17.0/release-notes.html#codehasDeclcode-Returns-codetruecode-Only-for-Public-Declarations) |
| `std.meta.fieldInfo` is deprecated. Its result has `attrs` for the default value. | 1 call with `.defaultValue()` in `src/tui/presentation.zig` | Check that it compiles | 0.17.1 `std/meta.zig` |
| `@bitCast` changes for arrays and vectors and rejects `extern struct`. | 4 calls. They cast integers and packed structs. | Expected no change. Audit them. | [@bitCast changes](https://ziglang.org/download/0.17.0/release-notes.html#codebitCastcode-changes) |

These deprecations still compile in 0.17.1. They can move to a follow-up ticket:

- `std.fmt.allocPrint`, 221 calls. Use `allocator.print` ([fmt.allocPrint moved](https://ziglang.org/download/0.17.0/release-notes.html#codefmtallocPrintcode-moved-to-codememAllocatorcode)).
- `std.builtin`, 26 uses. Use `std.lang` ([Deprecations](https://ziglang.org/download/0.17.0/release-notes.html#Deprecations)).
- `@import("builtin").os` and `.cpu`, 10 uses in `src` and `tests`. Zig 0.18.0 removes them ([@import("builtin") Deprecations](https://ziglang.org/download/0.17.0/release-notes.html#importbuiltin-Deprecations)).
- `getLastOrNull`, 3 calls. Use `last` ([ArrayList](https://ziglang.org/download/0.17.0/release-notes.html#ArrayList)).
- `std.meta.fieldNames`, 1 call.

The compiler can find more breakage than this list. The list covers only the 0.17.0 notes that I checked with `grep`.

### Dependencies

`build.zig.zon` pins `vaxis` at `ca781b3c` and `zf` at `c35c421f`. vaxis pins `zigimg` at `d695acd9` and `uucode` at `2826a37a`. All four declare `minimum_zig_version = "0.16.0"`.

| Package | Candidate for 0.17 | Evidence | Status |
| --- | --- | --- | --- |
| vaxis | Branch `zig-0.17`, head `30c30956` (2026-10-12). It pins `zigimg` `734fa919` and `uucode` `1fb73433`. | `minimum_zig_version = "0.17.0"` ([libvaxis `zig-0.17` `build.zig.zon`](https://github.com/rockorager/libvaxis/blob/zig-0.17/build.zig.zon)) | 0.17.0 confirmed by the manifest. 0.17.1 not confirmed for this branch. |
| vaxis | Branch `main`, head `b8dcc6fd` (2026-12-12). It pins only `uucode` `1fb73433`. Commit `881da784` dropped zigimg. | `minimum_zig_version = "0.17.0"`. The test workflow uses Zig 0.17.1 ([libvaxis `test.yml`](https://github.com/rockorager/libvaxis/blob/main/.github/workflows/test.yml)). | 0.17.1 confirmed by CI |
| zf | Branch `main`, head `e00f9e97` (2026-10-04, "update to Zig 0.17"). It pins vaxis `6fd944a2` as a lazy dependency. | `minimum_zig_version = "0.17.0"`. The test workflow uses Zig 0.17.0 ([zf `tests.yml`](https://github.com/natecraddock/zf/blob/main/.github/workflows/tests.yml)). | 0.17.0 confirmed. 0.17.1 not confirmed. |
| zigimg | `734fa919` through vaxis `zig-0.17`. Tag `zigimg_zig_0.17.0` exists. | `minimum_zig_version = "0.17.0"` on `master` and on the tag. The CI uses Zig 0.17.0 ([zigimg `main.yml`](https://github.com/zigimg/zigimg/blob/master/.github/workflows/main.yml)). | 0.17.0 confirmed. Not needed with vaxis `main`. |
| uucode | `1fb73433` ("Migrate to Zig 0.17") through vaxis | `minimum_zig_version = "0.17.0"` on `main`. The latest `main` commit is "mise: use zig 0.17.1" ([uucode `build.zig.zon`](https://github.com/jacobsandlund/uucode/blob/main/build.zig.zon)). | 0.17.0 confirmed. 0.17.1 likely, not confirmed for `1fb73433`. |

bbr does not use the vaxis image API.
So vaxis `main` after `881da784` is an option. It removes zigimg from the build.
Triage must choose between the `zig-0.17` branch and `main`.

### THIRD_PARTY_NOTICES and the uucode licence pin

Pull request 76 (`origin/main` commit `f27c2601`) added `zig build notices`.
Read `.scratch/m27-zig-builtin-grammar/issues/16-add-the-zig-package-licences-to-third-party-notices.md` on `origin/main` for the decision.
Three parts of it fail the build when the dependencies change:

- `vendors/uucode/manifest.zig.zon` holds the uucode commit `2826a37a`, the package hash `uucode-0.2.0-ZZjBPlK5...`, and a SHA-256 for `licenses/LICENSE_Bjoern_Hoehrmann` and `licenses/LICENSE_unicode`. `addNotices` in `build.zig` adds a `b.addFail` step to `test` and `notices` when the resolved uucode hash differs from `.package_hash`. vaxis for 0.17 pins uucode `1fb73433` with hash `uucode-0.2.0-ZZjBPm6F...`. So `zig build test` fails until the manifest changes.
- `requireListed` fails `test` and `notices` when bbr or a listed package has a Zig dependency that `zig_packages` does not list. The `translate-c` package and its `arocc` dependency trip it.
- `zig_packages` lists `zigimg` with parent `vaxis`. With vaxis `main`, vaxis has no `zigimg` dependency. Then `lazyDependency("zigimg")` panics with "no dependency named" (0.17.1 `std/Build.zig`). Remove the entry in that case.

The two uucode licence files have the same Git blob IDs at `2826a37a` and `1fb73433` (GitHub contents API). So their text and SHA-256 do not change.
The uucode `.paths` at `1fb73433` still leave out `licenses/`. So bbr still vendors the files.
Update `.commit` and `.package_hash` in the manifest. Keep the files and the SHA-256 values. `tests/third_party_notices.zig` checks the SHA-256 of each vendored file.

`addNotices` also uses `has_side_effects`, `addOutputFileArg`, `addOptions`, `pkg_hash`, and `available_deps`. These names exist in the 0.17.1 source.

### Toolchain pins and documents

- `.github/workflows/ci.yml` line 59 and `.github/workflows/release.yml` lines 61 and 102 set `step-security/setup-zig` to `version: 0.16.0`.
- `build.zig.zon` sets `minimum_zig_version = "0.16.0"`.
- `build.zig` lowers the macOS minimum to 15 for a native macOS 26 host because "Zig 0.16 cannot build its bundled libc++ for a macOS 26 minimum". Zig 0.17 ships LLVM 22.1.8 libc++ and macOS 27.0 headers ([macOS 27.0 Headers](https://ziglang.org/download/0.17.0/release-notes.html#macOS-270-Headers)). Whether 0.17.1 fixes the libc++ build is not confirmed. Keep the workaround until a test shows that it is not needed.
- The `zig` skill says Zig 0.16.0. `.claude/skills` is a link to `.agents/skills`, so one set of files changes. The files are `.agents/skills/zig/SKILL.md` (description and title), `stdlib.md` (lines 3, 10, and 59), and `build-performance.md` (line 21, the libc++ note). Check each recorded API against the 0.17.1 source. Do not only change the version number.
- `.agents/skills/verify-bbr/SKILL.md` line 14 names Zig 0.16.0.
- `README.md` line 25 names Zig 0.16.0.
- `.opencodereview/build_rules.py` lines 8 and 63 name Zig 0.16. Run `python3 .opencodereview/build_rules.py` to write `rule.json` again. `tools/check_review_rules.py` rejects a stale `rule.json`.
- `AGENTS.md` does not name a Zig version.
- Old tickets under `.scratch/` name Zig 0.16.0 as a record of their run. Do not change them.

## Order of work

1. Merge the `build-speed` work into `main`. Record the CI time of each test job on `main` as the baseline. Check that the four times are in this ticket.
2. On Zig 0.16.0, replace the three `@cImport` blocks with `b.addTranslateC` modules. Check that `zig build test` passes on Zig 0.16.0.
3. On Zig 0.16.0, make the source changes that both versions accept. Use `@splat` for the 22 array multiplications. Add `pub` to the 29 test case declarations that `@hasDecl` reads. Check that `zig build test` passes on Zig 0.16.0 and that each `@hasDecl` branch still runs.
4. Install Zig 0.17.1 locally. Change `minimum_zig_version` to `0.17.1`. Pin vaxis and zf for 0.17 with `zig fetch --save`. Update `vendors/uucode/manifest.zig.zon` and `zig_packages`. Check that `zig build notices` writes `zig-out/THIRD_PARTY_NOTICES` with each package licence once.
5. Fix `build.zig` for the 0.17 build API. Replace the 10 `b.args` lines with `addPassthruArgs()`, `b.build_root` with `b.root`, the `.Debug` comparison, the `@typeInfo` field loop, and `runAllowFail`. Check that `zig build --help` lists every step.
6. Make the configure logic pure, or poison the cache where it must. Check with `zig build --cache-poison=disallowed`. Then commit a change and check that `zig build version` prints the new commit. Add an empty test script and check that `zig build test` runs it.
7. Fix `src` and `tests` until `zig build test` compiles. Start with the table in "Language and standard library". Check that `zig build test` passes.
8. Audit the 4 `@bitCast` calls and the `std.meta.fieldInfo` call. Check that the tests that cover them pass.
9. Build on a native macOS 26 host without the macOS minimum workaround. Remove the workaround only when the build and the tests pass. Update `build-performance.md` to match.
10. Change `version: 0.16.0` to `version: 0.17.1` in `ci.yml` and `release.yml`. Check that all four CI test jobs and a release dry run pass.
11. Update the `zig` skill, the `verify-bbr` skill, `README.md`, and `.opencodereview/build_rules.py`, and write `rule.json` again. Check that `grep -rn "0\.16"` finds only old tickets and research notes.
12. Rerun CI twice on the same commit. Record the time of each job. Check that the numbers are in this ticket.
13. Optional. Open a follow-up ticket for the deprecations that still compile.

## Acceptance criteria

- [ ] The CI time of each test job is recorded before and after the upgrade. The baseline is `main` after the `build-speed` work merges, because that work changes the times. For reference, the rerun of pull request 76 (run 48958436696) took 35 minutes for `linux-x86_64`, 43 minutes for `macos-x86_64`, 16 minutes for `linux-aarch64`, and 20 minutes for `macos-aarch64`.
- [ ] No test job takes longer after the upgrade, or the ticket records the cause.
- [ ] `zig build test` passes on Zig 0.17.1 on macOS aarch64 and in all four CI jobs.
- [ ] `zig fmt --check src build.zig tests` passes with Zig 0.17.1.
- [ ] `python3 tools/check_agent_docs.py` passes.
- [ ] `tools/check_guard_mutations.py` passes. Each guard mutation still fails the suite.
- [ ] No `@cImport` remains in `src`.
- [ ] `zig build notices` writes each Zig package licence once. The uucode manifest names the uucode commit and package hash that vaxis pins.
- [ ] Each `@hasDecl` branch in the presentation test helper runs on Zig 0.17.1.
- [ ] A second `zig build` with no change skips the configurer, or the ticket names each call that poisons the cache.
- [ ] `zig build version` prints the current commit after a new commit.
- [ ] CI, release, `build.zig.zon`, the skills, `README.md`, and the review rules name Zig 0.17.1.

## Sources

- [Compile-speed note](../../build-speed/research/andrew-kelley-compile-speed.md)
- [CI timeout ticket](../../build-speed/issues/01-bring-ci-test-jobs-under-the-timeout.md)
- [Zig 0.17.0 release notes](https://ziglang.org/download/0.17.0/release-notes.html)
- [Zig download index](https://ziglang.org/download/index.json)
- [Zig 0.17.1 standard library source](https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std), with `std.zig`, `lang.zig`, `meta.zig`, `fmt.zig`, `enums.zig`, `array_list.zig`, `Build.zig`, and `Build/Step/Run.zig`
- [translate-c `zig-0.17.x`](https://codeberg.org/ziglang/translate-c/src/branch/zig-0.17.x)
- [libvaxis](https://github.com/rockorager/libvaxis), with `build.zig.zon` on `main`, `zig-0.17`, and `zig-0.18`, commit `881da784`, and the workflows on `main`
- [zf](https://github.com/natecraddock/zf), with `build.zig.zon` and `tests.yml` on `main`
- [zigimg](https://github.com/zigimg/zigimg), with `build.zig.zon` on `master` and tag `zigimg_zig_0.17.0`, and `main.yml`
- [uucode](https://github.com/jacobsandlund/uucode), with `build.zig.zon` on `main`, `zig-0.16`, `zig-0.18`, and commit `1fb73433`, and `licenses/` at `2826a37a` and `1fb73433`
- `origin/main` at `f27c2601`, with `build.zig`, `vendors/uucode/manifest.zig.zon`, `tools/third_party_notices.py`, `tests/third_party_notices_test.py`, `tests/third_party_notices.zig`, and ticket 16 of `m27-zig-builtin-grammar`
