# M33 measurements without a release

This file records the M33 measurements that need no release.
The [SPEC](SPEC.md) uses them.
The measurements ran on 2026-12-13.

## Method

- Host: Apple M5 Pro, 18 cores, macOS 26. `zig version` prints `0.16.0`.
- Source: commit `a55f74b9` in a temporary detached Worktree.
  I removed the Worktree after the runs.
- A spike changed only `build.zig`.
  I did not commit the spike.
  It added these options:
  - `-Dgrammar-delivery=linked|library`.
    `library` builds each BuiltInGrammar parser (`parser.c` and `scanner.c`) as a dynamic library with `b.addLibrary(.{ .linkage = .dynamic })`.
    The executable then gets a generated C file that defines each `tree_sitter_<name>` as a function that returns `NULL`.
    So the executable links the runtime, the queries, and the GrammarMatch rules, but no parser code.
  - `-Dspike-strip=true` sets `.strip = true` on each library module.
  - `-Dspike-prefix-map=true` adds `-ffile-prefix-map=<build root>=.` to each parser compile.
  - A `grammar-libs` step installs only the libraries.
- Every build used `-Doptimize=ReleaseSafe`, as the release does.
- `native` is the host target, `aarch64-macos` with the macOS 15.0 minimum that `build.zig` sets.
  The other three targets were cross builds with `-Dtarget=x86_64-macos`, `-Dtarget=x86_64-linux-gnu`, and `-Dtarget=aarch64-linux-gnu`.
  The release builds each target natively on its own runner. No run compared a runner build with these cross builds.
- The load average was between 6 and 9, from other agents and desktop programs.
  The size and byte-equality results do not depend on load.
  The load timings do, so they are a ballpark.

## Executable size

| Target | `linked` | `library` | Change |
| --- | ---: | ---: | ---: |
| `macos-aarch64` | 58,420,384 | 8,608,960 | -49,811,424 (-85%) |
| `macos-x86_64` | 58,564,428 | 9,345,174 | -49,219,254 (-84%) |
| `linux-x86_64` | 101,662,728 | 50,511,456 | -51,151,272 (-50%) |
| `linux-aarch64` | 102,518,296 | 50,779,576 | -51,738,720 (-50%) |

Values are bytes of `zig-out/bin/bbr`.

What limits each number:

- On macOS, the `linked` executable is almost all parse tables.
  `__TEXT,__const` is 47,014,584 bytes with `linked` and 666,232 bytes with `library` on `macos-aarch64`.
  This matches the M27 record, where the parser objects explained the growth of `__TEXT,__const`.
- The `library` executable on macOS is below the 12,980,144 bytes of the M13 executable with 8 parsers.
  The brief predicted this.
- On Linux, both executables carry DWARF debug sections in the file.
  The `.debug_*` sections are 42,685,057 bytes (`linked`) and 40,698,408 bytes (`library`) on `linux-x86_64`.
  The same sections are 43,963,301 and 41,903,564 bytes on `linux-aarch64`.
  On `linux-x86_64`, the other sections sum to 58,974,231 bytes (`linked`) and 9,809,650 bytes (`library`).
  macOS keeps debug information in the object files, not in the executable, so the macOS numbers have no DWARF.
  So M33 removes the same parser bytes on each target, and the rest of the Linux executable is debug information.
  `objdump -h` gave the section sizes.

Proof that the work happened:

- `nm` finds one `tree_sitter_sql` symbol in the `library` executable, the stub.
- The `library` executable runs `bbr --version`.
- Each build exited with code 0.

## GrammarLibrary size

Bytes of each library, built with `strip` and the prefix map, as the SPEC requires:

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

What limits each number:

- The parse table limits the size.
  In `sql` on `linux-x86_64`, `.rodata` is 11,661,429 of 11,751,912 bytes.
- The smallest libraries are larger on `macos-aarch64`, because a Mach-O arm64 file aligns its segments to 16 KiB pages.
- The sum per target is close to the parser part of the `linked` executable.
  On `macos-aarch64`, the executable shrinks by 49,811,424 bytes and the libraries sum to 50,954,624 bytes.
  The difference is the headers, the page alignment, and the symbol tables of 29 files.
- One release adds 116 GrammarLibraries with about 200 MB in total, 4 times the sum of one target.
- Without `strip`, the libraries are 0.1% to 1% larger, because they keep debug stabs or DWARF.
  For example, `sql` on `linux-x86_64` keeps 136,569 bytes of DWARF.

Each library exports `tree_sitter_<name>` and, when the Grammar has a scanner, its five `tree_sitter_<name>_external_scanner_*` functions.
It imports only libc functions such as `malloc`, `free`, `memcpy`, and `strcmp`.
On macOS, the Zig linker signs it ad hoc. The signature identifier is the library file name, such as `libbbr-grammar-sql.dylib`.
The install name is `@rpath/libbbr-grammar-sql.dylib`.
So the built file cannot hold its own digest, and the asset name adds the digest after the build.

### Compressed size

`gzip -9` makes a GrammarLibrary about 14 times smaller:

