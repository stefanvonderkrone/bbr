# 09: Make library the release delivery and measure it

Status: needs-triage
Blocked by: 05, 06, 07, 08
Spec: [M33 SPEC](../SPEC.md)

## What to build

The release ships the small executable, and bbr downloads GrammarLibraries on first use.

- Make `library` the default of `-Dgrammar-delivery` for the four release targets.
  Every other target keeps `linked` as the default, so `zig build` still works there.
  `zig build test` keeps `linked`.
- Build the release archive with `-Dgrammar-delivery=library -Drelease-tag=<tag>` in `.github/workflows/release.yml`.
- Update `README.md` and `FEATURES.md`.
  Describe that the first use of a language needs the network, the settings, the `bbr grammar` verbs, the package folder, and the `linked` build for offline machines.
- Take the measurements of the brief that need a release, and record them next to [measurements.md](../measurements.md):
  - Executable size per target from the release runners, with `linked` and with `library`.
  - Time to first frame, time to first answered input, and time to the first Spans of a File.
  - First-use cost of each step: download, check, load, and query preparation.
  - Steady-state Highlighting cost with the existing `bbr-bench` cases. It must not change.
  - Release workflow time before and after.
  Follow the `benchmark-checklist` skill and explain each number.

## Triage

This ticket needs a pre-release tag, which only the operator can publish.
Triage decides when the operator publishes it.
Triage also decides whether the measurements block the switch of the default.

## Check

- `zig build test` passes. Check the exit code.
- On each release target, a release build with an empty store opens a C++ File.
  It shows plain text, then Spans. `bbr grammar status` then prints `ready` for `cpp`.
- The steady-state benchmarks differ from the `linked` build by less than their run-to-run range.
