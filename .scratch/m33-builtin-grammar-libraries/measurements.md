# M33 measurements

This file records the measurements for the [SPEC](SPEC.md).
The section "Ticket 06: embedded default" holds the final measurements of the shipped `embedded` build. They ran on 2026-12-14.
The section "Pinned liblzma encoder" holds the measurements of the encoder that the build compiles.
The section "xz GrammarLibraries" holds the measurements for the codec that the operator chose, xz, made with the `xz` program.
The section "Embedded GrammarLibraries" holds the earlier measurements with std flate.
The sections after it hold the measurements of the download design.
The embed design still uses them for the raw library sizes and for the build settings.
All other measurements ran on 2026-12-13.

## Method

- Host: Apple M5 Pro, 18 cores, macOS 26. `zig version` prints `0.16.0`.
- Source: commit `fdb3b470` in a temporary detached Worktree.
  The earlier sections used commit `a55f74b9`. The two commits differ only in `.scratch/`.
  I removed the Worktrees after the runs, and I did not commit a spike.
- Every executable and every library used `-Doptimize=ReleaseSafe`, as the release does.
- The load average was between 3 and 12, from other agents and desktop programs.
  The size results do not depend on load. The timings do, so each timing has its run count and range.

## Ticket 06: embedded default

### Method of ticket 06

- Host: Apple M5 Pro, 18 cores. `sw_vers` printed macOS 27.2.1, build 26B131. `zig version` prints `0.16.0`.
- Source: commit `a8b061c5`, the head of ticket 06, in the M33 Worktree. The "before" side of the test cost is commit `8c14fd30`, the last commit before ticket 06.
- Every build used `-Doptimize=ReleaseSafe` and the defaults of `build.zig`: the baseline CPU and a stripped bbr executable. Each build passed `-Dgrammar-delivery` explicitly, except where a table says "default".
- The 1-minute load average was between 1.8 and 11.7, from other agents and desktop programs. Each table names the load of its series.
  Where two sides compete, the sides alternated, so both saw the same noise.
- The timings of the TUI, the loader, and Highlighting came from two temporary patches. Neither patch is committed. The section "Proof that the work happened" shows that the tree was clean afterwards.
  - The probe patch added `src/probe.zig`. It appends one line per event with the awake clock (`clock_gettime_nsec_np(CLOCK_UPTIME_RAW)` on macOS, `CLOCK_MONOTONIC` on Linux) to the file that `BBR_PROBE` names.
    The events are: the start of `main`, each painted frame with the number of distinct foreground colors on the screen, each key event, the loader steps, the start and the end of the query preparation, and the end of each Highlighting with its Span count.
    The patch also let the capture dump wait for one Grammar (`BBR_PROBE_WAIT=cpp`) and installed the `embedded` capture dump.
  - The bench patch built `bbr-bench` with `-Dbench-delivery=embedded`. That `bbr-bench` waits with `GrammarLibraries.wait` for all 29 Grammars before the first timed case.
- A frame "with Spans" is the first review frame with more foreground colors than the first review frame. The first review frame of `main.cpp` has 7 colors, and the frame with Spans has 11 in every run.

### Executable size, four release targets

Bytes of `bin/bbr`, cross builds on the host, each build with its own `--prefix`. `gzip -6` approximates the release archive.
The stream sum is the sum of the `embedded=` values that `bbr grammar status` prints, run on the host or in a Linux container of the target.

| Target | `linked` | `embedded` | `embedded` of `linked` | `gzip -6` `linked` | `gzip -6` `embedded` | Stream sum |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `aarch64-macos` | 57,194,400 | 9,924,352 | 17.4% | 7,454,773 | 5,641,581 | 2,444,672 |
| `x86_64-macos` | 57,320,621 | 10,576,303 | 18.5% | 7,600,328 | 5,774,736 | 2,371,696 |
| `x86_64-linux-gnu` | 57,719,912 | 11,072,248 | 19.2% | 7,774,597 | 5,997,493 | 2,389,772 |
| `aarch64-linux-gnu` | 57,070,240 | 9,901,048 | 17.3% | 7,568,889 | 5,776,585 | 2,352,156 |

- The default host build, `zig build -Doptimize=ReleaseSafe` with no `-Dtarget`, is also 9,924,352 bytes. Its `gzip -6` size is 5,645,201 bytes, and its stream sum is 2,447,852 bytes, the stream sum of the xz spike.
  It sets a macOS minimum of 15.0. `-Dtarget=aarch64-macos` sets 13.0, so the GrammarLibraries differ by a few bytes and the stream sum differs by 3,180 bytes. The two executables have the same size. I did not find out why.
- The release archive shrinks by 23 to 24% on each target (computed from the `gzip -6` columns). The flate spike found only 5%. Its blobs were flate, which gzip cannot shrink again, and its executables were not stripped. This is an inference. I did not repeat the flate build.
- Each build exited with code 0. Each cross build took 52 to 58 s, at a load of 2.2 to 9.2.

The ticket Check: `macos-aarch64` within 1% of the xz spike, 11,071,872 bytes.
The executable is 9,924,352 bytes, 10.4% below the spike (computed). The Check does not hold as worded, and the difference comes from the strip:

| `aarch64-macos` `embedded`, host build | Bytes | `__TEXT,__text` | `__LINKEDIT` | Symbols (`nm`) |
| --- | ---: | ---: | ---: | ---: |
| Default, stripped | 9,924,352 | 5,430,752 | 409,600 | 5,698 |
| The same with `.strip = false` (temporary `build.zig` change) | 11,239,200 | 5,577,944 | 1,540,096 | 18,476 |
| xz spike, not stripped | 11,071,872 | | | |

- The strip of PR #81 removes 1,314,848 bytes: 1,130,496 bytes of `__LINKEDIT` (the symbol table) and 147,192 bytes of `__text`. The `size -m` output gave these values.
- Without the strip, the executable is 167,328 bytes (1.5%) larger than the spike. The streams are equal in sum, so the growth is code.
  The likely source is the loader, the re-highlight, and the status code of tickets 04 to 06. This is an inference from the commit history. I did not compare symbols.
- Ticket 04 measured 9,858,688 bytes. Tickets 05 and 06 added 65,664 bytes (computed).

What limits each number:

- The `linked` executable is almost all parse tables. On `aarch64-macos`, `__TEXT,__const` is 46,694,640 bytes with `linked` and 2,911,472 bytes with `embedded`. On `x86_64-linux-gnu`, `.rodata` is 47,536,964 and 3,480,948 bytes (`readelf -S`).
- The `embedded` executable carries the streams, about 2.4 MB, and the rest of bbr, about 7.5 MB.
- gzip shrinks the `linked` executable 7.7 times, because the sparse tables compress well. The archive still shrinks by about 1.8 MB, because xz shrinks the 50.9 MB of libraries 20.8 times (computed from the stream sum).

Proof that the work happened:

- `nm` finds no `tree_sitter_sql` in both macOS `embedded` executables. It finds 7 matching symbols in both macOS `linked` executables.
- The Linux release executables are stripped and have no symbol table, so `nm` proves nothing there. Two temporary builds with `.strip = false` (x86_64 and aarch64) have about 20,000 symbols and no `tree_sitter_*` parser symbol. `nm` and `readelf` ran in a Linux arm64 container.
- Every `embedded` executable printed `bbr grammar status` with 29 Grammars. The Linux ones ran in an arm64 and an amd64 container. The amd64 container runs under the x86_64 emulation of the host.

### Cost of `zig build test`

`zsh zt.sh --cache-dir <tmp>/zc-<side>-<n> --summary all`, timed with `/usr/bin/time -p`. Each cold run had a new empty local cache and the shared global cache.
The sides alternated: after, before, after, before.
The warm runs repeated `zig build test` on the cache of the last cold run of each side, with no change, also alternated.

| Run | Side | Runs | Wall time, median | Range | Steps | Tests |
| --- | --- | ---: | ---: | ---: | --- | --- |
| Cold | Before, `8c14fd30` | 5 | 142.19 s | 140.86 to 142.41 s | 110 of 110 | 2,256 of 2,260 passed, 4 skipped |
| Cold | After, `a8b061c5` | 4 | 140.63 s | 138.97 to 145.57 s | 112 of 112 | 2,257 of 2,261 passed, 4 skipped |
| Warm, no change | Before | 5 | 74.39 s | 74.24 to 74.72 s | 110 of 110 | as above |
| Warm, no change | After | 5 | 74.53 s | 74.44 to 74.86 s | 112 of 112 | as above |

