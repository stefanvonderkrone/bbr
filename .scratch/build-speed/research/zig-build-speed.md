# Faster bbr builds with Zig 0.16

Research date: 2026-10-18

Status on 2026-12-06: changes 1 to 5 are still open on `main`. Three facts changed since the research date:

- `build.zig` now registers the test scripts in `addTestScripts`, so the change 2 snippet needs a rewrite. The baseline times do not include later steps.
- The version logic is in `build/version.zig`. The version identity script now runs 13 builds, not 15.
- `zig build test` compiles every benchmark executable. So change 4 does not speed up `zig build test`.

Status on 2026-12-12: branch `build-speed` applies changes 1, 2, 3 (as documentation), and 4. Change 5 stays research. The section "Measurements on 2026-12-12" has the new numbers. Ticket `.scratch/build-speed/issues/01-bring-ci-test-jobs-under-the-timeout.md` tracks the work.

This note answers one question: how can `zig build`, `zig build test`, incremental rebuilds, and CI run faster for bbr on Zig 0.16.0?
Each claim cites a source. The sources are the installed Zig 0.16.0 source, its release notes, a Zig issue, or a measurement in this note.

Source paths such as `std/Build/Step/Run.zig:707` refer to the `lib` directory of the installed Zig 0.16.0 toolchain (`zig env` prints it as `lib_dir`).
`zig env` reports version `0.16.0` and the native target `aarch64-macos.26.7.1`.

## Summary

| Rank | Change | Measured effect | Cost | Risk |
| --- | --- | --- | --- | --- |
| 1 | Make `tests/version_identity_test.sh` read the resolved version from a new `version` build step instead of compiling bbr about 15 times | Script: 148 s to 28 s on the local machine, with all assertions passing. In CI this script takes 7 min on three runners and 12 min on `macos-x86_64`. | One build step, about 15 changed script lines | Low. `zig build test` still checks `bbr --version` against the same string. |
| 2 | Give the Python CLI checks and the UserGrammar runs an exit-code check (`expectExitCode(0)`) | No-op `zig build test` without the two shell scripts: 20.4 s to 0.23 s. The steps also stop running one at a time. | 4 to 6 lines | Medium. A cached step does not see inputs that the build graph does not know about. |
| 3 | Pass a fixed `--seed` during local test loops | Unchanged unit test runs become cache hits. This saves about 13 to 15 s for each no-op run. | None (a command-line flag) | Low. No bbr test reads `std.testing.random_seed`. |
| 4 | Install `bbr-bench` from the default install step only in release builds | Clean Debug `zig build`: 26.5 s to 22.5 s. Rebuild after a core module edit: 15.8 s to 11.6 s. | 1 line | Low. `zig build bench` still installs the benchmark executable. |
| 5 | Add a compile-only step without binary output, and use it with `-fincremental --watch` | Time from save to compile result: about 1.75 s. A Debug exe rebuild takes 9 s. | About 5 lines | Medium. Incremental compilation is experimental in 0.16. |

Changes 1 and 2 together remove most of the wall time of `zig build test`.
Change 1 alone removes most of the CI time.

## Baseline

Machine: Apple M5 Pro, 18 cores, 64 GiB, macOS 26.7.1, Zig 0.16.0 from Homebrew.
The build lowers the native macOS deployment minimum to 15.0 (see `build.zig`), so the summaries show `native-macos.15.0`.
I used `/usr/bin/time -p` and report wall time.
For clean runs, I used temporary `--cache-dir` and `--global-cache-dir` values, so the real caches stayed in place.

| Command | Wall time |
| --- | --- |
| `zig build`, cold global and local caches | 30.3 s |
| `zig build`, warm global cache, cold local cache | 27.5 s (26.5 s in the source copy) |
| `zig build`, no-op | 0.21 to 0.25 s |
| `zig build` after a comment edit in `src/tui/theme.zig` | 9.0 s |
| `zig build` after a comment edit in `src/diff/model.zig` (core module) | 15.8 s |
| `zig build test`, no-op | 182 s |
| `zig build test --seed 1`, no-op | 169 to 174 s |
| `sh tests/version_identity_test.sh` alone | 148 s |
| Build runner compile (`zig build -l` with a cold local cache) | 3.4 s |

