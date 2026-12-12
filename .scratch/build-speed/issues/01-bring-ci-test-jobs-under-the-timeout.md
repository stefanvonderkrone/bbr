# Bring the CI test jobs under the timeout

Status: resolved
Blocked by: none

## Problem

The CI test jobs reach the 45-minute `timeout-minutes` limit in `.github/workflows/ci.yml`.
On pull request 76, the first run cancelled `linux-x86_64` in "Guard tests catch guard removal" and `macos-x86_64` in "Complete hermetic suite".
The rerun passed, but `linux-x86_64` took 35 minutes and `macos-x86_64` took 43 minutes.
A local no-op `zig build test` also takes about 6 minutes.

The research notes in `.scratch/build-speed/research/` name the causes:

- `tests/version_identity_test.sh` compiles bbr 13 times.
- The Python and shell checks run one at a time and never come from the cache.
- `zig build test` builds and links four ReleaseFast benchmark executables.
- A default Debug `zig build` also builds `bbr-bench` in ReleaseFast.
- `tools/check_guard_mutations.py` runs after the suite in the `linux-x86_64` job. Each scratch copy has its own path, so each copy compiles all C and C++ sources again.

## Proposal

- Add a `version` build step. The version identity script reads it instead of compiling bbr (earlier note, change 1).
- Make the external Run steps cacheable and parallel with `expectExitCode(0)`, and give each step every file that it reads as a file input (earlier note, change 2).
- Install `bbr-bench` from the default install step only in release builds (earlier note, change 4).
- Give the `test` step a compile-only step for each benchmark (compile-speed note, rank 1).
- Move the guard mutation check into its own CI job. Make the tool reuse a fixed scratch path for each worker, so the C and C++ objects come from the cache.
- Document `--seed` for local test loops (earlier note, change 3).
- Do not raise `timeout-minutes`.

## Acceptance criteria

- [x] Each change keeps the coverage of each check.
- [x] Each change has a before and after measurement in the research note.
- [x] The guard mutation check still fails when a guard mutation survives.
- [x] `zig build test`, `zig fmt --check src build.zig tests`, and `python3 tools/check_agent_docs.py` pass.

## Completion

2026-12-12, branch `build-speed`. The CI numbers come from the first pull request run. The research note `.scratch/build-speed/research/zig-build-speed.md` has every measurement, in the section "Measurements on 2026-12-12".

- `zig build version` installs the resolved version line. `tests/version_identity_test.sh` reads it and compiles nothing. Script time: 178.5 s before, 29.9 s after.
- `addBenchmark` gives the `test` step a compile-only step for each benchmark. A Debug `zig build` no longer installs `bbr-bench`. The new `build-benchmarks` step compiles and links every benchmark. CI runs it on `linux-x86_64` and `macos-aarch64`, one job for each linker. `macos-x86_64` and `linux-aarch64` link `bbr-bench` only in the release workflow now.
- `expectSuccess` makes every Python check, CLI check, UserGrammar run, and shell test cacheable and parallel. Each check has one file input, the digest of `tools/source_tree_digest.py`. The digest covers the file contents, the `git ls-files` list, and the Zig, Python, and Git versions.
- `tools/check_guard_mutations.py` runs in its own CI job. Each worker reuses one scratch path, so the C and C++ objects come from the cache. A lock file guards each slot. A timeout or an interrupt stops the whole build.
- `README.md` documents `zig build test --seed 0` for local loops. Change 5 stays research.
- Local `zig build test`: no-op 364.5 s before, 70.0 s after. No-op with `--seed 0`: 0.7 s. Cold local cache: 362.7 s before, 147.2 s after. Other agents used the machine during these runs.
- The new CI job `guard mutations (linux-x86_64)` is not yet a required status check. The operator must add it in the branch protection settings.
- Follow-ups: the open questions in the research note. They are the C sources in `-fno-emit-bin` checks and the CI cache size cliff. The Zig upgrade is planned in `.scratch/zig-0-17-upgrade/issues/01-upgrade-to-zig-0-17-1.md`.