- Verdict: no measurable difference. The ranges of the sides overlap in both rows.
- Ticket 06 adds two `python3` steps, the check `tools/check_test_cache_home.py` and its test, and one test.
- No step of either side compiles liblzma or `xz_pack`. Both sides run `pack-grammar-libraries-tests`, the test of the pack tool, which existed before ticket 06.
- A fifth "after" cold run exited with code 1: `check_guard_mutations_test.py`, "a timeout stops the build and its children", found no `child.pid` file. The 15-minute load was 17 then. The test exists since before ticket 06 and passed in all other runs, so the run counts as a timing flake. Its wall time, 140.31 s, is not in the table.
- An earlier single "before" run took 155.77 s in another series. It is not in the table, because it did not alternate with an "after" run.
- The cold load was 2.2 to 11.7. The warm load was 2.4 to 9.0.

What limits each number:

- Cold: compile work. Each cold run used 754 to 767 s of user CPU in about 141 s, so about 5.4 of 18 cores on average (computed). The build graph does not keep all cores busy. I did not trace its critical path.
- Warm: one test binary. The run step of the main test artifact (1,762 tests) takes about 1 minute in every warm run, and Zig runs it again with no change.

### Release and CI build cost

Each row used a new empty local cache. The sides alternated: `linked`, default, then `test-grammar-libraries` on the cache of that default build.

| Build | Runs | Wall time, median | Range | Steps |
| --- | ---: | ---: | ---: | ---: |
| `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=linked` | 3 | 59.43 s | 58.98 to 60.65 s | 11 |
| `zig build -Doptimize=ReleaseSafe`, default `embedded` | 3 | 65.07 s | 64.20 to 65.30 s | 74 |
| `zig build test-grammar-libraries -Doptimize=ReleaseSafe` right after the default build | 3 | 30.11 s | 27.46 to 31.76 s | 83 |
| `zig build test-grammar-libraries` (Debug), new cache | 3 | 52.23 s | 51.59 to 55.24 s | 83 |
| `zig build` (Debug, default `embedded`) right after it | 3 | 0.64 s | 0.62 to 0.64 s | 71 |
| `zig build -Dgrammar-delivery=linked` (Debug) right after it, the build of CI before ticket 06 | 3 | 18.08 s | 17.87 to 18.13 s | 8 |
| `zig build` (Debug, default `embedded`), new cache | 3 | 28.17 s | 27.83 to 28.24 s | 71 |

- The release build takes 5.6 s (9.5%) longer with `embedded` (computed). It builds 29 GrammarLibraries and packs them with the pinned encoder instead of linking the parsers. Both sides also build `bbr-bench`.
- The new release step `test-grammar-libraries` adds about 30 s after the release build. Its longest steps are the compiles of `bbr-capture-dump` (18 s), `bbr-embedded-capture-dump` (16 s), `zig_facts` (11 s), and the table tests (7 s). They overlap.
- CI pays less, not more, on this host. After `test-grammar-libraries`, the Debug `zig build` reuses the `embedded` bbr and takes 0.6 s. A `linked` Debug build at that point takes 18 s.
  That the Linux CI runner behaves the same is an inference. I measured only this host.
- The load was 5.3 to 9.1.

### TUI: first frame, first answered input, and first Spans

Method of ticket 05, with the probe patch above:

- A private tmux terminal of 140 by 44 ran `env -i` with `PATH`, `HOME`, the XDG folders, `TERM=tmux-256color`, and `LANG`, like `verify-bbr`. Each run had a new empty `HOME`.
- The repository is the `verify-bbr` fixture with `BBR_VERIFY_CPP=1`. Small is its 3-line `main.cpp`. Large is `vendors/re2/re2/parse.cc` (2,529 lines), copied in as `main.cpp`.
- A Python wrapper wrote the awake clock as "exec", then called `execv` on bbr. All times count from that line.
- Sides: cold (a new empty `XDG_CACHE_HOME` per run), warm (one `XDG_CACHE_HOME` that an earlier process filled), and `linked`.
- Two run kinds: "Spans" runs sent no key. "Input" runs sent `j` (down) through `tmux send-keys` right after the probe file showed the first review frame.
- Each cycle ran Spans and Input for small and large, cold, warm, `linked`. One unreported cycle came first, then 7 reported cycles. The load was 4.1 to 5.1.

Time from exec, median and range, 7 runs each:

| Fixture | Side | First review frame (plain) | Frame with Spans | Plain to Spans |
| --- | --- | --- | --- | --- |
| Small | Cold | 112.6 ms, 109.4 to 115.8 | 318.9 ms, 315.7 to 324.9 | 206.7 ms, 201.2 to 209.5 |
| Small | Warm | 118.3 ms, 115.5 to 122.1 | 209.9 ms, 205.3 to 213.2 | 90.4 ms, 88.7 to 92.8 |
| Small | `linked` | 120.5 ms, 105.9 to 123.6 | 207.8 ms, 192.9 to 213.2 | 87.2 ms, 85.7 to 89.6 |
| Large | Cold | 128.1 ms, 124.9 to 138.8 | 368.9 ms, 353.8 to 376.9 | 239.4 ms, 224.5 to 252.0 |
| Large | Warm | 132.7 ms, 127.8 to 152.0 | 269.5 ms, 260.6 to 289.6 | 132.8 ms, 131.5 to 137.6 |
| Large | `linked` | 139.7 ms, 125.4 to 162.1 | 259.1 ms, 242.9 to 281.9 | 119.1 ms, 116.9 to 123.6 |

First answered input, Input runs, median and range, 7 runs each:

| Fixture | Side | First review frame | Frame after the key | Key event to frame | `send-keys` to frame |
| --- | --- | --- | --- | --- | --- |
| Small | Cold | 119.6 ms, 113.9 to 135.8 | 139.4 ms, 134.2 to 157.3 | 0.18 ms, 0.17 to 0.24 | 9.96 ms, 7.00 to 10.85 |
| Small | Warm | 120.3 ms, 111.5 to 126.9 | 140.6 ms, 133.8 to 148.8 | 0.17 ms, 0.16 to 0.28 | 9.95 ms, 9.45 to 10.98 |
| Small | `linked` | 117.7 ms, 112.2 to 120.1 | 136.9 ms, 131.5 to 139.7 | 0.23 ms, 0.22 to 0.24 | 8.80 ms, 8.37 to 9.19 |
| Large | Cold | 135.9 ms, 127.7 to 144.7 | 159.3 ms, 149.7 to 167.3 | 0.29 ms, 0.23 to 0.66 | 10.49 ms, 8.13 to 11.83 |
| Large | Warm | 131.1 ms, 123.6 to 135.5 | 153.1 ms, 144.3 to 163.3 | 0.31 ms, 0.22 to 0.45 | 9.79 ms, 8.35 to 11.43 |
| Large | `linked` | 129.9 ms, 125.4 to 135.9 | 152.5 ms, 144.4 to 158.7 | 0.26 ms, 0.25 to 0.27 | 9.48 ms, 8.57 to 10.62 |

- Verdict: the first review frame and the first answered input do not change. The ranges of the three sides overlap in every row.
  "`send-keys` to frame" includes the start of the `tmux` client process, about 9 ms. bbr itself paints the answered frame 0.2 to 0.3 ms after the key event.
- In all 14 cold Input runs, the key arrived before the unpack ended. In all 14 warm Input runs, it arrived before the query preparation ended. So the answer does not wait for the loader or the preparation.

Loader steps and query preparation, Spans runs, median and range, 7 runs each:

| Step | Small, cold | Large, cold | Small, warm | Large, warm | Small, `linked` | Large, `linked` |
| --- | --- | --- | --- | --- | --- | --- |
| GrammarLibrary request to `finish` | 114.7 ms, 108.5 to 116.1 | 114.8 ms, 100.5 to 125.4 | 2.86 ms, 2.84 to 2.90 | 2.73 ms, 2.68 to 2.75 | none | none |
| Unpack: decode, write, rename, age rule | 32.8 ms, 32.6 to 37.6 | 33.3 ms, 32.9 to 34.7 | none | none | none | none |
| Pin check before `dlopen` | 2.62 ms, 2.23 to 2.67 | 2.41 ms, 2.34 to 2.62 | 2.45 ms, 2.41 to 2.48 | 2.32 ms, 2.27 to 2.36 | none | none |
| First `dlopen`, lookup, call | 78.9 ms, 67.9 to 80.3 | 78.1 ms, 63.2 to 88.1 | 0.26 ms, 0.24 to 0.29 | 0.23 ms, 0.21 to 0.25 | none | none |
| Query preparation of `cpp` | 84.9 ms, 83.1 to 87.0 | 85.9 ms, 84.9 to 88.5 | 79.9 ms, 79.5 to 82.5 | 81.6 ms, 80.4 to 84.1 | 78.8 ms, 77.9 to 81.8 | 79.0 ms, 78.0 to 79.9 |

