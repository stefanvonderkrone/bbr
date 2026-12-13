# Build release binaries for the baseline CPU

Status: claimed
Blocked by: none

## Problem

The release workflow `.github/workflows/release.yml` runs `zig build -Doptimize=ReleaseSafe` with no `-Dtarget` and no `-Dcpu`. Without `-Dcpu`, Zig resolves the CPU of the build machine (`-mcpu native`). Each release binary can then use instructions that its runner has and an older CPU of the same target does not have. A Linux binary from a runner with AVX-512 can stop with an illegal instruction on a CPU without AVX-512.

The release binary also carries its DWARF debug info. An earlier spike measured about 41 MB of DWARF in the Linux binary. The operator decided that a release does not need it.

Ghostty solves the same problem. Its `PACKAGING.md` tells packagers to pass `-Dcpu=baseline`, and its `src/build/Config.zig` resolves macOS builds with a generic CPU (`genericMacOSTarget`).

## Evidence

Measured on 2026-12-13 on an Apple M1 host with Zig 0.16.0, at `main` (`ed820105`).

- `zig build -Doptimize=ReleaseSafe --verbose` compiles bbr with `-target native-macos.15.0 -mcpu native`.
- A GitHub runner gives `-mcpu native` its own CPU. The test emulated an AVX-512 runner with `-Dcpu=x86_64_v4` and compared it with the baseline CPU. `objdump -d` of the Linux x86_64 binary:

  | `-Dcpu` | `zmm` lines | `ymm` lines | AVX-512 mask lines |
  | --- | --- | --- | --- |
  | `x86_64_v4` | 2377 | 60105 | 671 |
  | baseline | 0 | 0 | 0 |

- Rosetta 2 does not translate AVX-512. Under Rosetta, the macOS x86_64 binary with `-Dcpu=x86_64_v4` did not print `bbr --version` in 15 seconds and used 100% CPU until it was stopped. The baseline binary printed the version line at once. The illegal instruction under Rosetta is inferred, not observed. A debugger did not attach.
- Zig keeps frame pointers in ReleaseSafe builds by default. In the baseline Linux x86_64 binary, 7697 of 7930 function symbols set up `%rbp`.

## Fix

- `build.zig` resolves the target with the baseline CPU when the build has no `-Dcpu`. `-Dcpu=native` still selects the CPU of the build machine. The default lives in `build.zig` and not in `release.yml`, so a packager who runs `zig build -Doptimize=ReleaseSafe` also gets a portable binary.
- The bbr executable is stripped in every build mode except Debug.
- Frame pointers keep the Zig default, which keeps them on every target. Ghostty also keeps them on Apple platforms because the Apple arm64 ABI and the Apple crash and profiling tools expect them. bbr needs no setting for that.
- `zig build test` fails when the bbr executable resolves the CPU of the build machine without `-Dcpu=native`. The release workflow runs the test step before the release build.

## Acceptance criteria

- [ ] A build without `-Dcpu` compiles bbr with `-mcpu baseline`.
- [ ] `zig build test` fails before the fix and passes after it.
- [ ] A ReleaseSafe bbr binary has no DWARF sections.
- [ ] `zig build version` and `zig build notices` still work.
- [ ] Binary sizes before and after are recorded for each target that this host can build.
- [ ] `zig build test`, `zig fmt --check src build.zig tests`, and `python3 tools/check_agent_docs.py` pass.
