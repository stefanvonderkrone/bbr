# Bring the CI test jobs under the timeout

Status: claimed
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

- [ ] Each change keeps the coverage of each check.
- [ ] Each change has a before and after measurement in the research note.
- [ ] The guard mutation check still fails when a guard mutation survives.
- [ ] `zig build test`, `zig fmt --check src build.zig tests`, and `python3 tools/check_agent_docs.py` pass.