- The once-a-day touch rule (commit `ce15b4c6`) works. No warm run touched the store file, and the warm `dlopen` took 0.23 to 0.29 ms. Ticket 05 measured 38.5 ms with the touch on every load.
- So the warm wait for Spans is now equal to `linked` for the small File, 209.9 ms against 207.8 ms with overlapping ranges. Ticket 05 measured 41 ms more than `linked`.
- For the large File, the warm "Plain to Spans" is 13.7 ms longer than `linked`, and the ranges do not overlap. The time from the result with Spans to its frame (13.4 ms warm, 14.4 ms `linked`) and the Highlighting itself (16.9 ms both) are equal.
  The likely cause is the order of the `embedded` path: the first Enrichment of the File must end and be admitted before the re-highlight starts. Ticket 05 measured that first Enrichment at about 11 ms for the large File. This is an inference. I did not add a probe there.
- The cold wait is the unpack (33 ms) and the first `dlopen` of a new file (78 ms), then the preparation. This matches ticket 05.
- The unpack takes about 33 ms in the TUI and about 18 ms in the capture dump of the next section, for the same file. A capture dump run with an empty `XDG_CACHE_HOME` also gave 17.8 to 22.9 ms (5 runs), so the folder is not the cause. Competition with the other TUI threads is a guess. I did not profile it.

The ticket Check, with an empty `XDG_CACHE_HOME`:

- All 14 cold Spans runs painted the File first in plain text (7 colors), then with Spans (11 colors). No key was sent.
- After each of the 14 cold runs, `bbr grammar status` with the same `XDG_CACHE_HOME` exited with code 0 and printed `unpacked` for `cpp` and `not unpacked` for `sql`.
  The store held exactly one file, `bbr/grammar-libraries/macos-aarch64/bbr-grammar-cpp-23c2748b50446a12.dylib`, 5,768,488 bytes, mode 0600.

### macOS with no cache home: the temp store

Vehicle: the `embedded` capture dump of the probe patch, ReleaseSafe, with `BBR_PROBE_WAIT=cpp` and the small `main.cpp`.
`env -i` set only `PATH`, `TMPDIR` (a new empty folder for each pair), and the probe variables. It set no `HOME` and no `XDG_CACHE_HOME`.
Each pair ran a first and a second process. One unreported pair came first, then 7 reported pairs. The load was 3.1.

| Step | First process | Second process |
| --- | --- | --- |
| GrammarLibrary request to `finish` | 91.0 ms, 83.0 to 96.9 | 2.49 ms, 2.45 to 2.61 |
| Unpack: decode, write, rename, age rule | 17.8 ms, 17.6 to 18.2 | none |
| Pin check before `dlopen` | 2.20 ms, 2.17 to 2.23 | 2.17 ms, 2.15 to 2.30 |
| First `dlopen`, lookup, call | 70.7 ms, 62.3 to 76.8 | 0.22 ms, 0.21 to 0.22 |
| Query preparation of `cpp` | 84.6 ms, 81.0 to 85.3 | 78.4 ms, 78.1 to 80.6 |
| Start of `main` to the Highlighting with Spans | 176.0 ms, 164.3 to 182.5 | 81.2 ms, 80.8 to 83.4 |

- The second process skips the unpack in all 7 pairs and opens the file in 0.22 ms.
- Each `TMPDIR` held one file afterwards, `bbr-grammar-libraries-501/macos-aarch64/bbr-grammar-cpp-23c2748b50446a12.dylib`, 5,768,488 bytes, mode 0600.
- No process used the Memory load, because macOS has none.

### Linux with no cache home: the Memory load

Vehicle: the same probe capture dump, built for `aarch64-linux-gnu` and `x86_64-linux-gnu` on the host, run in the Debian 12 containers of the Memory load spike (glibc 2.36, OrbStack kernel 7.2).
`env -i` set only `PATH`, `TMPDIR`, and the probe variables. 7 reported pairs per target after one unreported pair. Every process takes the Memory load, so the two processes of a pair are equal and the table joins them.

| Step | arm64, 14 processes | amd64 (emulated), 14 processes |
| --- | --- | --- |
| GrammarLibrary request to `finish` | 40.2 ms, 38.2 to 41.7 | 51.7 ms, 48.6 to 53.8 |
| Decode into memory | 19.2 ms, 18.5 to 20.2 | 25.0 ms, 23.9 to 26.5 |
| Pin check of the decoded bytes | 13.3 ms, 12.7 to 14.5 | 19.5 ms, 18.4 to 20.7 |
| `memfd_create`, write, and `dlopen` | 0.67 ms, 0.56 to 1.01 | 2.65 ms, 2.32 to 3.08 |
| Symbol lookup and call | 0.02 ms, 0.02 to 0.09 | 0.16 ms, 0.15 to 0.20 |
| Query preparation of `cpp` | 84.0 ms, 80.4 to 86.0 | 107.2 ms, 103.0 to 115.0 |

Each cell is the median and the range of all 14 processes. The first and the second process of a pair differ by less than 1 ms in each median.

- All 28 processes exited with code 0, printed 9 Span rows for `main.cpp`, and left `TMPDIR` empty. So no process used the temp store.
- The step to `finish` is 4 to 7 ms longer than the sum of the steps (computed). The probe ends before the defers that free the 5.8 MB buffer and the decoder, so the frees are the likely rest. This is an inference.
- The pin check is slow on Linux: 13.3 ms on arm64 for 5.7 MB, against 2.2 ms on macOS. The baseline `aarch64-linux` CPU has no `sha2` feature, so std SHA-256 runs in software. A small program built with `-mcpu=baseline` printed `generic sha2=false` for `aarch64-linux-gnu` and `apple_m1 sha2=true` for `aarch64-macos`.
  This costs about 11 ms per process with no cache home. A release build cannot assume the feature. A run-time CPU check would remove the cost. It is not in M33.
- The amd64 container runs under the x86_64 emulation of the Apple host, so its numbers are no evidence about real x86_64 hardware.

### Steady-state Highlighting

The highlighting cases of `bbr-bench`, ReleaseSafe for both sides, one process per case and side.
The `embedded` side used a store that an earlier process filled. The 5 runs alternated `linked` and `embedded` per case. The load was 1.8 to 3.7.
Each value is the `median_ns` of the harness (15 samples after 2 warmups). The table gives the median and range of 5 runs.

| Case | `linked` | `embedded` | Difference | Larger run-to-run range |
| --- | --- | --- | ---: | ---: |
| `highlight_javascript_4k` | 0.48 ms, 0.46 to 0.49 | 0.47 ms, 0.47 to 0.49 | -0.01 ms | 0.03 ms |
| `highlight_javascript_100k` | 13.33 ms, 12.93 to 13.54 | 13.29 ms, 13.08 to 13.38 | -0.04 ms | 0.62 ms |
| `highlight_javascript_1m` | 291.42 ms, 288.79 to 295.00 | 290.64 ms, 287.72 to 293.79 | -0.78 ms | 6.20 ms |
| `highlight_javascript_2m` | 921.51 ms, 913.44 to 932.28 | 922.05 ms, 915.40 to 931.57 | +0.54 ms | 18.83 ms |
| `highlight_typescript_2m` | 497.40 ms, 493.38 to 500.14 | 500.15 ms, 493.47 to 502.90 | +2.75 ms | 9.43 ms |
| `highlight_tsx_2m` | 2,314.19 ms, 2,290.29 to 2,337.13 | 2,314.51 ms, 2,289.72 to 2,328.26 | +0.32 ms | 46.84 ms |
| `highlight_css_2m` | 332.94 ms, 330.10 to 341.20 | 335.77 ms, 330.53 to 338.47 | +2.83 ms | 11.10 ms |
| `highlight_go_2m` | 193.09 ms, 188.97 to 198.96 | 192.30 ms, 191.99 to 195.25 | -0.79 ms | 9.99 ms |
| `highlight_bash_2m` | 274.05 ms, 273.17 to 277.19 | 276.74 ms, 270.12 to 278.37 | +2.69 ms | 8.25 ms |
| `highlight_json_2m` | 204.99 ms, 203.93 to 208.19 | 205.74 ms, 205.49 to 208.14 | +0.75 ms | 4.26 ms |
| `highlight_yaml_2m` | 75.74 ms, 75.13 to 76.31 | 75.90 ms, 74.95 to 76.73 | +0.17 ms | 1.78 ms |
| `highlight_markdown_1m` | 432.18 ms, 431.78 to 439.60 | 433.05 ms, 432.32 to 439.99 | +0.87 ms | 7.82 ms |
| `highlight_equal_javascript_100k` | 26.62 ms, 26.03 to 26.79 | 26.68 ms, 26.46 to 26.98 | +0.06 ms | 0.77 ms |