| Grammar on `linux-x86_64` | Raw bytes | gzip -9 bytes |
| --- | ---: | ---: |
| sql | 11,751,912 | 849,279 |
| cpp | 5,671,320 | 432,075 |
| json | 11,072 | 3,299 |

The parse tables are sparse, so they compress well.
The brief sends raw files only. The SPEC asks the operator about this.

## Byte-equal GrammarLibraries

Each experiment built all 116 libraries.
Each build used a new empty local cache and a new empty global cache, and `rm -rf` removed the caches between builds.
The table counts the libraries whose SHA-256 differs between the two builds of a row.

| Experiment | macOS (58 libraries) | Linux (58 libraries) |
| --- | ---: | ---: |
| Same Worktree, same cache path, no `strip` | 58 differ | 0 differ |
| Same Worktree, other cache path, no `strip` | 58 differ | 0 differ |
| Same Worktree, other cache path, `strip` | 0 differ | 0 differ |
| Other Worktree path, an unrelated change in `src/main.zig`, `strip` | 0 differ | 18 differ |
| Other Worktree path, an unrelated change in `src/main.zig`, `strip` and prefix map | 0 differ | 0 differ |

What causes each difference:

- On macOS without `strip`, each library holds debug stabs.
  `nm -ap` shows an `OSO` entry with the path of the object file in the cache and its modification time as the value.
  The time changes with each build.
  So the `LC_UUID`, these bytes, and the ad hoc signature over them change.
  `cmp -l` showed 80 differing bytes in `json`, all in the UUID, the stab table, and the signature.
- On Linux, 9 Grammars per target differ when the Worktree path changes: bash, c_sharp, cpp, html, markdown, php, ruby, xml, and yaml.
  Their scanners call `assert`, and glibc's `assert` stores `__FILE__`.
  `strings` finds the absolute path of `cpp/src/scanner.c` in the library.
  With `-ffile-prefix-map`, the string is `vendors/tree-sitter/cpp/src/scanner.c` and the bytes are equal.
- The unrelated change in `src/main.zig` cannot reach a library, because a library compiles only C files from `vendors/tree-sitter/`.
  The experiment confirms that the libraries do not depend on the Zig sources or the version string.

A separate check compared the host CPU with the baseline CPU on `macos-aarch64`.
All 29 libraries were byte-equal.
This host cannot test the x86_64 runners.
A native target follows the CPU of the build machine, so the SPEC builds GrammarLibraries for a named target with the baseline CPU.
The `macos-aarch64` libraries in this file used the 15.0 minimum that `build.zig` sets. The SPEC keeps that constant.

Result: with `strip`, the prefix map, and a named target, two builds of the same parser sources give byte-equal GrammarLibraries.
So a new bbr release downloads a GrammarLibrary again only when its parser source, its compile flags, or the Zig version change.

## First load of a library

This is a ballpark from one session, not a benchmark.
Python `hashlib` and `ctypes.CDLL` stand in for bbr's SHA-256 check and `std.DynLib.open`.
Python's SHA-256 uses the hardware SHA instructions. I assume that Zig's `std.crypto` also uses them on aarch64, but I did not check it.
The load timings include a call of `tree_sitter_<name>` after the open.

| Step on `macos-aarch64` | sql (11.8 MB) | cpp (5.8 MB) | json (50 KB) |
| --- | ---: | ---: | ---: |
| SHA-256 of the file, median of 7, in 3 processes | 4.3 to 4.6 ms | 2.4 to 4.5 ms | 0.03 to 0.14 ms |
| First `dlopen` of a new file, 4 files in 4 processes | 87 to 226 ms | 47 to 197 ms | 23 to 143 ms |
| `dlopen` of the same file in a later process, 3 processes | 0.44 to 0.59 ms | not run | 0.28 to 0.39 ms |

What limits each number:

- SHA-256 reads 11.8 MB in about 4.5 ms, about 2.6 GB/s.
  That is in the range of the SHA-256 instructions of one core, so the hash is the limit, not the disk.
- The first `dlopen` of a file that the system has not seen costs tens to hundreds of milliseconds.
  A later process opens the same file in under 1 ms.
  It is 23 ms even for a 50 KB file.
  The samples are too few to show that the cost grows with the size.
  The likely cause is the macOS check of a new executable file.
  This is a guess. The run did not trace it.
- So on macOS the first use of a Grammar after a download costs about 25 to 230 ms for the load, plus about 80 ms of query preparation for C++ (ticket 02).
  The SPEC runs the loader off the input and paint path, so the design expects plain text for that time, not a stall.
  This is a design claim, not a measurement.
- Linux was not measured, because this host cannot run the Linux libraries.

## Not measured here

These measurements need a release, a release runner, or the finished loader.
Ticket 09 takes them:

- Time to first frame, time to first answered input, and time to the first Spans of a File.
- Download time of a GrammarLibrary from the release.
- Steady-state Highlighting cost, which must not change.
- Release workflow time before and after.
- Executable and GrammarLibrary sizes from the native release runners.