The clean `zig build` compiles two executables in parallel: `bbr` in Debug (17 s) and `bbr-bench` in ReleaseFast (21 s).

The no-op `zig build test --summary all` shows where the time goes:

| Step | Time | Cached on a no-op run |
| --- | --- | --- |
| `run sh` (`tests/version_identity_test.sh`) | 2 min | No |
| `run test` (exe module, 982 tests) | 12 to 13 s | No (random seed) |
| `run python3` (`tests/api_auth_cli_test.py`) | 11 s | No |
| `run exe grammar-cli-integration` | 5 to 6 s | No |
| `run sh` (`tests/release_validation_test.sh`) | 2 s | No |
| `run test` (core module, 320 tests) | 2 s | No (random seed) |
| Two other `run python3` steps | 1 s each | No |
| `run python3` (`tools/check_xdg_reads.py`) | 85 ms | No |

CI run 39118727872 (branch `command-palette`) took 16 min.
In each test job, the "Complete hermetic suite" step took most of the time:

| Runner | Job | Hermetic suite | `version_identity_test.sh` | Exe test compile |
| --- | --- | --- | --- | --- |
| `linux-x86_64` | 552 s | 496 s | 7 min | 18 s |
| `macos-aarch64` | 600 s | 525 s | 7 min | 35 s |
| `linux-aarch64` | 586 s | 515 s | 7 min | 33 s |
| `macos-x86_64` | 949 s | 771 s | 12 min | 1 min |

The data comes from `gh run view 39118727872` and the `--summary all` output in each job log.

## Measurements on 2026-12-12

### CI before the changes

The step times come from `gh run view <id> --json jobs`. The step breakdown comes from the `--summary all` output in each job log.
Times are in seconds.

| Run | Job | Total | RE2 wrapper | UserGrammar load | Hermetic suite | Guard mutations |
| --- | --- | --- | --- | --- | --- | --- |
| 48745567739 (`main`) | `linux-x86_64` | 1065 | 123 | 107 | 700 | not in CI yet |
| 48745567739 (`main`) | `macos-x86_64` | 2044 | 429 | 205 | 1342 | |
| 48942445766 (`main`) | `linux-x86_64` | 1872 | 124 | 104 | 703 | 813 |
| 48942445766 (`main`) | `macos-x86_64` | 2148 | 306 | 204 | 1542 | |
| 48951718270 (`main`) | `linux-x86_64` | 2461 | 155 | 137 | 986 | 1048 |
| 48951718270 (`main`) | `macos-x86_64` | 1518 | 13 | 65 | 1349 | |
| 48951718270 (`main`) | `linux-aarch64` | 1272 | 202 | 128 | 921 | |
| 48951718270 (`main`) | `macos-aarch64` | 1501 | 219 | 136 | 1106 | |
| 48958436696 (PR 76, rerun) | `linux-x86_64` | 2085 | 149 | 99 | 873 | 913 |
| 48958436696 (PR 76, rerun) | `macos-x86_64` | 2589 | 412 | 241 | 1861 | |
| 48958436696 (PR 76, rerun) | `linux-aarch64` | 952 | 17 | 35 | 874 | |
| 48958436696 (PR 76, rerun) | `macos-aarch64` | 1200 | 27 | 44 | 1060 | |

Inside the hermetic suite of run 48958436696:

| Job | `version_identity_test.sh` | 66 Python checks, one at a time | Benchmark compiles (ReleaseFast) | Exe test compile | Exe test run |
| --- | --- | --- | --- | --- | --- |
| `linux-x86_64` | 360 s | 243 s | 60 to 120 s each | 60 s | 60 s |
| `macos-x86_64` | 1260 s | 535 s | 60 to 360 s each | 360 s | 180 s |