- Verdict: no measurable difference. The ticket Check holds: in each of the 13 cases, the difference is smaller than the larger run-to-run range.
- Both sides gave the same checksum and the same peak bytes in each case, so both did the same work.
- The two builds run the same parser code. Only the call into the parser goes through a pointer from `dlopen` instead of a linked symbol, so no change was expected.

### What limits each number

- Size: the parse tables. The streams are 2.4 MB of the 9.9 MB `embedded` executable. The rest is bbr code and data.
- `zig build test`: compile work on about 5 cores when cold, and the run of the main test binary, about 1 minute, when warm. Ticket 06 changes neither.
- Release build: the 29 library builds and the pack step add about 5.6 s.
- First frame and first answered input: the start of bbr and the review load. The loader runs on its own task after the first review frame, so it cannot delay them.
- Cold first Spans on macOS: the first `dlopen` of a new file (63 to 88 ms), then the query preparation (about 85 ms). The likely cause of the slow first open is the check of the code signature of a new file by macOS. This is the inference of ticket 05. I did not profile the kernel.
- Warm first Spans: the query preparation, about 80 ms, as in `linked`.
- Linux Memory load: the decode (19 ms) and the software SHA-256 (13 ms) on arm64.
- Steady state: the tree-sitter parse and the query run on one core per case. The harness reports a gap of more than 98% to its instruction ceiling, so the bound is the work of the parser and the query, not the machine. I did not profile it in this ticket.

### Proof that the work happened

- Every size build exited with code 0. Every `embedded` executable ran `bbr grammar status`.
- Every `zig build test` run in the tables exited with code 0 and printed its Build Summary. The one failed run is named above.
- The TUI series: 42 of 42 Spans runs reached a frame with Spans, and the Highlighting of `main.cpp` returned 9 or more Spans. 28 of 28 `embedded` Spans runs ended with `finish cpp ready`. 42 of 42 Input runs changed the screen after the key. No run timed out.
- The capture dump runs: 14 of 14 macOS and 28 of 28 Linux processes exited with code 0 and printed Spans.
- After each temporary patch, `git checkout -- .` and the removal of the new files gave `git status --short` with no output. The final state is branch `m33-builtin-grammar-libraries` at `a8b061c5`, plus this file.
- The large temporary caches, builds, and run folders were deleted after the runs.

### Ticket 07: build folders

Ticket 07 moves each store file into one build folder per build. A warm start sets the time of the build folder at most once a day, and the cleanup of other build folders runs right after that touch. The ticket requires that the warm start does not get slower than at the head of ticket 06.

Method:

- Host and toolchain as in "Method of ticket 06". The series ran on 2026-12-14 with a 1-minute load of 4.1 to 4.6.
- Side A is commit `dffd502d`, the head of ticket 06. Side B is commit `b3550cde`, the head of ticket 07.
  Each side was built once with `-Doptimize=ReleaseSafe` and the default GrammarDelivery (`embedded`) into its own prefix. The probe patch of ticket 06 was applied before each build and reverted after it.
- The probe points are the same on both sides. Two points changed place because the code changed: the pin check marks now wrap the `checkFile` call in the new `openChecked`, and the touch mark is in the new folder touch.
  Both sides also mark the start of the store folder step (`fromFolder`). Side B also marks the start and the end of the cleanup.
- The TUI method of the section "TUI: first frame, first answered input, and first Spans": tmux 140 by 44, `env -i`, the `verify-bbr` fixture with `BBR_VERIFY_CPP=1`, and the small `main.cpp`. Spans runs only, no key.
- Warm store: each side had its own `XDG_CACHE_HOME` for the whole series, filled by one earlier process of the same build.
- A third case, "B, folder 2 days old", used build B with its own `XDG_CACHE_HOME`, also filled by an earlier process of build B.
  Before each run, the driver set the modification time of the build folder to 2 days ago. It also made 3 other build folders with mode 0700 and one file each, 5, 20, and 40 days old. So each run of this case did the folder touch and the cleanup.
- Each cycle ran A, B, and "B, folder 2 days old" in turn. One unreported cycle came first, then 7 reported cycles.

Time from exec, median and range, 7 runs each:

| Side | First review frame (plain) | Frame with Spans | Plain to Spans |
| --- | --- | --- | --- |
| A, ticket 06 | 135.2 ms, 108.7 to 153.5 | 231.3 ms, 200.5 to 260.1 | 95.8 ms, 91.6 to 114.0 |
| B, ticket 07 | 135.2 ms, 123.9 to 157.4 | 232.4 ms, 218.5 to 261.7 | 97.0 ms, 93.8 to 104.4 |
| B, folder 2 days old | 139.8 ms, 114.7 to 171.8 | 235.0 ms, 212.1 to 289.4 | 98.2 ms, 93.5 to 117.6 |

Loader steps of `cpp`, median and range, 7 runs each:

| Step | A, ticket 06 | B, ticket 07 | B, folder 2 days old |
| --- | --- | --- | --- |
| GrammarLibrary request to `finish` | 3.09 ms, 2.86 to 3.95 | 3.20 ms, 2.94 to 3.87 | 3.22 ms, 3.14 to 4.20 |
| Request to the store folder step (store open) | 0.17 ms, 0.14 to 0.97 | 0.22 ms, 0.17 to 1.00 | 0.17 ms, 0.16 to 0.23 |
| Store folder step to pin check (folder stat, touch, cleanup) | 0.01 ms, 0.01 to 0.03 | 0.01 ms, 0.01 to 0.01 | 0.27 ms, 0.24 to 0.53 |
| Cleanup of other build folders | none | none | 0.22 ms, 0.19 to 0.47 |
| Pin check before `dlopen` | 2.52 ms, 2.43 to 2.80 | 2.50 ms, 2.43 to 2.72 | 2.49 ms, 2.42 to 3.05 |
| `dlopen`, lookup, call | 0.31 ms, 0.25 to 0.35 | 0.32 ms, 0.30 to 0.39 | 0.29 ms, 0.26 to 0.60 |
| Query preparation of `cpp` | 84.0 ms, 80.8 to 101.1 | 84.0 ms, 82.3 to 91.5 | 86.6 ms, 81.1 to 103.4 |

- Verdict: no measurable difference. The warm start of ticket 07 is not slower than the warm start of ticket 06. In each row, the ranges of A and B overlap, and the difference of the medians is smaller than the range of each side.
- Request to `finish` is 0.11 ms longer in the median for B. Of this, 0.06 ms is the store open, which in B also opens the build folder and checks its owner and mode. Both values are inside the run-to-run range.
- The once-a-day path costs about 0.27 ms: the stat and the touch of the build folder and the cleanup of 3 other build folders. Request to `finish` stays inside the range of a warm start of ticket 06.
- The frame times of "B, folder 2 days old" have wider ranges than A and B. The loader step to `finish` does not explain that, because it differs by at most 0.4 ms. Noise from other programs is the likely cause. This is an inference.

What limits each number:

- First review frame: the start of bbr and the review load. The loader runs on its own task after the first review frame, so ticket 07 cannot change it.
- Frame with Spans: the first review frame, then the query preparation of `cpp` (about 84 ms), as in ticket 06.
- Request to `finish`: the pin check, 2.5 of 3.1 to 3.2 ms. It reads the 5.8 MB file and computes its SHA-256 on every start, on both sides.
- The once-a-day path: the cleanup, 0.22 ms for 3 folders. Each folder costs an `openat`, a `fstat`, a list, and, for the 40-day folder, an unlink and a `rmdir`.

Proof that the work happened:

- 21 of 21 runs reached `finish cpp ready`, painted the File first with 7 colors and then with 11 colors, and returned Spans for `main.cpp`. No run timed out.
- No reported run of any side unpacked a file. So all 21 runs were warm starts.
- No run of A or B did a touch or a cleanup. 7 of 7 runs of "B, folder 2 days old" did the touch and the cleanup.
- After each A run, the store held one file, `bbr/grammar-libraries/macos-aarch64/bbr-grammar-cpp-<16 hex>.dylib`, 5,768,488 bytes, mode 0600.
  After each B run and each run of "B, folder 2 days old", the store held that file in `bbr/grammar-libraries/macos-aarch64/<16 hex>/`, with the same size and mode.
