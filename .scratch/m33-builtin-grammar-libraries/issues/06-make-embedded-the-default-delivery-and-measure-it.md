# 06: Make embedded the default delivery and measure it

Status: ready-for-agent
Blocked by: 04, 05
Spec: [M33 SPEC](../SPEC.md)

## What to build

The release ships the small executable.
bbr unpacks a GrammarLibrary into the store on the first use of its Grammar.

- Make `embedded` the default of `-Dgrammar-delivery` for every target that the SPEC section "Delivery" allows.
  Every other target keeps `linked` as the default, so `zig build` still works there.
  From this ticket on, a default build on macOS or Linux needs `xz` on `PATH`. The build error of ticket 03 says how to install it.
- Today `exe_tests` and about 20 other test artifacts use `exe.root_module`, and `test-user-grammar` runs the `exe` artifact.
  Give the tests their own `linked` root module and their own `linked` executable, so the new default does not reach them.
- Add the CI step of ticket 03 (`command -v xz || brew install xz` on macOS, then `xz --version`) to every job that builds the default executable.
  This includes the guard mutation job and the release jobs.
  Every test module keeps `linked`.
- `.github/workflows/release.yml` already runs `zig build -Doptimize=ReleaseSafe`, so it gets the new default with no change.
  Check that its archive step still packs only `bbr` and `THIRD_PARTY_NOTICES`.
- Every test that runs the `bbr` executable sets `XDG_CACHE_HOME` to a temporary folder, so no test writes into the user's cache.
  Add a check under `tools/` that fails when a file under `tests/` launches `bbr` and does not set `XDG_CACHE_HOME`, and run it in `zig build test`.
  Prove that it fails on one test file without the variable.
- Update `README.md` and `FEATURES.md`.
  Describe the store and its size, that deleting it is safe, the package folder and `-Dinstall-grammar-libraries=true` for packagers, `bbr grammar status`, and the `linked` build.
  Name `xz` as a build requirement of the default build, with the install commands of the SPEC.
  Describe the Memory load on Linux and the plain text on macOS when the store cannot load.
- Take the measurements of the brief that the spike could not take, and add them to [measurements.md](../measurements.md):
  - Executable size of `linked` and `embedded` for each of the four release targets, from cross builds on one host.
  - Time to first frame and time to first answered input, before and after. They must not change, because the loader runs only on use.
  - Time to the first Spans of a C++ File with an empty store, and with a store that holds the file.
    Split it into unpack, check, first open, and query preparation.
  - On Linux, the same with no cache home, so the Memory load runs. Split it into decode, check, memfd write and `dlopen`, and query preparation.
  - Steady-state Highlighting cost with the existing `bbr-bench` cases. It must not change.
  Follow the `benchmark-checklist` skill and explain each number.

## Check

- `zig build test` passes. Check the exit code.
- `zig build test-grammar-libraries` passes on the host.
- `zig build test` passes with `PATH` set to a folder without `xz`. Check the exit code.
- A default `zig build -Doptimize=ReleaseSafe` on the host makes an `embedded` executable. With an empty `XDG_CACHE_HOME`, it opens a C++ File and shows plain text, then Spans.
  `bbr grammar status` then prints `unpacked` for `cpp` and `not unpacked` for a Grammar that no File used.
- The steady-state benchmarks differ from the `linked` build by less than their run-to-run range.
- The executable size on `macos-aarch64` is within 1% of the xz spike, 11,071,872 bytes, or the comments explain the difference.