The guard mutation check took 913 to 1048 s. Each of its 11 builds took 244 to 525 s, because each scratch copy compiled all C and C++ sources again (see "Guard mutations" below).

The CI cache did not help most runs.
`step-security/setup-zig` clears the cache when it passes `cache-size-limit` (2048 MiB).
The guard mutation builds grew the `linux-x86_64` cache to 7.3 GB, so the next run restored an empty cache.
`macos-x86_64` reached 2.4 GB in run 48951718270 and `linux-aarch64` 2.3 GB in run 48958436696, so their next runs also start cold.
A cold cache costs about 100 to 400 s in the RE2 wrapper step alone, because that step compiles the C and C++ sources first.

### Local before and after

Machine: Apple M5 Pro, 18 cores. Other agents used the same machine during the runs, with load averages of 2 to 13. So treat the numbers as approximate.
Each row ran `zig build test` through a lock that allows two builds at once.

| Run | `main` (808b633b) | After change 1 and the benchmark check | After all changes |
| --- | --- | --- | --- |
| Cold local cache, warm global cache | 362.7 s | | 147.2 s |
| No-op, random seed | 364.5 s | | 70.0 s |
| No-op, `--seed 0` | | 30.8 s (before the version test was cached) | 4.5 s (before the release validation test was cached) |
| After a comment edit in `src/diff/model.zig` | | 169.1 s | 97.7 s |

| Change | Measurement | Before | After |
| --- | --- | --- | --- |
| 1. Version step | `sh tests/version_identity_test.sh` alone | 178.5 s | 29.9 s |
| Benchmark compile-only check (compile-speed note, rank 1) | Benchmark compiles after a core edit | 9 to 21 s each | 2 to 3 s each |
| Benchmark compile-only check | User CPU of `zig build test` after a core edit | 320 s | 262 s |
| 2. Cached, parallel checks | `zig build test` after a core edit | 168 s | 98 s |
| 2. Cached, parallel checks | No-op `zig build test` | 364 s on `main`. The gain also includes change 1. | 70 s |
| 3. `--seed 0` | No-op `zig build test --seed 0` | 70 s with a random seed | 4.5 s |
| 4. No `bbr-bench` in a Debug install | `zig build --summary all` | builds `bbr-bench` | does not build it |

The no-op time with a random seed is now the exe unit test run (about 60 s, 1661 tests).
The `--seed 0` no-op time was the release validation test (3 s). After the first review round it is cached too.

### Change 2 as built

Every Python check, the CLI checks, the UserGrammar runs, and the two shell tests now call `expectSuccess` in `build.zig`.
It sets `expectExitCode(0)`, so the build runner captures the output and the steps run in parallel.
A per-script list of read files would go stale when a script changes.
So each check gets one file input, the digest that `tools/source_tree_digest.py` writes on each build in about 0.2 s.
The digest covers:

- the content of every file except `.git`, `.zig-cache`, `zig-out`, `zig-pkg`, and `__pycache__`,
- the output of `git ls-files -co --exclude-standard`, which the version identity test copies,
- the Zig, Python, and Git versions.

Any source change runs all checks again, in parallel.
`tests/release_validation_test.sh` reads Git metadata only in its own fixture repositories. It passed in a copy of the tree without `.git`.

Risks:

- A check that starts to read state that the digest leaves out, such as the HEAD commit of the checkout, stays cached when only that state changes. Such a check must not call `expectSuccess`.
- A changed global Git configuration does not invalidate a cached check. The environment variables are part of the key.
- Zig prints the captured stderr of a passing step with the label `failed command:`. The unit tests already did this. The `Build Summary` line is the result.
- `tools/check_benchmark_builds.py` is a regular-expression check on `build.zig`. The new `addBenchmark` still satisfies it.
- The test step checks the benchmarks with `-fno-emit-bin`, so it no longer catches code generation or link errors in them. The CI jobs `linux-x86_64` and `macos-aarch64` run `zig build build-benchmarks`, one for each linker. The release workflow still links `bbr-bench` on all four targets.