- After each run of "B, folder 2 days old", the 40-day folder was gone, the 5-day and 20-day folders stayed, and the build folder had the time of the run.
- After the runs, `git checkout -- .` and the removal of `src/probe.zig` gave `git status --short` with no output. The final state is branch `m33-builtin-grammar-libraries` at `b3550cde`, plus this file.
- The drivers, the raw data, and the summary are in `<tmp>/m33t06/M7/`. They are not committed.

## Pinned liblzma encoder

The operator asked for a pin of the compressor itself.
A second spike built the encoder of liblzma from XZ Utils source as a Zig package and compared it with the `xz` program.

### Method of the liblzma spike

- Host: the same Apple M5 Pro, macOS 27.2.1, Zig 0.16.0. Source: commit `74d78b43` in a temporary detached Worktree. I removed the Worktree and committed no spike.
- Package: the GitHub archive of the tag `v5.8.5` (peeled commit `4ff438ec456af147cd881dc2e168c7d555ef5b51`).
  Later, `zig fetch` of the Git URL with that commit gave the hash `N-V-__8AAE-6cQAbuqGT78PlJ98XowzdBt_Bs8y9lTUQuKd9`.
  `diff -rq <archive>/src <git package>/src` and `diff -q` of `COPYING.0BSD` printed no difference.
- `build.zig` compiled 25 C files of `src/liblzma` as a static library for the host, `ReleaseFast`, with the macros of the SPEC section "Compression with xz".
  A Zig host tool linked it through `@cImport` and wrote one stream per library with preset 9e, a 16 MiB dictionary, one LZMA2 filter, and no check.
- Inputs: the 29 `macos-aarch64` and the 29 `linux-x86_64` GrammarLibraries of the xz spike.
- References: the streams of the `xz` 5.8.4 program with `env -i` and the flags of the section "Method of the xz spike".
- The Linux builds ran in OrbStack containers with the official Zig 0.16.0 Linux toolchains.
- The load average was between 2 and 5 on the host during the macOS timings.

The 25 files:

```text
common/common.c common/block_util.c common/filter_common.c common/index.c
common/stream_flags_common.c common/vli_size.c common/block_encoder.c
common/block_header_encoder.c common/filter_encoder.c common/filter_flags_encoder.c
common/index_encoder.c common/stream_encoder.c common/stream_flags_encoder.c
common/vli_encoder.c check/check.c check/crc32_fast.c lz/lz_encoder.c
lz/lz_encoder_mf.c lzma/lzma_encoder_presets.c lzma/lzma_encoder.c
lzma/lzma_encoder_optimum_fast.c lzma/lzma_encoder_optimum_normal.c
lzma/lzma2_encoder.c lzma/fastpos_table.c rangecoder/price_table.c
```

### Equal bytes

| Tool built on | Run on | `macos-aarch64` streams equal to `xz` 5.8.4 | `linux-x86_64` streams equal to `xz` 5.8.4 |
| --- | --- | ---: | ---: |
| macOS arm64, native | macOS arm64 | 29 of 29 | 29 of 29 |
| Linux arm64 container, native | Linux arm64 | 29 of 29 | 29 of 29 |
| Linux arm64 container, cross to amd64 | Linux amd64 container | 29 of 29 | 29 of 29 |

- `std.compress.xz.Decompress` decoded all 58 streams to bytes equal to the libraries, with SHA-256 pins that a separate script stored before the compression.
  A pin with one changed byte failed with `PinMismatch`.
- A native build of the tool in the amd64 container failed in Zig's `translate-c` helper with `rosetta error: bss_size overflow`.
  The liblzma files themselves compiled. The amd64 container runs under the x86_64 emulation of the Apple host, so this is no evidence about real x86_64 hardware.
- An earlier configuration on macOS arm64 without `TUKLIB_FAST_UNALIGNED_ACCESS` also gave the reference bytes. It also used another encoder API, so the run shows equal bytes, but no exact speed of the macro.

### Cost of the pinned encoder

| Measure | Value | Runs |
| --- | --- | ---: |
| Cold build of the library and the tool, macOS, empty caches | 22.50 s. The tool compile took 17 s of it, the library 0.57 s. | 1 |
| Cold build, Linux arm64 container | 28.83 s. The tool compile took 23 s of it, the library 0.24 s. | 1 |
| Warm build, macOS | 0.21 s median, 0.21 to 0.21 s | 5 |
| Warm build, Linux arm64 container | 0.054 s median, 0.053 to 0.059 s | 5 |
| 29 `macos-aarch64` libraries one after another, tool | 9.74 s median, 9.65 to 9.78 s | 5 |
| The same, `xz` 5.8.4 program | 10.12 s median, 10.09 to 10.18 s | 5 |
| 29 `linux-x86_64` libraries, tool | 9.69 s median, 9.64 to 9.70 s | 5 |
| The same, `xz` 5.8.4 program | 10.06 s median, 10.03 to 10.13 s | 5 |
| Peak RSS of the `sql` compression, tool and `xz` | 154,861,568 and 142,540,800 bytes | 1 each |

What limits each number:

- Most of the cold build is the tool compile, not liblzma.
  A cold Zig cache also builds the `translate-c` helper for the first `@cImport`. bbr already uses `@cImport` in `src/highlight/` and `src/persist/`, so a cold bbr build pays for that helper anyway. I did not measure a cold bbr build with and without the tool.
- The compression runs on one core. The `sql` run used 2.40 s of user CPU in 2.42 s.
- The tool and the program run the same encoder code, so their times differ by only 4%. I did not profile the difference.
- The tool holds the whole input and output in memory, which likely explains the 12 MB more peak RSS.

### Fixture of the pinned encoder

Ticket 03 added `tests/fixtures/xz_pack_input.bin` for the step `test-grammar-libraries`.
A Python script with a fixed linear congruential generator wrote it once: random runs, runs of one byte, and copies of earlier parts up to 1 MiB back.
So the encoder finds matches across the whole file, and no vendor update or target changes it.

| Value | Bytes or SHA-256 |
| --- | --- |
| Fixture size | 1,048,576 |
| Fixture SHA-256 | `1515bf406a920421f71e3024ac2714040167276b7b4251652e8176a91c230b9a` |
| Stream size | 269,388 |
| Stream SHA-256, `tools/xz_pack.zig` on macOS arm64 | `a75381698afb542a4577d81c4245c28039be6f97a8efd5859aedf129cb5a4976` |
| Stream SHA-256, `xz` 5.8.4 with `env -i` and the flags of the section "Method of the xz spike" | `a75381698afb542a4577d81c4245c28039be6f97a8efd5859aedf129cb5a4976` |

`build.zig` pins the value as `xz_pack_fixture_sha256`. CI checks it on the four runners.
The ticket 03 comments hold the size and time measurements of the build.

## xz GrammarLibraries

### Method of the xz spike

- Host: Apple M5 Pro, 18 cores. `sw_vers` printed macOS 27.2.1, build 26B131. `zig version` prints `0.16.0`.
- Source: commit `d692b447` in a temporary detached Worktree. It is the merge of `origin/main` `007f4dc4` into this branch.
  The spike patch, the scripts, and the raw samples stayed outside the repository. I removed the Worktree and committed no spike.
- The spike repeats the flate spike of the section "The spike" below, with one change.
  A host script runs the command of the SPEC section "Compression with xz" once per library, with `XZ_OPT` and `XZ_DEFAULTS` removed:

  ```sh
  xz --format=xz --check=none --threads=1 --lzma2=preset=9e,dict=16MiB --no-adjust --stdout
  ```

- Local `xz` is XZ Utils 5.8.4 from Homebrew. macOS has no `/usr/bin/xz`.
- The load average was between 5 and 10 during most runs, from other agents. One build of another agent raised it to 35.
  The tables name the series that ran under that load.

### Executable size with xz

Bytes of `zig-out/bin/bbr`, `-Doptimize=ReleaseSafe`, all from one source tree in one session.

| Target | `linked` | No parser and no blob | Embedded xz | Embedded minus no blob | Stream sum |
| --- | ---: | ---: | ---: | ---: | ---: |
| `macos-aarch64` | 58,435,104 | 8,608,016 | 11,071,872 | 2,463,856 | 2,447,852 |
| `linux-x86_64` | 101,677,216 | 50,526,864 | 52,920,448 | 2,393,584 | 2,389,772 |

What limits each number:

- On `macos-aarch64`, the embedded executable is 81.1% smaller than the `linked` executable, and 1,904,576 bytes smaller than the flate spike.
  The `linked` size differs from the flate run by 15,632 bytes, because the source now holds the merge of PR #80.
