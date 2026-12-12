# Compile speed for bbr: what Andrew Kelley and the Zig project recommend

Research date: 2026-12-12

This note adds to `.scratch/build-speed/research/zig-build-speed.md` (the "earlier note").
It does not repeat the measurements of the earlier note.
It reads the compile-speed claims of Andrew Kelley and the Zig project and applies them to bbr on Zig 0.16.0.

Sources are primary only: andrewkelley.me, ziglang.org (release notes and devlog), github.com/ziglang/zig, and the installed Zig 0.16.0 source.
Paths such as `std/Build/Step/Compile.zig:1406` refer to the `lib` directory of the installed Zig 0.16.0 toolchain (`zig env` prints it as `lib_dir`).
I did not run `zig build`. All bbr numbers below come from the earlier note or are marked as estimates.

## Summary

The Zig code generator decides most of the compile time.
The self-hosted x86_64 backend is fast. The LLVM backend is slow, and "LLVM Emit Object" cannot be made faster by Zig ([0.16.0 Incremental Compilation](https://ziglang.org/download/0.16.0/release-notes.html#Incremental-Compilation)).
On Zig 0.16.0, the self-hosted backend exists only for x86_64 targets ([0.16.0 aarch64 Backend](https://ziglang.org/download/0.16.0/release-notes.html#aarch64-Backend)).
So on Apple silicon and on the Linux aarch64 runner, every bbr Debug build of Zig code goes through LLVM.

| Rank | Change | Expected effect | Cost | Risk |
| --- | --- | --- | --- | --- |
| 1 | Compile the four benchmark executables in the `test` step without binary output (`-fno-emit-bin`) | Removes up to four ReleaseFast LLVM code generation runs from every `zig build test` after a core edit. The earlier note measured one such compile (`bbr-bench`) at 21 s. Estimate, not measured. | About 10 lines in `addBenchmark` | Low. A Sema-only compile still catches stale benchmark code. It does not catch LLVM or link errors. |
| 2 | Use `zig build check-compile -fincremental --watch` for the edit loop (earlier note change 5) | Earlier note: 1.75 s per update on macOS aarch64. | About 5 lines | Medium. Incremental compilation is experimental in 0.16.0. |
| 3 | Run `zig build --time-report` once and look for slow declarations | Finds `comptime` and `inline` hot spots. Effect unknown until measured. | None | None |
| 4 | Try Debug builds for `x86_64-macos` with `-frosetta` on Apple silicon | Uses the self-hosted x86_64 backend. The Zig project reports about 5x faster compiles than LLVM. Effect on bbr not measured. | A command line, maybe a few `build.zig` lines | Medium. Tests run under Rosetta 2. C and C++ objects still go through Clang. |
| 5 | Replace the three `@cImport` blocks with `addTranslateC` modules | Required before Zig 0.17. The translated C becomes one cached build step that all bbr modules share. Speed effect not measured. | About 30 lines | Low |
| 6 | Plan the upgrade to Zig 0.17.1 | 0.17 caches the build configuration, makes cache hits 5 to 10% faster, and supports incremental compilation with C sources on x86_64 Linux. | Large (breaking API changes) | Medium |

## What Andrew Kelley says

The post [My Thoughts on the Bun Rust Rewrite](https://andrewkelley.me/post/my-thoughts-bun-rust-rewrite.html) (2026-07-09) makes three compile-speed claims:

- The Zig compiler has about 600,000 lines of code. It builds from scratch "in 16s" with a clean cache, "followed by 90ms for each subsequent edit with incremental compilation enabled."
- The Zig team "made this time report thing specifically for projects that need to audit their use of `comptime`/`inline` usage and compile times." The link goes to [0.15.1 Web Interface and Time Report](https://ziglang.org/download/0.15.1/release-notes.html#Web-Interface-and-Time-Report).
- Bun had a binary size and compile-time problem from "`comptime` abuse".

The post also says that LTO "used to be enabled by default until we ran into too many LLVM bugs". LTO affects run time, not compile speed, so this note ignores it.

The 90 ms figure needs the self-hosted x86_64 backend and an ELF target. The tracking issue says that "the self-hosted x86_64 backend targeting ELF and the C backend have fairly good support for incremental compilation. Other backends are almost certain to crash or miscompile" ([ziglang/zig#21165](https://github.com/ziglang/zig/issues/21165)).
bbr cannot get this number on macOS on Zig 0.16.0. The sections below explain why.

## State of each feature in Zig 0.16.0

### Self-hosted x86_64 backend

- It is the default for Debug builds that target x86_64, except on NetBSD, OpenBSD, and Windows ([0.15.1 x86 Backend](https://ziglang.org/download/0.15.1/release-notes.html#x86-Backend)). It "remains the default when compiling in Debug mode" in 0.16.0 ([0.16.0 x86 Backend](https://ziglang.org/download/0.16.0/release-notes.html#x86-Backend)).
- The default covers Linux and macOS ([devlog 2025-06-14](https://ziglang.org/devlog/2025/#2025-06-14)).
- Compile time drops "around a 5x decrease compared to LLVM in most cases" ([0.15.1 x86 Backend](https://ziglang.org/download/0.15.1/release-notes.html#x86-Backend)).
- Data points: "hello world" from 918 ms to 275 ms, and the Zig compiler from 75 s to 20 s ([devlog 2025-06-08](https://ziglang.org/devlog/2025/#2025-06-08)).
- Code generation runs on many threads for self-hosted backends. The LLVM backend "is still limited to one thread" ([devlog 2025-06-14](https://ziglang.org/devlog/2025/#2025-06-14)). The Zig compiler build went from 13.8 s to 10.0 s ([0.15.1 Threaded Codegen](https://ziglang.org/download/0.15.1/release-notes.html#Threaded-Codegen)).
- The backend emits slower machine code than LLVM ([ziglang/zig#24144](https://github.com/ziglang/zig/issues/24144)). This matters for test run time, not for compile time.

### Self-hosted aarch64 backend

- In 0.16.0 it is "still a work-in-progress" and "currently crashes when running the behavior tests" ([0.16.0 aarch64 Backend](https://ziglang.org/download/0.16.0/release-notes.html#aarch64-Backend)).
- In 0.17.0, "progress towards this is blocked on Linker enhancements" ([0.17.0 aarch64 Backend](https://ziglang.org/download/0.17.0/release-notes.html#aarch64-Backend)).
- So no released Zig has a usable LLVM-free Debug build on Apple silicon or Linux aarch64.

### Incremental compilation (`-fincremental`)

- In 0.16.0 it "still has known bugs, including some miscompilations, and therefore remains disabled by default" ([0.16.0 Incremental Compilation](https://ziglang.org/download/0.16.0/release-notes.html#Incremental-Compilation)).
- The LLVM backend supports it in 0.16.0. It "does not speed up the 'LLVM Emit Object' phase". It does give fast compile errors, because "LLVM Emit Object" is skipped when compile errors exist (same section, and [devlog 2026-04-08](https://ziglang.org/devlog/2026/#2026-04-08)).
- The recommended command is `zig build -fincremental --watch` (same section).
- The 0.15.1 notes recommend `--watch` with `-fincremental` and `-Dno-bin` for compile errors. They say it is "stable enough to be used reliably in combination with -fno-emit-bin" ([0.15.1 Incremental Compilation](https://ziglang.org/download/0.15.1/release-notes.html#Incremental-Compilation)).
- One-shot use without `--watch` is not supported yet. The 0.17.0 notes list "adding support for using incremental compilation without --watch" as future work ([0.17.0 Incremental Compilation](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation)). This agrees with the earlier note, which measured one-shot `-fincremental` as slower.
- For Mach-O, the 0.17.0 notes plan "a new Mach-O linker" with good incremental support (same section). So on macOS, every incremental update still relinks the whole executable.

### New ELF linker

- 0.16.0 enables it by default "when passing -fincremental and targeting ELF" ([0.16.0 New ELF Linker](https://ziglang.org/download/0.16.0/release-notes.html#New-ELF-Linker)).
- Data point: an edit to the Zig compiler relinks in 65 ms instead of 194 ms (same section).
- The same section says that with this linker there is "no longer much benefit to exposing a -Dno-bin build step". This holds only for the self-hosted backend on ELF.
- The linker author writes that in 0.16.0 it "only really supported linking Zig-only code without any external libraries (even libc)" ([devlog 2026-05-30](https://ziglang.org/devlog/2026/#2026-05-30)).
- The build system passes `-fnew-linker` or `-fno-new-linker` from `Compile.use_new_linker` (`std/Build/Step/Compile.zig:199`, `:1004`).

### `--watch`, web UI, and time report

- `--watch` works on macOS since 0.15.1. It uses the File System Events API ([0.15.1 macOS File System Watching](https://ziglang.org/download/0.15.1/release-notes.html#macOS-File-System-Watching)).
- `--time-report` shows "which individual files and declarations took the most time to semantically analyze, generate machine code for, and link". It also shows LLVM pass timings ([0.15.1 Web Interface and Time Report](https://ziglang.org/download/0.15.1/release-notes.html#Web-Interface-and-Time-Report)).
- In 0.16.0, `--time-report` forces a full rebuild and implies `--webui` (`compiler/build_runner.zig:1657-1658`). `--webui` and `--watch` cannot run together (`compiler/build_runner.zig:449`).
- `--debounce <ms>` sets the delay before a watch rebuild. The default is 50 ms (`compiler/build_runner.zig:128`, `:1651`).

### `-fno-emit-bin`

- The build system adds `-fno-emit-bin` when no step asks for the binary (`std/Build/Step/Compile.zig:1406`).
- `addInstallArtifact` asks for the binary (`std/Build/Step/InstallArtifact.zig:120`). `addRunArtifact` also asks for it. It calls `addArtifactArg` (`std/Build.zig:955-959`), which calls `getEmittedBin` (`std/Build/Step/Run.zig:258-268`).
- So one `addRunArtifact` call anywhere in `build.zig` makes every build of that Compile step emit a binary. This is true also in steps that only depend on the compile.

### Summary by platform for bbr on Zig 0.16.0

| Platform | Zig code backend in Debug | `-fincremental --watch` with binary | `-fincremental --watch` without binary |
| --- | --- | --- | --- |
| macOS aarch64 (local, `macos-15` runner) | LLVM | Works. Each update still runs LLVM Emit Object and a full link. Earlier note: about 4 s. | Works. Earlier note: 1.75 s. |
| macOS x86_64 (`macos-15-intel`) | Self-hosted x86_64 | Not checked. Full relink on each update (no incremental Mach-O linker). | Expected to work |
| Linux x86_64 (`ubuntu-24.04`) | Self-hosted x86_64 | Likely fails for the `bbr` executable. The new ELF linker in 0.16.0 cannot link libc. bbr links libc and libc++. | Expected to work |
| Linux aarch64 (`ubuntu-24.04-arm`) | LLVM | Not checked | Expected to work |

The Linux x86_64 cell is an inference from the devlog and the release notes. I did not test it.
A test would set `exe.use_new_linker = false` and check whether the old ELF linker accepts `-fincremental`.

## How bbr compiles today

These facts come from `build.zig` at commit `808b633b`.

- `src/` has about 125,500 lines of Zig (`wc -l`).
- `addRe2` adds 23 RE2 files and 75 Abseil files as C++. `addTreeSitter` adds the tree-sitter runtime and every grammar in the manifest. `addSqlite` adds the SQLite amalgamation.
- Four modules get these C and C++ sources: `exe_mod`, `bench_highlight_mod`, `capture_dump_mod`, and `highlight_runtime`.
- The benchmark modules use `bench_optimize`, which is ReleaseFast in a Debug build. So the same C++ files compile once for Debug and once for ReleaseFast.
- `addBenchmark` adds each benchmark executable to the `test` step (`build.zig:531-535`).
- Each benchmark executable also has an `addRunArtifact` or an `addInstallArtifact` call (`build.zig:114`, `:116`, `:132`, `:153`, `:170`). So `zig build test` builds four ReleaseFast executables with LLVM code generation and links them.
- `core_linux_tests` is already compile-only. Nothing runs or installs it, so it gets `-fno-emit-bin`.
- Three files use `@cImport`: `src/persist/sqlite_store.zig` (`sqlite3.h`), `src/highlight/query_regex.zig` (`bbr_re2.h`), and `src/highlight/query_predicates.zig` (`tree_sitter/api.h`).
- CI runs on four runners. The two x86_64 runners already use the self-hosted backend for Zig code. The two aarch64 runners use LLVM.

The earlier note measured the "exe test compile" in CI at 18 s on `linux-x86_64`, 33 s on `linux-aarch64`, and 35 s on `macos-aarch64`.
This gap fits the backend difference. The runners also have different hardware, so the gap is not proof.

## Each recommendation applied to bbr

### Self-hosted x86_64 backend for Debug

- Can bbr use it now? Yes, on x86_64 only. It is already the default on the x86_64 CI runners. No change is needed there.
- Blockers on aarch64: the aarch64 backend crashes in 0.16.0 and is not ready in 0.17.0.
- C and C++ do not block it. Clang compiles C and C++ files to objects. The backend choice affects Zig code only.
- Workaround on Apple silicon: build for `x86_64-macos` and run the tests under Rosetta 2. Zig 0.16.0 has `-frosetta` for this ("Rely on Rosetta to execute x86_64 programs", `compiler/build_runner.zig:400-403`, `:1592`). Example: `zig build test -Dtarget=x86_64-macos -frosetta`.
- Risks of the workaround:
  - The C and C++ code for x86_64 compiles once more. The cache keeps it after that.
  - Zig builds libc++ for the new target on the first build.
  - Tests run slower under Rosetta 2, and the self-hosted backend emits slower machine code ([ziglang/zig#24144](https://github.com/ziglang/zig/issues/24144)). The exe test run took 12 to 13 s in the earlier note. It can get slower.
  - `build.zig` lowers the macOS minimum only for a native target (`build.zig:7-16`). An explicit `x86_64-macos` target skips that logic. Check that libc++ builds.
- Expected effect: the Zig part of a Debug compile is about 5x faster than with LLVM, per the Zig project ([0.15.1 x86 Backend](https://ziglang.org/download/0.15.1/release-notes.html#x86-Backend)). The link step and the C and C++ objects do not change. Measure before adopting.

### `-fincremental --watch`

- Can bbr use it now? Yes, with the compile-only step of the earlier note (change 5).
- On macOS aarch64, it uses the LLVM backend. The gain comes from fast compile errors and from skipping LLVM when no binary is emitted.
- With a binary on macOS, each update still runs LLVM Emit Object and a full Mach-O link. The earlier note measured about 4 s per update.
- On Linux x86_64, keep the compile-only step. The new ELF linker in 0.16.0 cannot link libc ([devlog 2026-05-30](https://ziglang.org/devlog/2026/#2026-05-30)).
- Do not use `-fincremental` in CI. Each CI run is one-shot, and one-shot incremental compilation is not supported yet ([0.17.0 Incremental Compilation](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation)).
- Andrew Kelley's 90 ms per edit needs the self-hosted backend and the new ELF linker. bbr on macOS cannot reach it on Zig 0.16.0 or 0.17.x.

### `-fno-emit-bin` checks

- Can bbr use it now? Yes, on all platforms.
- The new linker makes `-Dno-bin` less useful only for self-hosted backends on ELF ([0.16.0 New ELF Linker](https://ziglang.org/download/0.16.0/release-notes.html#New-ELF-Linker)). bbr uses LLVM on aarch64, so `-fno-emit-bin` still saves the LLVM Emit Object time there.
- The largest new target is the benchmark compile in `zig build test` (rank 1).

### C code in separate cached modules or libraries

- The Zig cache already reuses each C and C++ object across builds. The earlier note states this.
- No source from Andrew Kelley or the Zig project recommends a static library for compile speed. I found no number for it.
- A static library of SQLite, tree-sitter, RE2, and Abseil in ReleaseFast for all modes would compile each C++ file once instead of twice on a cold cache. This helps a cold CI run. It does not help the edit loop.
- It changes the debug information of C code in Debug builds. Measure before adopting. The earlier note lists this as open question 4.

### `@cImport` to `addTranslateC`

- 0.16.0 deprecates `@cImport` and moves C translation to the build system ([0.16.0 @cImport Moving to Build System](https://ziglang.org/download/0.16.0/release-notes.html#cImport-Moving-to-Build-System)).
- 0.17.0 removes `@cImport` ([0.17.0 C Translation Moving to External Package](https://ziglang.org/download/0.17.0/release-notes.html#C-Translation-Moving-to-External-Package)).
- With `addTranslateC`, translation becomes one build step with its own cache entry. All modules that import it share the result. The sources make no claim about speed. The main reason to do it now is the 0.17 upgrade.

### LLVM-free Debug builds

- Possible on x86_64 only. They are already the default there.
- Not possible on aarch64 in 0.16.0 or 0.17.x.
- C and C++ always use Clang, which is part of LLVM. The Zig roadmap plans to move from "a library dependency on LLVM to a process dependency on Clang" ([0.17.0 Roadmap](https://ziglang.org/download/0.17.0/release-notes.html#Roadmap)). So bbr keeps LLVM for its C code in all plans.

### Time report

- Andrew Kelley points to it for "`comptime`/`inline` usage and compile times" ([post](https://andrewkelley.me/post/my-thoughts-bun-rust-rewrite.html)).
- bbr has no measurement of its Sema time per declaration. Run `zig build --time-report` once and open the "Declarations" table ([0.15.1 Web Interface and Time Report](https://ziglang.org/download/0.15.1/release-notes.html#Web-Interface-and-Time-Report)).
- Candidates to check are large comptime tables, `inline for` loops in `src/`, and `@embedFile` data.

## Expected effects

### Local edit, compile, test loop (macOS aarch64)

| Loop | Today (earlier note) | With changes | Source of the new number |
| --- | --- | --- | --- |
| Compile errors after save | 7.0 s (`check-compile`, one-shot) | 1.75 s | Earlier note, measured |
| `zig build test` after a core edit | Includes up to four ReleaseFast LLVM compiles and links | Sema only for the benchmarks | Estimate. One ReleaseFast compile took 21 s in the earlier note. The four compile in parallel, so the wall-time saving is smaller than the sum. |
| Debug compile of Zig code | LLVM | Self-hosted x86_64 under Rosetta 2: up to 5x faster Zig code generation | Zig project figure for other code. Not measured for bbr. |

### CI

- The x86_64 runners already use the self-hosted backend. No backend gain is left there on Zig 0.16.0.
- The aarch64 runners stay on LLVM until the aarch64 backend is ready.
- Rank 1 removes four ReleaseFast LLVM code generation runs from each of the four test jobs.
- `-fincremental` gives no CI gain.
- Zig 0.17 makes cache hits 5 to 10% faster ([0.17.0 Cache System Reworked](https://ziglang.org/download/0.17.0/release-notes.html#Cache-System-Reworked)). It also caches the build configuration. The Zig project measured `zig build -h` at 150 ms before and 14.3 ms after this change ([devlog 2026-05-26](https://ziglang.org/devlog/2026/#2026-05-26)). For bbr this saves less than one second for each `zig build` call. The earlier note measured a 3.4 s build runner compile on a cold cache. In 0.17, only the small configurer is compiled per `build.zig` change, and the maker is compiled once per Zig version ([0.17.0 Separate the Maker Process](https://ziglang.org/download/0.17.0/release-notes.html#Separate-the-Maker-Process-from-the-Configurer-Process)).

## Ranked changes in detail

### 1. Compile-only benchmarks in the `test` step

`tools/check_benchmark_builds.py` says the test step exists to "compile every benchmark in tests, but do not run it".
Today the benchmarks also get full LLVM code generation and a link, because of the `addRunArtifact` and `addInstallArtifact` calls (see "How bbr compiles today").

Change `addBenchmark` so that the `test` step depends on a second Compile step with the same root module:

```zig
fn addBenchmark(b: *std.Build, test_step: *std.Build.Step, name: []const u8, root_module: *std.Build.Module) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{ .name = name, .root_module = root_module });
    const check = b.addExecutable(.{ .name = name, .root_module = root_module });
    test_step.dependOn(&check.step);
    return exe;
}
```

Nothing asks for the binary of `check`, so it gets `-fno-emit-bin` (`std/Build/Step/Compile.zig:1406`).
Update `tools/check_benchmark_builds.py` if its regular expressions reject the second `addExecutable` call.

- Cost: about 10 lines, plus the check script.
- Risk: low. A Sema-only compile does not catch LLVM crashes or link errors in the benchmarks. `zig build bench` and a release build still catch them.
- Interaction with the earlier note: change 4 there stops `zig build` from installing `bbr-bench`. This change does the same for `zig build test`. They do not conflict.

### 2. `check-compile` with `-fincremental --watch`

Same as change 5 of the earlier note.
Add one fact: on Linux x86_64, this step is the only safe incremental mode on Zig 0.16.0, because the new ELF linker cannot link libc yet ([devlog 2026-05-30](https://ziglang.org/devlog/2026/#2026-05-30)).
Also add `bench_mod` (compile-only) to `check-compile`, so a benchmark type error shows up in the watch loop.

- Cost: about 5 lines.
- Risk: medium. Incremental compilation has known miscompilations in 0.16.0. A miscompilation does not matter when no binary is emitted. A false compile error can still occur ([ziglang/zig#21165](https://github.com/ziglang/zig/issues/21165)).

### 3. One time report

Run `zig build --time-report` (it implies `--webui`). Record the top declarations by Sema time and by LLVM time in a note.

- Cost: none in the repository.
- Risk: none.

### 4. x86_64-macos with Rosetta 2 for local Debug loops

Measure `zig build test -Dtarget=x86_64-macos -frosetta --seed 0` against the native build after a core edit.
Adopt it only if the compile saving is larger than the Rosetta run-time cost.

- Cost: one command. Maybe a `build.zig` change for the macOS minimum version.
- Risk: medium. It tests a different architecture from the one that ships on Apple silicon. The aarch64 CI runners still test aarch64.

### 5. Replace `@cImport` with `addTranslateC`

Create one translated module each for `sqlite3.h`, `bbr_re2.h`, and `tree_sitter/api.h`. Import them in the three files.

- Cost: about 30 lines.
- Risk: low. The translated code is identical to `@cImport` output ([0.16.0 @cImport Moving to Build System](https://ziglang.org/download/0.16.0/release-notes.html#cImport-Moving-to-Build-System)).
- Mandatory before Zig 0.17.

### 6. Upgrade to Zig 0.17.1

- Gains: configuration caching, faster cache hits, and working incremental compilation with C sources on x86_64 Linux ([0.17.0 Incremental Compilation](https://ziglang.org/download/0.17.0/release-notes.html#Incremental-Compilation), [0.17.0 ELF](https://ziglang.org/download/0.17.0/release-notes.html#ELF), [devlog 2026-05-30](https://ziglang.org/devlog/2026/#2026-05-30)). The devlog shows a C-linking project (Tetris) rebuilding "in around 30ms each".
- No gain for macOS incremental builds. The new Mach-O linker is future work.
- Costs: `b.args` becomes `addPassthruArgs()` (`build.zig` has ten `b.args` calls) ([0.17.0 Run Step: Passthru Args](https://ziglang.org/download/0.17.0/release-notes.html#Run-Step-Passthru-Args)). `@cImport` is removed. The standard library has other breaking changes. The `vaxis` and `zf` dependencies must support 0.17.
- `build.zig` runs `xcrun` and `git` during configuration (`build.zig:18`, `:617-633`). In 0.17, configure logic with untracked side effects poisons the configuration cache ([0.17.0 Configure Cache Poisoning](https://ziglang.org/download/0.17.0/release-notes.html#Introduce-the-Concept-of-Configure-Cache-Poisoning)). I did not check whether `b.run` poisons it. If it does, bbr gets no configuration caching until the version logic moves into a build step.
- Known 0.17.0 regression: "The separation of maker process and configurer process breaks response file use cases for std.Build.Step.Run" ([0.17.0 Notable Regressions](https://ziglang.org/download/0.17.0/release-notes.html#Notable-Regressions)).
- Risk: medium. Do it as its own ticket.

## Findings that change the earlier note

1. **Zig 0.16.0 is not the latest release.** The earlier note treats 0.16.0 as current. Zig 0.17.0 was released on 2026-10-01 and 0.17.1 on 2026-11-02 ([download index](https://ziglang.org/download/index.json)). This does not change the measurements. It changes which features are "experimental" (see rank 6).
2. **Incremental builds with a binary on Linux x86_64.** The earlier note says the ELF linker has "much more stable support for incremental compilation" and leaves the question open. In 0.16.0 that linker only links Zig-only code "without any external libraries (even libc)" ([devlog 2026-05-30](https://ziglang.org/devlog/2026/#2026-05-30)). It is the default with `-fincremental` on ELF ([0.16.0 New ELF Linker](https://ziglang.org/download/0.16.0/release-notes.html#New-ELF-Linker)). So `zig build -fincremental --watch` with the `bbr` binary likely fails on Linux x86_64 with Zig 0.16.0. Not tested.
3. **`zig build test` does full benchmark builds, not compile checks.** The earlier note says that `zig build test` "compiles every benchmark executable" and that change 4 therefore does not speed it up. The cause is the `addRunArtifact` and `addInstallArtifact` calls on the same Compile steps. They force a binary (`std/Build/Step/Run.zig:267`, `std/Build/Step/InstallArtifact.zig:120`). A separate compile-only step fixes it (rank 1).
4. **No contradiction on the backends.** The earlier note says the x86_64 runners already use the self-hosted backend and the aarch64 backend is not usable. The sources confirm both.

## Measurements on 2026-12-12

Branch `build-speed` applies rank 1. The measurements are in the earlier note, section "Measurements on 2026-12-12".
In short, after a core edit each benchmark check takes 2 to 3 s instead of 9 to 21 s, and `zig build test` uses 262 s of user CPU instead of 320 s.
A `-fno-emit-bin` compile still compiles the C and C++ sources of its module. On a cold cache, the `bbr-bench` check took 35 s and the `bbr-capture-dump` check 25 s.

### Time report

I ran `zig build test --time-report` once on macOS aarch64 (it forces a full rebuild of the Zig code). The C and C++ objects came from the cache.
The biggest compile steps:

| Compile step | Total | Semantic analysis | LLVM Emit |
| --- | --- | --- | --- |
| Exe module tests (Debug) | 54.3 s | 8.9 s | 44.5 s |
| `bbr` (Debug) | 41.3 s | 6.7 s | 33.7 s |
| `zig_facts` (ReleaseSafe) | 20.0 s | 0.6 s | 19.0 s |
| A second Debug test binary (the report does not name it) | 21.4 s | 2.4 s | 18.8 s |
| `grammar-cli-integration` (Debug) | 12.6 s | 1.7 s | 10.1 s |
| `bbr-bench` check (ReleaseFast, no binary) | 4.2 s | 3.6 s | 0 s |

LLVM Emit takes about 80% of each Debug compile. Semantic analysis is small.
The slowest declarations in the exe module tests:

| Declaration | Semantic analysis |
| --- | --- |
| `std.zig` `start` | 1.85 s |
| `src/persist/sqlite_store.zig` test "M22 read steps reject invalid names lists and migration-owned SQL at comptime" | 0.95 s |
| `src/tui/emoji.zig` `displayed` | 0.89 s |
| `src/completion.zig` `fish_verb_lines` | 0.86 s |
| `std/Io/Writer.zig` `print` (1179 instances) | 0.41 s with code generation |
| `src/persist/sqlite_store.zig` `migrateSteps` | 0.26 s |

No `comptime` hot spot costs more than 1 s. Removing all of them would save less than 5 s of the 54 s.
The lever on aarch64 is LLVM Emit, which only a non-LLVM backend or fewer emitted binaries can reduce.

## Open questions

1. Answered on 2026-12-12: 9 to 21 s each before rank 1, 2 to 3 s each after it (section "Measurements on 2026-12-12").
2. Does `-fincremental` with `use_new_linker = false` work for the `bbr` executable on Linux x86_64 with Zig 0.16.0?
3. Does the Rosetta 2 route (rank 4) save time overall for bbr?
4. Does `b.run` poison the configuration cache in Zig 0.17?
5. Answered on 2026-12-12: no declaration costs more than 2 s of semantic analysis. LLVM Emit dominates (section "Time report").
6. For the operator: Zig 0.17.1 exists. This branch does not upgrade. The operator decided on 2026-12-12 to plan it in `.scratch/zig-0-17-upgrade/issues/01-upgrade-to-zig-0-17-1.md`.

## Method

- Read the Andrew Kelley post and followed its compile-speed links: the 0.15.1 time report section and the `comptime` remark. Its other links (Bun blog, Twitter, kristoff.it) are not about compile speed or are not primary Zig sources.
- Read the 0.15.1, 0.16.0, and 0.17.0 release notes sections on the x86 backend, aarch64 backend, incremental compilation, linkers, threaded codegen, `--watch`, the time report, `@cImport`, and the build system.
- Read the devlog entries of 2025-06-08, 2025-06-14, 2025-07-23, 2026-04-08, 2026-05-26, and 2026-05-30.
- Read GitHub issues #21165 and #24144.
- Searched the installed 0.16.0 source for `-fno-emit-bin`, `use_new_linker`, `getEmittedBin`, `--time-report`, `--debounce`, and `-frosetta`.
- Read `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `tools/check_benchmark_builds.py`, and the earlier note. Did not run `zig build`. Did not change tracked files.