### Guard mutations

The Zig cache keys each C and C++ object by its source path.
`tools/check_guard_mutations.py` created each scratch copy in a new temporary directory, so each of the 11 builds compiled SQLite, tree-sitter, RE2, and Abseil again.
After one scratch build, 155 cache manifests named the scratch path of `vendors/`.
Each worker now reuses one scratch path under `.zig-cache/guard-mutations/<slot>`. `--jobs` sets the number of workers (default 2). A lock file for each slot keeps a second run of the tool on other slots. Each build runs in its own process group with a 30-minute timeout. A timeout or an interrupt stops the group, so no build runner keeps writing into a slot.

| Run (local) | Wall time | User CPU |
| --- | --- | --- |
| Old tool, `--only m27-capture-clip` (2 builds) | 48.0 s | 188 s |
| New tool, all 10 mutations, 2 workers, fresh slots | 357.6 s | 663 s |
| New tool, all 10 mutations, 2 workers, reused slots | 343.8 s | 538 s |

Mutation `m27-lazy-init` takes 206 s alone, because its tests prepare every BuiltInGrammar. The other builds take 30 to 50 s.
A test entry that keeps the source unchanged still reports `SURVIVED` and exits 1.

The check now runs in its own CI job, `guard mutations (linux-x86_64)`, in parallel with the test jobs.
The job saves no cache. Each run adds about 11 test binaries, so a saved cache soon passes the size limit and takes quota from the test jobs.

### CI estimates after the changes

These are estimates from the step times above, not measurements. The pull request run gives the real numbers.

| Job | Before (run 48958436696) | Estimate | Why |
| --- | --- | --- | --- |
| `linux-x86_64` | 35 min | 10 to 13 min | No guard step. Version test about 1 min. Checks in parallel. No benchmark codegen. |
| `macos-x86_64` | 43 min | 18 to 24 min | Version test about 3 to 4 min instead of 21 min. Checks in parallel instead of 9 min. The cold exe test compile (6 min) and test run (3 min) stay. |
| `linux-aarch64` | 16 min | 8 to 10 min | Same reasons |
| `macos-aarch64` | 20 min | 9 to 12 min | Same reasons |
| `guard mutations (linux-x86_64)` | 15 to 17 min inside `linux-x86_64` | 10 to 15 min | Cold C and C++ compile once per worker, then about 11 Zig compiles and test runs on 2 workers |

`macos-x86_64` stays the longest job. Its runner is the slowest, and its cache often starts cold.

### CI after the changes

Pull request 79, run 48977324483 at commit `6a9beaf4`. All jobs passed. Times are in seconds.

| Job | Before (run 48958436696) | Total | RE2 wrapper | UserGrammar load | Hermetic suite | Build benchmarks | Guard mutations |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `linux-x86_64` | 2085 | 662 | 104 | 76 | 283 | 160 | |
| `macos-x86_64` | 2589 | 730 | 31 | 65 | 530 | | |
| `linux-aarch64` | 952 | 756 | 199 | 131 | 399 | | |
| `macos-aarch64` | 1200 | 777 | 25 | 41 | 660 | 2 | |
| `guard mutations (linux-x86_64)` | inside `linux-x86_64` | 740 | | | | | 724 |

Each job now takes 11 to 13 minutes. `macos-x86_64` dropped from 43 to 12 minutes.
The estimates above were close for the Linux jobs. They were too high for `macos-x86_64` (18 to 24 minutes estimated) because its cache started warm in this run.
`macos-aarch64` took 2 s to build the benchmarks. Its restored cache probably already held the benchmark binaries from an earlier run. I did not check this.
`linux-aarch64` probably started with a cold cache. Its RE2 wrapper step took 199 s, against 17 s in the warm rerun of PR 76.