- The streams are 43.9% smaller than the std flate blobs. The raw library sum is 50,954,624 bytes, the same as in the flate run, and `sql` has the same SHA-256.
- On macOS, `__TEXT` grows by the stream sum plus 36 bytes. With the table, the layout, and the ad hoc signature, the executable grows by 16,004 bytes more than the stream sum.
- On `linux-x86_64`, 40,707,243 bytes are `.debug_*` sections. Without them, the file would be about 12.2 MB. I computed this. I did not strip it.

Proof that the work happened:

- Both embedded executables print `bbr --version`. The Linux one ran in an amd64 `ubuntu:24.04` container.
- `nm` finds only the stub `tree_sitter_sql` in the embedded executable.
- `std.compress.xz.Decompress` decoded all 58 streams of both targets to bytes with the size and the SHA-256 of their library.

### Stream size per GrammarLibrary with xz

Bytes on `macos-aarch64`, with the flags above.
`-9e` instead of `--lzma2=preset=9e,dict=16MiB` gives the same size for each library.
The two streams differ only in the dictionary property and its header CRC.

| Grammar | Raw | xz |
| --- | ---: | ---: |
| sql | 11,790,728 | 413,528 |
| kotlin | 5,929,672 | 180,200 |
| cpp | 5,768,488 | 234,584 |
| c_sharp | 5,469,872 | 174,616 |
| swift | 4,489,240 | 222,648 |
| odin | 2,268,136 | 124,504 |
| ruby | 2,220,696 | 106,620 |
| bash | 1,569,864 | 131,588 |
| tsx | 1,496,392 | 96,812 |
| typescript | 1,463,568 | 92,132 |
| rust | 1,168,840 | 79,208 |
| php | 1,136,840 | 72,932 |
| groovy | 970,712 | 57,096 |
| c | 741,000 | 48,340 |
| zig | 740,072 | 36,960 |
| markdown | 497,856 | 48,668 |
| markdown_inline | 496,760 | 47,496 |
| python | 494,856 | 48,108 |
| javascript | 462,512 | 39,240 |
| java | 444,840 | 36,476 |
| go | 264,440 | 28,664 |
| yaml | 249,112 | 29,444 |
| css | 232,584 | 18,248 |
| make | 199,176 | 27,496 |
| xml | 101,256 | 15,832 |
| dockerfile | 101,056 | 16,440 |
| html | 68,344 | 8,792 |
| toml | 67,336 | 8,020 |
| json | 50,376 | 3,160 |
| Sum | 50,954,624 | 2,447,852 |

### Cost of the compression in the build

| Measure | `--lzma2=preset=9e,dict=16MiB` | `-9e` | Runs |
| --- | ---: | ---: | ---: |
| 29 libraries one after another, seconds, median and range | 10.78 (10.71 to 11.02) | 10.95 (10.76 to 12.76) | 5 each, alternating |
| `sql` alone, seconds, median | 2.65 | 2.68 | 5 each |
| Peak RSS of the `sql` compression, bytes, median | 142,721,024 | 176,259,072 | 5 each |

What limits each number:

- One core. A `sql` compression used 2.83 s of user CPU in 2.91 s, with no block input or output.
- The two time ranges overlap, so the dictionary changes no time that this run can see. It lowers the peak memory by 19%.
- An empty `xz` process takes a median of 8 ms, which is most of the time for the smallest libraries.
- The build runs one command per library, so the build can run several at once. `sql` alone is the shortest possible wall time, about 2.7 s.

### Byte-equal streams

| Run | Streams that differ from local 5.8.4 with `-T1` |
| --- | ---: |
| The same command again, 58 libraries | 0 |
| `-T0`, 29 `macos-aarch64` libraries | 29. Each is 8 bytes longer. |
| No `-T`, 29 `macos-aarch64` libraries | 29. Equal to `-T0`. |
| `XZ_OPT=--block-size=1MiB` not removed, 29 `macos-aarch64` libraries | 12. The sum grows to 2,618,760 bytes. |
| XZ Utils 5.2.5 (`ubuntu:22.04`, arm64), 58 libraries | 0 |
| XZ Utils 5.4.5 (`ubuntu:24.04`, arm64), 58 libraries | 0 |
| XZ Utils 5.4.5 (`ubuntu:24.04`, amd64), 58 libraries | 0 |
| XZ Utils 5.8.1 (`debian:trixie`, arm64), 58 libraries | 0 |
| XZ Utils 5.8.5 (`alpine:latest`, arm64), 58 libraries | 0 |

- Each container also decoded its 58 streams with its own `xz` and compared them with the libraries. All 290 comparisons passed.
- The `xz` manual, section "Compressed output may vary", says that the output can differ between versions with the same options.
  So the table shows equal streams for these versions only. It is not a promise for later versions.

### Decode and first use of `sql` with xz

A ReleaseSafe test program decodes the `sql` stream from memory into an 11,790,728-byte buffer with `std.compress.xz.Decompress`, then computes the SHA-256.
It checks the size and the SHA-256 after each decode.

| Step | Median | Range | Samples |
| --- | ---: | ---: | ---: |
| Decode, 5 per process | 24.20 ms | 23.67 to 35.53 ms | 35 in 7 processes |
| SHA-256 of the decoded bytes | 3.84 ms | 3.79 to 4.28 ms | 35 in 7 processes |
| Peak RSS of one decode and hash | 67,715,072 bytes | equal in all runs | 5 processes |

Then the program ran the first-use path once per process, with a new file name in each process:

| First-use step for `sql`, xz, 7 processes | Median | Range |
| --- | ---: | ---: |
| Decode | 26.52 ms | 25.61 to 28.30 ms |
| SHA-256 of the decoded bytes | 3.88 ms | 3.79 to 4.13 ms |
| Write the `.partial-` file and rename it | 1.44 ms | 1.16 to 1.60 ms |
| Read the file and check its SHA-256 | 4.49 ms | 4.36 to 4.78 ms |
| First `std.DynLib.open`, lookup, and call | 112.81 ms | 95.21 to 167.39 ms |
| Whole path, timed as one | 148.35 ms | 131.59 to 204.17 ms |

What limits each number:

- The decode runs on one core at 487 MB/s of output. The SHA-256 runs at 3.07 GB/s. The disk takes no part.
- The decode is 18% of the whole first use. The first open is 76% of it.
- An earlier series of the same runs overlapped a load of 35 and gave a decode median of 57 ms. The tables above come from the later, quieter series.
- The first open took 81 ms in the flate run and 113 ms here. The decoder does not touch the open, so the difference is load or a change of the host OS. I did not trace it.
- So xz costs roughly 14 ms more decode than std flate for `sql`, 24 ms against 10 ms. This compares two sessions on different host OS versions, so it is a rough size, not a precise comparison.
  The first use is still about 150 ms, and the first open is most of it.
- The decode of one 11.8 MB library needs about 68 MB of peak RSS for the whole test process. The test holds the stream, the output buffer, and the decoder's growing buffer.

### Load from memory

[SPEC](SPEC.md) section "Load from memory" holds the findings and the sources.
The Linux spike ran in Docker on the OrbStack kernel 7.2, glibc 2.36, arm64 and amd64.
A `memfd_create` with `MFD_CLOEXEC | MFD_EXEC`, a write of a 12 MB test library, `dlopen` of `/proc/self/fd/<fd>`, `dlsym`, the call, and `dlclose` took 3.7 to 4.1 ms, one sample per case.
This excludes the decode and the SHA-256 above.
These timings come from a synthetic library and are a rough size, not a comparison.

## Embedded GrammarLibraries

These are the measurements with std flate, before the operator chose xz.

### The spike

The spike changed `build.zig` and one line in `src/main.zig`.
It added the option `-Dspike-embed=true`:

- The executable gets the runtime and the queries, but no parser source.
  A generated C file defines each `tree_sitter_<name>` as a function that returns `NULL`.
- Each BuiltInGrammar parser becomes a dynamic library with `.strip = true` and `-ffile-prefix-map=<build root>=.`.
  It uses the same target as the executable.
- A host tool, built from `tools/spike_pack.zig` with 30 lines of Zig, reads each library.
  It computes the SHA-256, compresses the bytes with `std.compress.flate.Compress` (raw container, level `best`), and writes one `.deflate` file per library.
  It also writes a Zig file with one `@embedFile` per blob, the raw size, and the SHA-256.
- `main` passes the address of the blob table to `std.mem.doNotOptimizeAway`, so the linker keeps every blob.
- `-Dspike-ref=false` drops that reference. The executable then has no blobs. This build is the same as the `library` build of the earlier sections.

