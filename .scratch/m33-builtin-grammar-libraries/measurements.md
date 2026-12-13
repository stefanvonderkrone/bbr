# M33 measurements

This file records the measurements for the [SPEC](SPEC.md).
The section "Pinned liblzma encoder" holds the measurements of the encoder that the build compiles.
The section "xz GrammarLibraries" holds the measurements for the codec that the operator chose, xz, made with the `xz` program.
The section "Embedded GrammarLibraries" holds the earlier measurements with std flate.
The sections after it hold the measurements of the download design.
The embed design still uses them for the raw library sizes and for the build settings.
All measurements ran on 2026-12-13.

## Method

- Host: Apple M5 Pro, 18 cores, macOS 26. `zig version` prints `0.16.0`.
- Source: commit `fdb3b470` in a temporary detached Worktree.
  The earlier sections used commit `a55f74b9`. The two commits differ only in `.scratch/`.
  I removed the Worktrees after the runs, and I did not commit a spike.
- Every executable and every library used `-Doptimize=ReleaseSafe`, as the release does.
- The load average was between 3 and 12, from other agents and desktop programs.
  The size results do not depend on load. The timings do, so each timing has its run count and range.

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