### Open questions from 2026-12-12

1. A `-fno-emit-bin` compile still compiles the C and C++ sources of its module. On a cold cache, the `bbr-bench` check took 35 s and the `bbr-capture-dump` check 25 s, against 2 to 7 s for the benchmarks without C sources. Check modules without C sources would remove that cost. They need a second module graph for the benchmarks.
2. Should the test jobs prune their cache before the save, so a run stays below `cache-size-limit` and the next run starts warm?

## 1. Stop compiling bbr in the version identity test

### Finding

`tests/version_identity_test.sh` copies the source tree to a temporary directory and runs `zig build` 15 times.
It also sets `ZIG_LOCAL_CACHE_DIR` to a new temporary directory, so the first build starts with a cold local cache.
Each build installs the default artifacts, `bbr` and `bbr-bench`.
Most builds change the version string, and `build.zig` passes the version string to the exe module through `build_options`.
A changed options module makes the Zig compiler recompile the whole `bbr` module.
The script exists to test `resolveVersion` in `build.zig` end to end.
It reads the result through `bbr --version`.

A persistent `ZIG_LOCAL_CACHE_DIR` does not help.
Two runs with a fixed cache directory took 150.6 s and 151.6 s, against 148.2 s with the original script.

### Change

Add a step that installs the resolved version string without a compile:

```zig
const version_files = b.addWriteFiles();
const version_file = version_files.add("version", b.fmt("bbr {s}\n", .{version}));
const version_step = b.step("version", "Install the resolved version string");
version_step.dependOn(&b.addInstallFile(version_file, "version").step);
```

In the script, call `zig build --build-file "$tmp/git/build.zig" version` and read `"$tmp/git/zig-out/version"` instead of running `zig-out/bin/bbr --version`.
The existing `version_command` in `zig build test` keeps the check that the binary prints the same string (`version_command.expectStdOutEqual` in `build.zig`).

### Measurement

I applied this change to a temporary copy of the script and of the copied `build.zig`. Then I ran it from the repository.
The script passed all its assertions in 28.1 s, against 148.2 s for the original script.
Most of the remaining time goes to build runner compiles and to the `tar` and `git` calls. A build runner compile takes 3.4 s for each new `build.zig` or new cache.

### Alternative

Move the script to an opt-in step, for example `test-version-identity`, and run it in one CI job only.
This removes the cost from local `zig build test` runs but keeps it in CI.
The change above is cheaper and keeps the check in every run.

## 2. Make the external Run steps cacheable and parallel

### Finding

A Run step without an output argument and without a stdio check has side effects.
A Run step with side effects runs every time it is in the build graph:

- `hasSideEffects` returns `!run.hasAnyOutputArgs()` for `.infer_from_args` (`std/Build/Step/Run.zig:707-715`).
- A cache check happens only when the step has no side effects (`std/Build/Step/Run.zig:926`).
- `.infer_from_args` with side effects inherits stdout and stderr (`std/Build/Step/Run.zig:1555-1568`).
- A step that inherits stdio holds the global stderr lock while its child process runs (`std/Build/Step/Run.zig:1584-1592`). The source documents this at `std/Build/Step/Run.zig:36-40` and `:130-135`.

The lock makes these steps run one at a time. They are the Python CLI checks, the UserGrammar run, and the two shell scripts.
Without the version identity script, the no-op test run spends about 20 s on them. The parts are 5, 11, 1, 1, and 2 s.

`expectExitCode` sets the stdio mode to `.check` (`std/Build/Step/Run.zig:628-631`).
A step with `.check` has no side effects (`std/Build/Step/Run.zig:711-713`).
Its cache key includes the argument bytes and the content of each file argument and artifact argument (`std/Build/Step/Run.zig:817-870`).
Its cache key also includes each `addFileInput` file (`std/Build/Step/Run.zig:701-704`, `:917-919`).
A directory argument adds only its path to the key, not the directory content (`std/Build/Step/Run.zig:827-832`).