### Which codecs Zig 0.16 std has

| Codec | Decoder in std | Encoder in std |
| --- | --- | --- |
| flate (raw, zlib, gzip) | `std.compress.flate.Decompress` | `std.compress.flate.Compress`, levels 1 to 9 |
| zstd | `std.compress.zstd.Decompress` | none |
| xz | `std.compress.xz.Decompress` | none |
| lzma, lzma2 | `std.compress.lzma`, `std.compress.lzma2` | none |

The listing of `lib/zig/std/compress/` gives this table.
So only flate can compress in the build with std alone.
zstd or xz in the build need a `zstd` or `xz` program on the build machine, or a vendored C encoder.

### Compressed size per GrammarLibrary

Bytes on `macos-aarch64`.
"std flate" is the output of the spike tool, which the executable embeds.
The other columns come from the command-line programs on the same libraries, for comparison.

| Grammar | Raw | std flate `best` | `gzip -9` | `zstd -19` | `xz -9e` |
| --- | ---: | ---: | ---: | ---: | ---: |
| sql | 11,790,728 | 886,227 | 872,796 | 486,711 | 413,544 |
| kotlin | 5,929,672 | 418,942 | 411,593 | 214,226 | 180,216 |
| cpp | 5,768,488 | 448,444 | 441,026 | 271,907 | 234,600 |
| c_sharp | 5,469,872 | 336,485 | 329,110 | 206,093 | 174,632 |
| swift | 4,489,240 | 391,646 | 383,993 | 264,757 | 222,664 |
| odin | 2,268,136 | 199,597 | 196,021 | 145,407 | 124,520 |
| ruby | 2,220,696 | 177,277 | 174,281 | 124,731 | 106,636 |
| bash | 1,569,864 | 199,738 | 197,361 | 154,513 | 131,604 |
| tsx | 1,496,392 | 147,010 | 144,019 | 112,865 | 96,828 |
| typescript | 1,463,568 | 142,918 | 139,878 | 108,689 | 92,148 |
| rust | 1,168,840 | 123,934 | 121,586 | 95,521 | 79,224 |
| php | 1,136,840 | 118,485 | 115,666 | 88,428 | 72,948 |
| groovy | 970,712 | 100,966 | 98,955 | 68,173 | 57,112 |
| c | 741,000 | 78,265 | 76,620 | 57,280 | 48,356 |
| zig | 740,072 | 56,026 | 55,130 | 43,741 | 36,976 |
| markdown | 497,856 | 74,368 | 73,268 | 57,356 | 48,684 |
| markdown_inline | 496,760 | 72,349 | 71,733 | 55,363 | 47,512 |
| python | 494,856 | 68,814 | 67,954 | 55,927 | 48,124 |
| javascript | 462,512 | 55,672 | 54,958 | 45,338 | 39,256 |
| java | 444,840 | 54,335 | 53,207 | 44,378 | 36,492 |
| go | 264,440 | 41,468 | 40,869 | 33,797 | 28,680 |
| yaml | 249,112 | 41,322 | 40,757 | 33,760 | 29,460 |
| css | 232,584 | 26,097 | 26,045 | 20,653 | 18,264 |
| make | 199,176 | 38,833 | 38,002 | 32,062 | 27,512 |
| xml | 101,256 | 21,145 | 20,973 | 18,088 | 15,848 |
| dockerfile | 101,056 | 21,205 | 21,107 | 18,582 | 16,456 |
| html | 68,344 | 11,125 | 11,103 | 9,719 | 8,808 |
| toml | 67,336 | 10,206 | 10,197 | 8,863 | 8,036 |
| json | 50,376 | 3,764 | 3,787 | 3,281 | 3,176 |
| Sum | 50,954,624 | 4,366,663 | 4,291,995 | 2,880,209 | 2,448,316 |

What limits each number:

- The parse tables are sparse arrays with many repeated values, so each codec shrinks them 12 to 21 times.
  The raw sum equals the `macos-aarch64` sum in the section "Raw GrammarLibrary size" to the byte, so the spike built the same libraries.
- std flate at level `best` is 1.7% larger than `gzip -9`.
  Both use a 32 KiB window, which limits how far back a match can reach.
- `zstd -19` and `xz -9e` use windows of several MiB and stronger entropy coding, so they find matches across the whole table.
  `xz -9e` is 44% smaller than std flate.

For `linux-x86_64`, the blobs and the table add 4,288,968 bytes to the executable.
That number is the size difference of the two executables below, not a sum of single blobs.

### Executable size

Bytes of `zig-out/bin/bbr`, all from one source tree in one session.

| Target | `linked` | No parser and no blob | Embedded std flate | Embedded minus no blob |
| --- | ---: | ---: | ---: | ---: |
| `macos-aarch64` | 58,419,472 | 8,608,352 | 12,976,448 | 4,368,096 |
| `linux-x86_64` | 101,662,920 | 50,511,792 | 54,800,760 | 4,288,968 |

What limits each number:

- On `macos-aarch64`, the embedded executable is 77.8% smaller than the `linked` executable.
  The blobs and the table add 4,368,096 bytes.
  The blob sum is 4,366,663 bytes, so the table and the alignment add 1,433 bytes.
- On `linux-x86_64`, 40,699,620 bytes of the embedded executable are `.debug_*` sections. `objdump -h` gave the section sizes.
  Without them, the embedded executable is about 14.1 MB.
  Stripping the release debug information is a separate ticket outside M33.
- With `xz -9e` instead of std flate, I computed about 11,058,101 bytes for `macos-aarch64`.
  The xz spike built 11,071,872 bytes. The section "Executable size with xz" explains the difference.

Proof that the work happened:

- Each build exited with code 0.
- The embedded executable runs `bbr --version`.
- `nm` finds one `tree_sitter_sql` symbol in the embedded executable, the stub.
- The executable grew by the blob sum plus 1,433 bytes, so the linker kept every blob.

### Release archive size

The release packs the executable with `tar -czf`.
`gzip -6` of the executable approximates the archive.

| Executable | Raw | `gzip -6` |
| --- | ---: | ---: |
| `linked`, `macos-aarch64` | 58,419,472 | 7,742,838 |
| Embedded, `macos-aarch64` | 12,976,448 | 7,347,436 |
| `linked`, `linux-x86_64` | 101,662,920 | 19,078,830 |
| Embedded, `linux-x86_64` | 54,800,760 | 18,144,371 |

The archive shrinks by only 5%, because gzip already compressed the parse tables in the `linked` archive.
So the embed design shrinks the installed executable, not the download.

### Decode time for `sql`

A test program, built with `-OReleaseSafe -lc`, reads the blob into memory and decodes it into an 11,790,728-byte buffer.
Then it computes the SHA-256 of the output with `std.crypto.hash.sha2.Sha256`.
Each process decoded 5 times. 7 rounds ran the three codecs in turn: flate, zstd, xz, flate, and so on.

| Codec | Blob bytes | Decode, median of 35 | Range |
| --- | ---: | ---: | ---: |
| std flate | 886,227 | 10.12 ms | 9.41 to 11.24 ms |
| std zstd | 486,711 | 37.58 ms | 32.94 to 65.18 ms |
| std xz | 413,544 | 29.23 ms | 27.02 to 34.89 ms |

The SHA-256 of the 11.8 MB output took a median of 4.1 to 4.2 ms for each codec, in a range of 3.97 to 5.56 ms.

What limits each number:

- `sample` ran on a process that decoded the flate blob 400 times.
  The top frames are `Decompress.streamInner`, `peekBitsShort`, `takeBits`, and `writeMatch`, plus the SHA-256 rounds and `memmove`.
  So one core decodes bits and copies matches. The disk takes no part, because the blob is in memory.
- flate writes 1.16 GB/s of output. zstd and xz in std are slower here, although their blobs are smaller.
  zstd is 3.7 times slower than flate, and xz is 2.9 times slower.
- The SHA-256 runs at about 2.9 GB/s. This is in the range of the hardware SHA-256 instructions of one core.

Proof that the work happened:

- Each decode produced the SHA-256 that starts with `c2c07369`, the SHA-256 of the built `sql` library.
- A size check fails the run when the output is shorter than the raw size. No run failed.

### First use of a GrammarLibrary on macOS

The same program then ran the full first-use path once per process.
It decoded the blob, hashed it, wrote a `.partial-` file, and renamed it to a new file name.
Then it read the file again, hashed it, opened it with `std.DynLib.open`, looked up `tree_sitter_<name>`, and called it.
Each process used a new file name, so each open was the first open of that file.