### Change

```zig
// In the test-cli loop:
cli_test.expectExitCode(0);

// UserGrammar runs:
run_user_grammar_load_test.expectExitCode(0);
run_lifecycle_test.expectExitCode(0);

// Release validation: pass the script as a file argument so that its content is in the cache key.
const release_validation = b.addSystemCommand(&.{"sh"});
release_validation.addFileArg(b.path("tests/release_validation_test.sh"));
release_validation.addFileInput(b.path("tests/validate_release.sh"));
release_validation.setCwd(b.path("."));
release_validation.expectExitCode(0);
```

Keep `xdg_reads` as it is.
It takes 85 ms, and its directory argument does not put the source content in the cache key.

### Measurement

I used a source copy without the two shell scripts in the `test` step. It had `expectExitCode(0)` on the three CLI checks and on `run_lifecycle_test`:

| Run | Before | After |
| --- | --- | --- |
| No-op, `--seed 1` | 20.4 s | 0.23 s |
| No-op, random seed | 20.7 s | 12.6 s |
| After a comment edit in `src/tui/theme.zig`, `--seed 1` | 32.8 s | 28.3 s |

After an edit, the gain comes from parallel runs, because the changed `bbr` artifact correctly invalidates the cache.

### Risks

- A cached step does not rerun when an input outside its cache key changes. Examples are `python3`, `git`, the environment, and files that the script reads but the build graph does not know about. Add `addFileInput` for each such file.
- With `.check`, the build runner captures stdout and stderr. The "checks passed" lines no longer appear on success.
- The steps can now run at the same time. Each script must use its own temporary directory. The scripts read today use `tempfile` or `mktemp`. `tests/auth_cli_test.py` opens its own pseudo-terminal (`os.openpty`), so it does not need the parent's terminal.

## 3. Use a fixed seed for local test loops

### Finding