| Step for `sql`, std flate, 7 processes | Median | Range |
| --- | ---: | ---: |
| Decode | 10.24 ms | 9.80 to 10.56 ms |
| SHA-256 of the decoded bytes | 4.08 ms | 4.03 to 4.36 ms |
| Write the `.partial-` file and rename it | 1.74 ms | 1.35 to 2.65 ms |
| Read the file and check its SHA-256 | 5.56 ms | 5.21 to 7.22 ms |
| First `std.DynLib.open`, lookup, and call | 81.06 ms | 77.56 to 190.17 ms |

The zstd and xz runs had the same medians for every step except the decode, within 3 ms.

A second series compared the first open of `json` and `sql` in alternate processes, 7 of each:

| First `std.DynLib.open` | Median | Range |
| --- | ---: | ---: |
| `json`, 50,376 bytes | 24.23 ms | 22.66 to 33.19 ms |
| `sql`, 11,790,728 bytes | 75.20 ms | 73.41 to 100.82 ms |

What limits each number:

- The first open of a new file limits the first use. It is about 80% of the path for `sql`.
  It has a fixed part of about 23 ms. A line through the two medians gives about 4.3 ms per MB. I computed this from two points, so it is a rough slope.
  The section "Open of a file that an earlier process opened" shows that a later process opens the same file in under 1 ms.
  The likely cause is the macOS check of the code signature of a new file.
  This is a guess. The run did not trace it.
- The section "Open of a file that an earlier process opened" saw single first opens of up to 226 ms. These runs saw up to 190 ms.
  The cause of these outliers is not known.
- So the first use of `sql` on a machine costs about 100 ms before the query preparation.
  I computed this as the sum of the step medians, 102.7 ms. The sum of the step ranges is 98 to 215 ms. No single run timed the whole path.
  A later process skips the decode and the write.
  The read and check took 5.56 ms in these runs, right after the write, so the page cache was warm. A later process with a cold cache can take longer.
  The open of a file that an earlier process opened took under 1 ms in the Python runs of the earlier section.
- The decode is 10% of the first-use path with flate and about 25% with xz.
  So the codec choice changes the first use by about 20 ms for `sql`, and the open dominates either way.
- The loader runs off the input and paint path, so the reviewer sees plain text during that time, not a stall.
  This is a design claim, not a measurement. Ticket 06 measures it.
- Linux was not measured, because this host cannot run the Linux libraries.

## Earlier measurements: libraries without the embed

These measurements ran on 2026-12-13 for the download design.
The embed design keeps them for the raw sizes and the build settings.

### Executable size without parser code

| Target | `linked` | `library` | Change |
| --- | ---: | ---: | ---: |
| `macos-aarch64` | 58,420,384 | 8,608,960 | -49,811,424 (-85%) |
| `macos-x86_64` | 58,564,428 | 9,345,174 | -49,219,254 (-84%) |
| `linux-x86_64` | 101,662,728 | 50,511,456 | -51,151,272 (-50%) |
| `linux-aarch64` | 102,518,296 | 50,779,576 | -51,738,720 (-50%) |

- On macOS, the `linked` executable is almost all parse tables.
  `__TEXT,__const` is 47,014,584 bytes with `linked` and 666,232 bytes with `library` on `macos-aarch64`.
- On Linux, both executables carry DWARF debug sections in the file.
  The `.debug_*` sections are 42,685,057 bytes (`linked`) and 40,698,408 bytes (`library`) on `linux-x86_64`.
  macOS keeps debug information in the object files, so the macOS numbers have no DWARF.

### Raw GrammarLibrary size

Bytes of each library, built with `strip` and the prefix map:

| Grammar | `macos-aarch64` | `macos-x86_64` | `linux-x86_64` | `linux-aarch64` |
| --- | ---: | ---: | ---: | ---: |
| sql | 11,790,728 | 11,738,707 | 11,751,912 | 11,754,008 |
| kotlin | 5,929,672 | 5,856,240 | 5,854,800 | 5,902,664 |
| cpp | 5,768,488 | 5,670,923 | 5,671,320 | 5,726,992 |
| c_sharp | 5,469,872 | 5,397,421 | 5,399,720 | 5,431,088 |
| swift | 4,489,240 | 4,324,514 | 4,327,480 | 4,464,216 |
| odin | 2,268,136 | 2,251,202 | 2,250,112 | 2,241,144 |
| ruby | 2,220,696 | 2,150,311 | 2,152,352 | 2,178,344 |
| bash | 1,569,864 | 1,459,787 | 1,452,568 | 1,528,120 |
| tsx | 1,496,392 | 1,472,794 | 1,471,112 | 1,467,264 |
| typescript | 1,463,568 | 1,431,829 | 1,435,528 | 1,432,544 |
| rust | 1,168,840 | 1,145,841 | 1,145,608 | 1,133,984 |
| php | 1,136,840 | 1,105,474 | 1,106,352 | 1,104,176 |
| groovy | 970,712 | 915,419 | 912,392 | 938,712 |
| c | 741,000 | 673,872 | 674,424 | 702,120 |
| zig | 740,072 | 705,697 | 704,920 | 700,856 |
| markdown | 497,856 | 422,708 | 416,960 | 466,280 |
| markdown_inline | 496,760 | 405,439 | 397,560 | 457,704 |
| python | 494,856 | 473,113 | 475,288 | 470,200 |
| javascript | 462,512 | 432,671 | 433,464 | 430,688 |
| java | 444,840 | 431,528 | 433,104 | 427,704 |
| go | 264,440 | 235,090 | 233,000 | 228,680 |
| yaml | 249,112 | 207,366 | 210,568 | 210,720 |
| css | 232,584 | 170,465 | 164,872 | 196,072 |
| make | 199,176 | 178,159 | 174,112 | 161,064 |
| xml | 101,256 | 63,756 | 57,960 | 60,032 |
| dockerfile | 101,056 | 79,985 | 76,968 | 60,160 |
| html | 68,344 | 34,889 | 29,152 | 28,104 |
| toml | 67,336 | 38,383 | 33,088 | 31,864 |
| json | 50,376 | 21,434 | 11,072 | 9,160 |
| Sum | 50,954,624 | 49,495,017 | 49,457,768 | 49,944,664 |

- The parse table limits the size. In `sql` on `linux-x86_64`, `.rodata` is 11,661,429 of 11,751,912 bytes.
- The smallest libraries are larger on `macos-aarch64`, because a Mach-O arm64 file aligns its segments to 16 KiB pages.
- Each library exports `tree_sitter_<name>` and, when the Grammar has a scanner, its five `tree_sitter_<name>_external_scanner_*` functions.
  It imports only libc functions such as `malloc`, `free`, `memcpy`, and `strcmp`.
- On macOS, the Zig linker signs each library ad hoc.
  The signature identifier and the install name hold the built file name, such as `libbbr-grammar-sql.dylib`.
  So the built file cannot hold its own digest. The store file name adds the digest after the build.

### Open of a file that an earlier process opened

Python `ctypes.CDLL` opened the same file in 3 later processes on `macos-aarch64`.
The open and the call of `tree_sitter_<name>` took 0.44 to 0.59 ms for `sql` and 0.28 to 0.39 ms for `json`.
The first open of a new file in that session took 87 to 226 ms for `sql` and 23 to 143 ms for `json`, 4 files in 4 processes.

### Byte-equal GrammarLibraries

Each experiment built all 116 libraries of the four targets twice, with new empty caches.
The table counts the libraries whose SHA-256 differs between the two builds of a row.

| Experiment | macOS (58 libraries) | Linux (58 libraries) |
| --- | ---: | ---: |
| Same Worktree, same cache path, no `strip` | 58 differ | 0 differ |
| Same Worktree, other cache path, no `strip` | 58 differ | 0 differ |
| Same Worktree, other cache path, `strip` | 0 differ | 0 differ |
| Other Worktree path, an unrelated change in `src/main.zig`, `strip` | 0 differ | 18 differ |
| Other Worktree path, an unrelated change in `src/main.zig`, `strip` and prefix map | 0 differ | 0 differ |

- On macOS without `strip`, each library holds debug stabs with the path and the modification time of each object file.
- On Linux, 9 Grammars per target hold the absolute path of their `scanner.c`, because glibc's `assert` stores `__FILE__`.
  With `-ffile-prefix-map`, the path is relative and the bytes are equal.

In the embed design, the pin and the blob come from the same build, so a correct load does not need byte-equal builds.
Byte-equal builds still let a new bbr version reuse an unpacked file of an older version when the parser did not change.
`strip` and the prefix map also keep the build path out of the file.