The `zig build` command always passes a random `--seed` to the build runner ([ziglang/zig issue 14940](https://github.com/ziglang/zig/issues/14940)).
The build runner stores it in `graph.random_seed` (`compiler/build_runner.zig:270-279`).
`addRunArtifact` for a test calls `enableTestRunnerMode`, which adds `--seed=0x...` to the test command (`std/Build.zig:936-960`, `std/Build/Step/Run.zig:244-252`).
That argument is part of the Run step cache key (`std/Build/Step/Run.zig:817-820`), so each new seed reruns every unit test binary.
[ziglang/zig issue 17609](https://github.com/ziglang/zig/issues/17609) states the intended behavior: "If you give the same seed, then the test runs are considered cached."
The seed reaches tests as `std.testing.random_seed` (`compiler/test_runner.zig:55-57`).
No file under `src/` or `tests/` reads `std.testing.random_seed`, so a fixed seed removes no test randomness from bbr.
The seed also shuffles the build step order (`compiler/build_runner.zig:535`, `--seed` help text).

### Change

Run `zig build test --seed 0` during local iteration.
Keep the random seed in CI, where the source changes on every run anyway.

### Measurement

With `--seed 1`, the second no-op run reported `run test cached` for all three unit test binaries.
The first run took 2 s (core module) and 13 s (exe module) for the same steps.

## 4. Do not install `bbr-bench` in Debug builds

### Finding

`build.zig` adds `install_bench` to the default install step.
`bbr-bench` always compiles in ReleaseFast when the build mode is Debug (`bench_optimize`).
So each plain `zig build` and each `zig build run` also compiles a ReleaseFast LLVM build. It covers the core module, the Highlighting runtime, RE2, and Abseil.
`.scratch/performance-implementation/issues/01-build-benchmark-harness.md` wants a release build to install `zig-out/bin/bbr-bench` for `hyperfine` comparisons.
`zig build bench` already depends on `install_bench`.

### Change

```zig
if (optimize != .Debug) b.getInstallStep().dependOn(&install_bench.step);
```

### Measurement

| Run | With `bbr-bench` | Without `bbr-bench` |
| --- | --- | --- |
| Clean `zig build`, warm global cache | 26.5 s | 22.5 s |
| `zig build` after a comment edit in `src/diff/model.zig` | 15.8 s | 11.6 s |

The CPU time of a clean build also drops, because the 21 s ReleaseFast compile no longer runs.

## 5. Compile-only check with incremental compilation

### Finding

The 0.16.0 release notes say that incremental compilation "remains disabled by default in 0.16.0". They also say it "still has known bugs, including some miscompilations".
They recommend `zig build -fincremental --watch` ([Incremental Compilation](https://ziglang.org/download/0.16.0/release-notes.html#Incremental-Compilation)).
The LLVM backend now supports incremental compilation, but "this does not speed up the 'LLVM Emit Object' phase" (same section).
The 0.15.1 release notes recommend `--watch`, `-fincremental`, and `-Dno-bin` for fast compile errors ([0.15.1 Incremental Compilation](https://ziglang.org/download/0.15.1/release-notes.html#Incremental-Compilation)).

The build system passes `-fno-emit-bin` when no step asks for the binary (`std/Build/Step/Compile.zig:1406`).
The compiler keeps its incremental state across updates only in watch or web UI mode (`std/Build/Step/Compile.zig:1788-1793`).
`-fincremental` and `-fno-incremental` set `graph.incremental` (`compiler/build_runner.zig:384-387`), which becomes a compiler flag (`std/Build/Step/Compile.zig:1693`).

The self-hosted aarch64 backend is not an option on Apple silicon.
The 0.16.0 release notes call it "still a work-in-progress" that "currently crashes when running the behavior tests" ([aarch64 Backend](https://ziglang.org/download/0.16.0/release-notes.html#aarch64-Backend)).
The self-hosted x86_64 backend is already the Debug default on x86_64 Linux and macOS ([0.15.1 x86 Backend](https://ziglang.org/download/0.15.1/release-notes.html#x86-Backend), [0.16.0 x86 Backend](https://ziglang.org/download/0.16.0/release-notes.html#x86-Backend)).
The x86_64 CI runners already use it, and `use_llvm` (`std/Build/Step/Compile.zig:197`) needs no change.

### Change

The name `check` is taken by the live Bitbucket smoke check, so use another name:

```zig
const exe_check = b.addExecutable(.{ .name = "bbr", .root_module = exe_mod });
const tests_check = b.addTest(.{ .root_module = exe_mod });
const core_tests_check = b.addTest(.{ .root_module = mod });
const check_compile = b.step("check-compile", "Type-check bbr and its tests without emitting binaries");
check_compile.dependOn(&exe_check.step);
check_compile.dependOn(&tests_check.step);
check_compile.dependOn(&core_tests_check.step);
```

`core_tests_check` compiles the core test root `mod`, as `mod_tests` does for `zig build test`. Without it, a type error in a core test passes `check-compile`. The measurement below used the step without `core_tests_check`.

Use: `zig build check-compile -fincremental --watch`.

### Measurement

| Run | Wall time |
| --- | --- |
| `zig build` after an edit, no incremental | 9.0 s |
| `zig build -fincremental` after an edit, one-shot | 11.2 s |
| `zig build -fincremental --watch` (install), after an edit | about 4 s per update. One update printed `restart required: BrokenPipe` and took 9 s. |
| `zig build check-compile` after an edit, one-shot | 7.0 s |
| `zig build check-compile -fincremental --watch`, after an edit | 1.75 s per update (first update 2.5 s, initial build 8.6 s) |

The edits were comment lines appended to `src/tui/theme.zig`.
A real code change can invalidate more declarations.
One-shot `-fincremental` without `--watch` is slower, so do not add it to scripts or CI.

## Lower-value findings

- **CI test steps.** CI runs `test-re2`, `test-user-grammar-load`, and `test-user-grammar` before `test`. `test-re2` compiles a second test binary of the exe module with a compile-time filter (`std/Build/Step/Compile.zig:1373`). The test runner has no runtime filter (`compiler/test_runner.zig:51-62`). `test` already runs `run_lifecycle_test`. These steps cost 41 to 84 s for each runner. Removing `test-re2` and `test-user-grammar` from CI, or running all targets in one `zig build test test-user-grammar-load` call, saves part of that. The separate steps give clearer failure attribution, so this is a trade-off.
- **CI cache.** `step-security/setup-zig` caches the global Zig cache and redirects local caches into it. It clears the cache above `cache-size-limit` ([README at the pinned commit](https://github.com/step-security/setup-zig/blob/1e9fbd457bcc3587b58845344a267f12f151709c/README.md)). The restored caches in one CI run were 250 MB (Linux x86_64) and 440 MB (macOS x86_64). Both are below the 2048 MiB limit. `version_identity_test.sh` sets its own `ZIG_LOCAL_CACHE_DIR`, so its builds never use the CI cache. Change 1 makes that irrelevant.
- **`-j`.** The default is all CPU cores (`compiler/build_runner.zig:422-428`, help text). A lower value only limits memory use.
- **Dependencies.** Zig 0.16 fetches packages into `zig-pkg/`. It stores a compressed copy in the global cache at `p/$HASH.tar.gz` ([Fetch Packages Into Project-Local Directory](https://ziglang.org/download/0.16.0/release-notes.html#Fetch-Packages-Into-Project-Local-Directory)). `zig-pkg/` is in `.gitignore`. Fetching is not a measurable cost here.
- **Configure-time commands.** `build.zig` runs `xcrun --show-sdk-path` and four `git` commands on each invocation. The `xcrun` call and the `git status` call took 23 ms together.
- **Version string and rebuilds.** The first edit after a commit changes the version string to a `.dirty` form. That change recompiles the exe module and the exe test module once. Later edits keep the same string.
- **Local cache size.** `.zig-cache` in the working tree is 7.0 GB. Zig does not delete old cache entries. Size affects disk use, not build time.

## Open questions

1. Does the version identity test need a real `bbr --version` call for each scenario? Change 1 assumes that one `version_command` check in `zig build test` is enough.
2. Should CI keep `test-re2` and `test-user-grammar` as separate steps for failure attribution, or merge them into one `zig build` call?
3. Is `-fincremental --watch` stable enough on macOS for daily use? One `BrokenPipe` restart occurred in a short test. The release notes name only the ELF linker as having "much more stable support for incremental compilation".
4. Can a static library reduce link time or test run time? It would hold SQLite, tree-sitter, RE2, and Abseil, built in ReleaseFast for all modes. I did not measure this. The Zig cache already reuses each C and C++ object across builds.
5. Why does `tests/api_auth_cli_test.py` take 11 s? Its run time sets the lower bound for the CLI checks after change 2.

## Method

- Read `build.zig`, `build.zig.zon`, `tests/*.sh`, `tests/*.py`, `tools/check_xdg_reads.py`, `.github/workflows/ci.yml`, and `.claude/skills/zig/`.
- Read `std/Build.zig`, `std/Build/Step/Run.zig`, `std/Build/Step/Compile.zig`, `compiler/build_runner.zig`, and `compiler/test_runner.zig` from the installed 0.16.0 toolchain.
- Ran the experiments in a `git archive` copy of `HEAD` (ede2fda) in a temporary directory. The copy has no Git metadata, so I set `SOURCE_DATE_EPOCH` and the three `BBR_VERSION_*` variables. `tests/release_validation_test.sh` fails in that copy, because the copy is not a Git repository. So the copy measurements leave it out.
- Left the tracked files in this repository unchanged.
