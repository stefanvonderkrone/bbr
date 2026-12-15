# M33 BuiltInGrammar libraries on demand

Status: resolved
Milestone: M33

The [M33 brief](brief.md) records the first design and the grilling answers of 2026-12-13.
On 2026-12-13 the operator changed the delivery, and bbr now downloads nothing.
The build compresses each GrammarLibrary and embeds it in the executable.
On first use, bbr unpacks it into a per-user store and loads it with `dlopen`.
The section "Operator answers that change the brief" lists which brief answers this change replaces.
The implementation tickets live in [issues](issues/).
The decision is [ADR-0020](../../docs/adr/0020-builtin-grammar-parsers-ship-as-pinned-grammarlibraries.md).
It changes the delivery model of [ADR-0009](../../docs/adr/0009-built-in-grammars-now-user-grammars-later.md).
The measurements are in [measurements.md](measurements.md).

## Problem Statement

The bbr executable carries the parser code of all 29 BuiltInGrammars.
A ReleaseSafe executable for `macos-aarch64` is 58,435,104 bytes, and one for `linux-x86_64` is 101,677,216 bytes, in the xz spike run.
On `macos-aarch64`, `__TEXT,__const` holds the parse tables and is 47,014,584 bytes.
The parse tables are sparse and compress about 20 times with xz, but the executable stores them raw.

## Solution

The build compiles the parser of each BuiltInGrammar as a shared library, a GrammarLibrary.
It compresses each GrammarLibrary with liblzma, built from pinned XZ Utils source, and embeds the compressed bytes and a SHA-256 pin in the executable.
bbr decodes the bytes with `std.compress.xz`.
The executable links no parser code.

The first time a File needs a Grammar, a loader task finds or makes the GrammarLibrary file.
It reads a read-only package folder first, then the per-user store in the cache home.
If neither holds a file that matches the pin, it unpacks the embedded bytes into the store.
It checks the SHA-256 of the file against the pin before each `dlopen`.
On Linux, when the store cannot give a loaded GrammarLibrary, the loader loads the checked bytes from memory.
macOS has no supported way to do that.
When those steps fail, on both OSes, the loader unpacks into a per-user temp store in `$TMPDIR`, else `/tmp`. Later processes of the user reuse it.
When that also fails, the Grammar shows plain text and one status message.
Until the GrammarLibrary is ready, the File shows plain text.
When it is ready, bbr highlights the admitted File again in place.

The executable keeps the identity of each BuiltInGrammar.
That identity is the name, the GrammarMatch rules, the queries, the Capture map, the Injection catalog, the pin, and the compressed GrammarLibrary.
So a BuiltInGrammar keeps its precedence rules and its Injection rights, and bbr works offline.

An xz spike measured the result.
On `macos-aarch64`, the embedded executable is 11,071,872 bytes, down from 58,435,104 bytes.
The 29 compressed GrammarLibraries and their table add 2,463,856 bytes to it.
On `linux-x86_64`, the embedded executable is 52,920,448 bytes, and 40,707,243 bytes of that are DWARF sections.
A separate ticket outside M33 strips them.

## Operator answers that change the brief

The operator answered on 2026-12-13. These answers are binding:

- The executable embeds the compressed GrammarLibraries.
  bbr has no download, no mirror, no `grammar_download` or `grammar_mirror` setting, no release upload of GrammarLibraries, and no network code for them.
  This replaces brief answer 3, the download parts of answer 4, and answer 5.
  The package folder below replaces answer 10, where a packager filled the store.
- The SHA-256 pin of the unpacked bytes stays.
  bbr checks it before each `dlopen`.
  A damaged or foreign file in the store is replaced by a fresh unpack.
- Each File that opens gets a new load attempt, with at most one attempt in flight per GrammarLibrary.
  This replaces the retry rule of answer 4. The SPEC section "Loader states" says which highlights count as a File that opens.
- bbr reads a read-only package folder `<exe dir>/../lib/bbr/grammar-libraries/<target>/` before the store.
- Stripping the release debug information and `-Dcpu=baseline` are a separate ticket outside M33.
- Option A of [ticket 01](issues/01-decide-how-a-ready-grammarlibrary-reaches-an-admitted-file.md) still applies, because the unpack and the first `dlopen` take time.
  The first use of `sql` on macOS took a median of 148 ms in the xz spike.

The operator answered the four SPEC questions later on 2026-12-13. These answers are also binding:

- The codec is xz, not std flate.
  bbr decodes with `std.compress.xz`.
- In a later answer the same day, the operator asked for a real pin of the compressor.
  The build compiles liblzma of XZ Utils 5.8.5 from a Zig package with a hash, so no `xz` program takes part.
  The section "Compression with xz" gives the package, the settings, and the evidence.
- bbr has no `BBR_GRAMMAR_DIR`.
  The package folder covers a development build, because `zig build -Dinstall-grammar-libraries=true` fills the package folder of `zig-out/bin/bbr`.
  This replaces brief answer 8.
- The store lives in the cache home.
- When the store cannot give a loaded GrammarLibrary, bbr loads it from memory where the OS allows it.
  The section "Lookup order" gives the order, and the section "Load from memory" gives the findings per OS.
- In a later answer the same day, the operator chose a temp store in `$TMPDIR` as the next step, for macOS at least.
  The SPEC also gives it to Linux, after the Memory load. The section "Lookup order" says why.

The brief answers 1, 2, 6, 7, 9, 11, and 12 stand.

## Terms

**GrammarLibrary**:
The shared library that holds the parser of one BuiltInGrammar for one target.
The executable embeds it compressed and pins the SHA-256 of its unpacked bytes.
_Avoid_: plugin, parser download, grammar bundle.

**Embedded GrammarLibrary**: the record in the executable that holds the file name, the size, the SHA-256 pin, and the compressed bytes of one GrammarLibrary.

**GrammarLibrary store**: the per-user folder that holds the unpacked GrammarLibraries of one target. It is a cache. Deleting it loses nothing.

**Package folder**: the read-only folder `<exe dir>/../lib/bbr/grammar-libraries/<target>/` that a package can fill. bbr never writes it.

**Unpack**: decompress an Embedded GrammarLibrary into a file in the GrammarLibrary store.

**Temp store**: the GrammarLibrary store `<temp root>/bbr-grammar-libraries-<euid>/<target_name>/`. The loader uses it after the store and the Memory load fail.

**Memory load**: decompress an Embedded GrammarLibrary into memory, check it, and load it with no file in the store or the package folder. Only Linux has a Memory load.

**Readiness event**: the message from the GrammarLibrary loader to Presentation that a BuiltInGrammar became ready or failed.

**Re-highlight**: a new Highlighting of the retained authored bytes of an admitted File.
It runs after a GrammarLibrary that the first Highlighting awaited becomes ready.

A GrammarLibrary is not a UserGrammar.
A UserGrammar comes from the user, needs a trust prompt, and takes no part in Injection.
A GrammarLibrary comes from the same build as the executable, needs no prompt, and keeps every BuiltInGrammar right.
The doc comments in `src/highlight/` get the term GrammarLibrary in ticket 04.

## Data shapes

### Delivery

```zig
/// `-Dgrammar-delivery=linked|embedded`, in the generated build options.
pub const GrammarDelivery = enum {
    /// Every parser is in the executable, as in M27.
    linked,
    /// The executable embeds each GrammarLibrary compressed and loads it with `dlopen`.
    embedded,
};
```

- `embedded` works for targets whose OS is `macos` or `linux` with a dynamic libc.
  The build fails in `embedded` mode for any other target, with a message that names `-Dgrammar-delivery=linked`.
  A static Linux executable cannot call `dlopen`, so it stays `linked`.
- Ticket 06 made `embedded` the default for the targets that support it. Every other target keeps `linked` as the default.
- `zig build test` uses its own `linked` bbr module and executable, so `-Dgrammar-delivery` does not reach a test.
- The hermetic Capture tests and every test module that calls `addTreeSitter` stay `linked`, as answer 9 says.
- `GrammarLibraries` compiles in both modes, so `zig build test` runs its tests.
  Its table of Embedded GrammarLibraries and its `LoaderOs` are parameters. The section "Load from memory" defines `LoaderOs`.
  The executable passes the generated table and `LoaderOs.native` in `embedded` mode.
  Tests pass a table built from the `bbr-user-grammar-fixture` library of `build.zig` and a counting `LoaderOs`.
- `zig build test` must not compile liblzma, and std has no xz encoder.
  So a test helper writes the `compressed` field of the fixture table itself.
  It writes an xz container whose LZMA2 chunks are uncompressed chunks (control bytes `0x01` and `0x02`), with the CRC32 of std in the headers.
  `std.compress.xz.Decompress` reads such a stream, as the `lzma2.zig` test in std shows.
- A GrammarLibrary uses the same resolved target and the same optimize mode as the executable.
  The separate `-Dcpu=baseline` ticket changes the executable and its GrammarLibraries together.

### Embedded GrammarLibrary table

A host tool, `tools/pack_grammar_libraries.zig`, writes this Zig file in the build.
The executable imports it as the module `grammar_libraries`.

```zig
/// `<os>-<arch>` of the build target, such as `macos-aarch64` or `linux-x86_64`.
pub const target_name: []const u8 = "macos-aarch64";

pub const EmbeddedGrammarLibrary = struct {
    /// The tag of `BuiltInGrammar`, which is the nvim-treesitter name, such as `c_sharp`.
    name: []const u8,
    /// `bbr-grammar-<name>-<first 16 hex digits of sha256>.<dylib|so>`.
    file_name: []const u8,
    /// Bytes of the unpacked GrammarLibrary.
    size: u64,
    /// SHA-256 of the unpacked GrammarLibrary. This is the pin.
    sha256: [32]u8,
    /// One xz stream with one LZMA2 filter and no check, from the tool of the section "Compression with xz".
    compressed: []const u8,
};

pub const entries = [_]EmbeddedGrammarLibrary{
    .{ .name = "sql", .file_name = "bbr-grammar-sql-c2c07369....dylib", .size = 11790728, .sha256 = .{ ... }, .compressed = @embedFile("sql.xz") },
    // one entry per BuiltInGrammar
};
```

- The pack tool `tools/pack_grammar_libraries.zig` reads each linked library and its xz stream, computes the SHA-256 of the library, and copies the stream to `<name>.xz` next to the Zig file.
  No hand-edited checksum exists.
- The tool decodes each stream with `std.compress.xz.Decompress` and compares the size and the SHA-256 with the pin.
  A mismatch fails the build and names the Grammar.
  So the build proves on every run that the std decoder reads what the encoder wrote.
- The executable maps `entries` to `std.EnumArray(BuiltInGrammar, *const EmbeddedGrammarLibrary)` at comptime.
  A missing or extra name is a compile error.
- The build compiles each GrammarLibrary with `.strip = true`, `-ffile-prefix-map=<build root>=.`, and `link_libc = true`.
  [measurements.md](measurements.md) shows that without these settings, the libraries hold object paths, modification times, and the absolute build path.
- The built library keeps the file name `libbbr-grammar-<name>.<ext>`.
  On macOS, its install name and its ad hoc signature hold that name, so the file cannot hold its own digest.
  `file_name` adds the digest. `dlopen` does not depend on the file name.
- `THIRD_PARTY_NOTICES` keeps every parser, because every executable still ships every parser.
  It also gets the 0BSD entry of the build-only `xz` package, as the section "Compression with xz" says.
- `-Dinstall-grammar-libraries=true` installs every GrammarLibrary under its `file_name` into `<prefix>/lib/bbr/grammar-libraries/<target_name>/`.
  That is the package folder of `<prefix>/bin/bbr`.
  The default is false.

### Compression with xz

Zig 0.16 std has an xz decoder and no xz encoder.
So the build compiles the encoder of liblzma from pinned XZ Utils source and runs it as a host tool.
bbr decodes with `std.compress.xz.Decompress`.
No `xz` program on the build machine takes part.

The package:

```zig
// build.zig.zon
.xz = .{
    .url = "git+https://github.com/tukaani-project/xz#4ff438ec456af147cd881dc2e168c7d555ef5b51",
    .hash = "N-V-__8AAE-6cQAbuqGT78PlJ98XowzdBt_Bs8y9lTUQuKd9",
},
```

- The commit is the tag `v5.8.5` of XZ Utils. The release page <https://github.com/tukaani-project/xz/releases/tag/v5.8.5> marks it "Latest" and "stable", released on 2026-12-03, and the tag has a verified signature of Lasse Collin.
  5.8.5 fixes "a data corruption bug in the LZMA2 encoder" (GHSA-vhhh-g38j-pr8q). bbr runs exactly that encoder, so 5.8.5 is the right choice over 5.8.4.
  It also comes well after 5.6.0 and 5.6.1, whose release tarballs held the backdoor of 2024.
- The source is the Git commit, not the release tarball.
  The maintainer's page <https://tukaani.org/xz-backdoor/> says that "XZ Utils 5.6.0 and 5.6.1 release tarballs contain a backdoor" and that the trigger code "was never included in the Git repository".
  The review <https://tukaani.org/xz-backdoor/review.html> says that a "Modified build-to-host.m4 had the backdoor trigger".
  The build compiles only C files of `src/liblzma` and runs no Autotools or CMake file of the package.
- The Git URL ends in the full commit, so `tools/check_dependency_pins.py` accepts it with no change.
  The spike built the GitHub archive of the tag. Later, `diff -rq` showed that the `src/` tree and `COPYING.0BSD` of the Git package equal those of the archive.
- The package has no `build.zig` and no `build.zig.zon`. Zig 0.16 accepts it, and `b.lazyDependency("xz", .{})` with `dep.path(...)` reads its files.

The build:

- `addXzPack` in `build.zig` compiles 25 C files of `src/liblzma` as a static library for `b.graph.host`, in `ReleaseFast` whatever the optimize mode of bbr is.
  The files are the common stream, block, index, and filter encoders, `check/check.c` and `check/crc32_fast.c`, the LZ encoder and match finder, the LZMA and LZMA2 encoders, and the range coder price table.
  [measurements.md](measurements.md) lists them.
- The include folders are `src/liblzma/api`, `src/liblzma/common`, `src/liblzma/check`, `src/liblzma/lz`, `src/liblzma/lzma`, `src/liblzma/rangecoder`, `src/common`, `src/liblzma/simple`, and `src/liblzma/delta`.
  The last two only give headers that the filter table includes. No C file of them is compiled.
- Macros replace `config.h`: `HAVE_STDBOOL_H`, `HAVE__BOOL`, `HAVE_STDINT_H`, `HAVE_INTTYPES_H`, `HAVE_CHECK_CRC32`, `HAVE_ENCODERS`, `HAVE_ENCODER_LZMA1`, `HAVE_ENCODER_LZMA2`, `HAVE_MF_BT4`, `NDEBUG`, and `LZMA_API_STATIC`.
  `TUKLIB_FAST_UNALIGNED_ACCESS` is set when the host CPU is `x86_64` or `aarch64`. It turns on the wide-load match comparison of upstream.
  On macOS arm64, an earlier spike run without it also gave the reference bytes, and it took 13.1 s against 9.7 s for the 29 libraries.
  That run also used another encoder API, so the time difference is not an exact measure of the macro.
  On a Linux host, `_POSIX_C_SOURCE=200809L` is also set, because the C99 headers then declare `sigset_t`.
- The flag is `-std=c99`. No decoder, no CRC64, no SHA-256, no BCJ or delta filter, and no thread code is compiled.
- The host tool `tools/xz_pack.zig` links the library through `@cImport` of `lzma.h`.
  It calls `lzma_lzma_preset(&options, 9 | LZMA_PRESET_EXTREME)`, sets `options.dict_size = 16 << 20`, and calls `lzma_stream_encoder` with one LZMA2 filter and `LZMA_CHECK_NONE`.
  It runs `lzma_code` with `LZMA_FINISH` until `LZMA_STREAM_END`, and it fails on every other status.
- The tool takes `<input> <output>` and an optional third argument, the expected SHA-256 of the output in hex.
  With the third argument, the tool writes the stream, computes its SHA-256, and fails when the value differs.
  The failure message names the input, the actual value, and the expected value.
  The step `test-grammar-libraries` passes `xz_pack_fixture_sha256` of `build.zig` as the third argument for the fixture. The runs for the GrammarLibraries pass no third argument, because the pack tool checks their pins.
- The build runs the tool once per GrammarLibrary with `addRunArtifact`, the library as a file argument, and an output file argument for the stream.
  So the Zig build cache keeps each stream, and the build runs the tool only for a library that changed.
  The tool reads no environment variable.
- Each setting has a reason:

  | Setting | Reason |
  | --- | --- |
  | `lzma_stream_encoder` | It writes the `.xz` container, the only one that `std.compress.xz` reads. It is the single-threaded encoder. |
  | `LZMA_CHECK_NONE` | The std decoder skips the check value, and the SHA-256 pin covers the bytes. |
  | One LZMA2 filter | The std decoder accepts only one filter, and it must be LZMA2. So no BCJ filter. |
  | Preset 9 with `LZMA_PRESET_EXTREME`, dictionary 16 MiB | The same stream sizes as `xz -9e` for all 29 libraries, with less compressor memory. |

- The dictionary must hold the whole library to find matches across it.
  The largest library, `sql`, is 11.8 MB.
  The pack tool fails the build for a library larger than 16 MiB, with a message that names the Grammar and the dictionary size.
  So a larger parser cannot lose compression without notice.

Byte-equal streams:

- The pin of the source removes the version of an outside program from the inputs of the stream.
  A new XZ Utils version reaches bbr only through a change of `build.zig.zon`.
- In the spike, the tool gave the same 58 streams as the `xz` 5.8.4 program with `--format=xz --check=none --threads=1 --lzma2=preset=9e,dict=16MiB`, for the libraries of `macos-aarch64` and `linux-x86_64`.
  The spike had 3 host setups. A tool built on macOS arm64 and a tool built in a Linux arm64 container gave equal bytes. A cross-built Linux amd64 tool, run in an emulated amd64 container, also gave equal bytes.
- A native build of the tool in the amd64 container failed in Zig's `translate-c` helper with `rosetta error: bss_size overflow`.
  I infer that the x86_64 emulation of the Apple host caused it, not liblzma. I did not prove it.
  bbr already uses `@cImport` in `src/highlight/` and `src/persist/`, and CI builds bbr on real x86_64 runners, so the same helper works there.
- The step `test-grammar-libraries` compresses the fixture `tests/fixtures/xz_pack_input.bin` and compares the SHA-256 of the stream with a value pinned in `build.zig`.
  The fixture is a dedicated file, so no vendor update changes it. Ticket 03 makes the value with the tool and checks it with the `xz` 5.8.4 program.
  CI runs the step on all four runners, so it checks equal bytes on each host of CI, also on real x86_64 hardware.
- The encoder does not depend on the optimize mode of bbr, because the tool is always `ReleaseFast`.

Licence:

- Each of the 25 compiled files has `SPDX-License-Identifier: 0BSD`.
  `COPYING` at `v5.8.5` says "liblzma is under the BSD Zero Clause License (0BSD)".
  The GPL files of the package belong to the Autotools build, which bbr does not run.
- The encoder runs only in the build. The bbr executable holds the streams that it wrote, not its code.
- `requireListed` in `build.zig` fails for a Zig package that `zig_packages` does not list, as ticket 16 of M27 decided.
  So `zig_packages` gets `.{ .name = "xz", .licence = "COPYING.0BSD" }`, and `THIRD_PARTY_NOTICES` gets the 0BSD text.
  0BSD asks for no notice, but the list keeps one rule for every Zig package.

Cost:

- `zig build test` compiles no liblzma file, because no test step depends on the pack step.
  Ticket 06 gives the tests their own `linked` executable, so this stays true after `embedded` becomes the default.
- Every build fetches the package once into the Zig cache.
  It is an eager dependency in `build.zig.zon`, and `addNotices` resolves each entry of `zig_packages`, so `.lazy = true` would not help.
  The spike did not measure the Git fetch. The archive of the same tag is 1,856,657 bytes.

### GrammarLibrary store

```text
$XDG_CACHE_HOME/bbr/grammar-libraries/                     mode 0700
  <target_name>/                                           mode 0700
    <build_id>/                                            mode 0700, one build folder per pin set
      bbr-grammar-<name>-<sha16>.<ext>                     mode 0600, the file_name
      .partial-bbr-grammar-<name>-<sha16>.<ext>-<16 hex>   mode 0600, an unpack in progress
```

- `build_id` is the first 16 lowercase hex digits of a SHA-256 over the Embedded GrammarLibrary table: for each entry in `BuiltInGrammar` order, the name, a 0 byte, and the 32 bytes of the pin.
  `buildId(table: *const Table) BuildId` computes it, with `BuildId = [16]u8`. The executable calls it at comptime, and the tests call it on the fixture table.
  `Folders.build_id` carries it into `GrammarLibraries.init`, next to the table.
- Two builds share a build folder exactly when they embed the same bytes. So a new bbr version whose parsers did not change reuses the unpacked files, and no build loads a file of another pin set from its own folder.
  A Debug and a ReleaseSafe build of the same source do not share a build folder, because each GrammarLibrary uses the optimize mode of the executable.

- `src/xdg.zig` gets `cacheHome`: `$XDG_CACHE_HOME`, else `$HOME/.cache`, else null.
  `tools/check_xdg_reads.py` adds `XDG_CACHE_HOME` to its list.
- The store is a cache, because the executable can make each file again.
  So it lives under the cache home, not the data home that the brief named. The operator confirmed this.
- bbr makes `<cache home>/bbr` with mode 0700 when it is missing. Other features share this folder, so bbr does not check its mode for group and others.
- The real path of `<cache home>/bbr` and each folder above it must follow the rule of the temp root in "Temp store". Else the store is not usable and gives `store_io`.
  `dlopen` gets a path built from that real path and `grammar-libraries/<target_name>/<build_id>/<file_name>`.
- `grammar-libraries`, `<target_name>`, and `<build_id>` belong to this feature. They get the rule of the temp store folders in steps 2 and 3 of "Temp store".
  bbr calls `mkdirat` with mode 0700 and accepts `EEXIST`. Then it opens the folder with `openat` and `O_DIRECTORY | O_NOFOLLOW`.
  The owner must be `LoaderOs.euid`, and the mode must give no access to group and others.
- A folder that fails this rule gives `store_io`, and the diagnostic log records `StoreForeign`.
  The Memory load and the temp store then follow, as for each other `store_io`.
  Without this rule, another user who can write a misconfigured cache home could swap the folder between the pin check and the `dlopen`.
- `bbr grammar status` never makes a store folder. When the folders exist and fail the rule, the store line shows `belongs to another user or is open to other users`.
  When a store folder exists but cannot be opened, the store line shows `cannot be opened`.
- The `file_name` keys the store.
  A file is the GrammarLibrary of a pin when its name matches and its size and SHA-256 match the pin.
- An unpack streams the decoder output into a new `.partial-` file and renames it to `file_name`.
  The rename replaces a damaged file in one step.
  The unpack never deletes the file of the current pin before the rename.
- Before the pin check of a file in its build folder, the loader sets the modification time of the build folder to `LoaderOs.now` when the folder is older than 1 day.
  A file keeps its own modification time, because the cleanup reads only the time of build folders.
  The operator chose the touch at most once a day on 2026-12-14. On macOS, a `dlopen` of a file with a new modification time took 38.5 ms, and of an older file 0.3 ms. The folder touch does not change the time of a file.
  A folder with a modification time in the future keeps it. `LoaderOs.now` gives the clock of this rule and of the cleanup, so tests set the time.
- The cleanup runs in the loader task right after the loader made its build folder or set the time of its build folder.
  So it runs about once a day per build, and a warm start in the same day lists no folder.
  An atomic flag per store in the loader lets it run at most once per process for each store (the store and the temp store), also when two loader tasks both set the time.
  Two processes of one build that start at the same moment can both see an old build folder and both clean up. That is harmless, because each delete is checked under its lock.
  A cleanup at startup would list `<target_name>/` on every start. A cleanup only after an unpack would never run in a build that has unpacked all its Grammars.
- The cleanup deletes each other build folder in the same `<target_name>/` whose modification time is older than 31 days.
  The limit is 30 days plus the 1-day touch interval. Only a load from the store sets the time of a build folder. A build folder whose build loaded a GrammarLibrary from this store in the last 30 days is at most 31 days old. So two builds that each load a GrammarLibrary from this store at least once in 30 days never delete each other's folder.
  The folder of an old build goes 30 to 31 days after its last use, at the next daily cleanup of another build.
  The cleanup of a store runs only when some build loads from that store. So the old build folders of a store that no build loads from any more stay until the user deletes the store.
- A load holds an advisory lock on its build folder: `flock(LOCK_SH | LOCK_NB)` on the open build folder, from `openBuild` until the `dlopen` or the unpack of the step ends.
  When a cleanup holds the lock, the load closes the folder, sleeps 10 ms with the cancelable `io.sleep`, and opens it again, with at most 20 tries in all and no sleep after the last. Then the step fails with `store_io` and the closed cause `BuildFolderBusy`. So a cleanup process that is stopped while it holds the lock cannot block the load or `deinit`.
  The cleanup takes `flock(LOCK_EX | LOCK_NB)` on each open candidate. It skips a folder whose lock another process holds, and it reads the age only under the lock. It keeps the lock until after it removes the folder.
  One identity check serves the load and the cleanup: `<name>` in `<target_name>`, read without following a symlink, has the inode of the open folder, and the open folder has at least one link. A deleted folder can give its inode number to a new folder. Linux gives a deleted folder 0 links. macOS keeps the link count but gives new folders new inode numbers.
  After its lock, the load makes the identity check. When a cleanup removed the folder first, the load opens again and makes a new folder.
  Right before it removes a folder, the cleanup makes the identity check and skips the folder when it fails. So a cleanup that locked a folder that another cleanup deleted never removes a new folder that a load made with the same name. The cleanup deletes the files in the folder through the open folder, so only the removal goes by name.
  A lock failure of the cleanup other than a busy lock goes to the diagnostic log as a closed cause, and the cleanup skips the folder. Each lock failure of the load other than `error.Canceled` goes to the diagnostic log, and the load goes on without the lock. On a file system without `flock` support, the cleanup can lock and delete no folder, and each cleanup logs one closed cause for each candidate.
  So no cleanup deletes a file between the pin check and the `dlopen` of a load that holds the lock. A load that goes on without the lock can lose its file in that window. The step then fails with `open_failed`, and the next opened File tries again.
  A process that runs for more than 31 days without a new load can lose its files, but the code that it loaded stays mapped.
- The cleanup considers only entries whose name is 16 lowercase hex digits.
  It opens each with the same owner check as the store folders: `openat` with `O_DIRECTORY | O_NOFOLLOW`, the owner must be `LoaderOs.euid`, and the mode must give no access to group and others. A symlink, a folder of another owner, or a folder open to group or others stays.
  Inside the folder, it deletes only regular files with `unlinkat` on the open folder, then removes the folder. It never follows a symlink.
- A folder that vanishes, or that fails to delete, is harmless. The cleanup records the closed cause in the diagnostic log, with no path, and goes on.
- After a rename, the unpack deletes each `.partial-` file older than 1 hour in its own build folder, from a crash during an unpack.
- M33 is not released, so no store holds files of the old layout directly in `<target_name>/`. bbr does not delete them.
- The package folder has the same file names. bbr only reads it.

### Temp store

The temp store is a second GrammarLibrary store in the temporary folder.
bbr uses it only when the store and, on Linux, the Memory load cannot give a loaded GrammarLibrary.

```text
<temp root>/bbr-grammar-libraries-<euid>/   mode 0700, owned by the user that runs bbr
  <target_name>/                            mode 0700, owned by the user that runs bbr
    <build_id>/                             mode 0700, owned by the user that runs bbr
      bbr-grammar-<name>-<sha16>.<ext>      mode 0600, the file_name
      .partial-...                          mode 0600, an unpack in progress
```

- The temp root is `$TMPDIR` when it is set, absolute, and a folder. Else it is `/tmp`.
  One helper in `src/xdg.zig` resolves it, and `src/tui/presentation_adapter.zig` uses the same helper instead of its own `TMPDIR orelse "/tmp"`.
  On macOS, `$TMPDIR` is a per-user folder such as `/var/folders/<xx>/<id>/T/`. On Linux, `$TMPDIR` is often unset, and `/tmp` is shared by all users.
- `GrammarLibraries` takes the temp root as a parameter, next to the store folder. `main` resolves both from the environment, and tests pass temporary folders.
- The folder name holds the effective user ID, such as `bbr-grammar-libraries-501`.
  The operator named `bbr-grammar-libraries`. Without the user ID, the first user of a shared `/tmp` would own the folder, and every other user of the machine would get `temp_store_foreign`.
  A `sudo` run would also leave a folder of root in the user's `$TMPDIR`. The user ID gives each user and root their own folder.
- The temp store has the same rules as the store: the same file names, the pin check before each `dlopen`, `.partial-` files and an atomic rename, build folders, the folder touch, the lock, and the cleanup of other build folders.
  Only a load from the temp store sets the time of a build folder in the temp store, and only such a load runs the cleanup of the temp store.
  It is the same code with another root and the owner check below.
- Only the first process that needs a Grammar pays the unpack. Later processes find the file, as they do in the store.

The steps of the temp store, in this order:

1. bbr opens the temp root with `O_DIRECTORY`, following symlinks, because `/tmp` on macOS is a symlink to `/private/tmp`.
   It calls `fstat` on the open root.
   The owner of the root must be the effective user ID or 0.
   Group and others must have no write bit, unless the root has the sticky bit, as `/tmp` has.
   bbr resolves the real path of the root and applies the same rule to each folder above it, up to `/`, with `lstat`.
   A root or a folder above it that fails this rule gives `temp_store_foreign`, with the kind `root_open`.
   Without the check above the root, another user who can write a parent folder could rename the root and put another tree in its place before the `dlopen`.
   A root that cannot be opened gives `store_io`.
2. For `bbr-grammar-libraries-<euid>` and then for `<target_name>`, bbr calls `mkdirat` on the open parent with mode 0700 and accepts `EEXIST`.
   Then it opens the folder with `openat` and `O_DIRECTORY | O_NOFOLLOW` and calls `fstat` on the open folder.
   Another failure of `mkdirat` or `openat`, such as `EACCES` on a read-only root, gives `store_io`.
3. The folder must be a folder, not a symlink. `O_NOFOLLOW` makes `openat` fail with `ELOOP` on a symlink, which gives `temp_store_foreign` with the kind `symlink`.
   Its owner must be the effective user ID, else `temp_store_foreign` with the kind `owner` and the owner's user ID.
   Its mode must give no access to group and others (`mode & 0o077 == 0`), else `temp_store_foreign` with the kind `open`.
4. bbr asks `LoaderOs.forbidsExec` on the checked `<target_name>` folder. A noexec temp root gives `store_noexec`.
   Then bbr makes and checks `<build_id>` in `<target_name>` as in steps 2 and 3.
5. bbr reads, writes, and renames files with `openat` and `renameat` on the open folder, and opens each file with `O_NOFOLLOW`.
6. bbr gives `dlopen` the path `<real root>/bbr-grammar-libraries-<euid>/<target_name>/<build_id>/<file_name>`.
   `<real root>` is the path of the open root: `fcntl(F_GETPATH)` on macOS and `readlink("/proc/self/fd/<fd>")` on Linux.
   No other user can change that path between the check and the `dlopen`.
   The root belongs to the user or to root, and other users cannot write it, or its sticky bit stops them from renaming entries that they do not own.
   The three folders below it belong to the user and have mode 0700.

- bbr does not read, write, change the mode of, rename, or delete a folder that fails the check.
- So a user who makes another user's folder `/tmp/bbr-grammar-libraries-<euid>` first can stop that user's temp store on Linux.
  The user then sees plain text and one status message that names the folder and its owner.
  The store in the cache home and the Memory load do not depend on the temp root.

### Lookup order

For each attempt, the loader takes the first step that gives a loaded GrammarLibrary:

1. The package folder holds `file_name`, its size and SHA-256 match the pin, and the open succeeds.
2. The store is usable, it holds `file_name`, its size and SHA-256 match the pin, and the open succeeds.
3. The store is usable, and step 2 found no file or a file that failed its check. The loader unpacks into the store, checks the new file as in step 2, and opens it.
4. Linux only: a Memory load, as the section "Load from memory" describes.
5. The temp store passes the owner check and allows executable mappings. It holds a good `file_name`, or the loader unpacks into it, as steps 2 and 3 do for the store.

- The store is usable when a cache home resolves and the file system of the store folder allows executable mappings.
  The loader asks `LoaderOs.forbidsExec` on the store folder, or on its nearest existing parent before the folder exists.
  So bbr never writes 12 MB into a store that cannot load it.
- A file that fails the check in step 1 is skipped. bbr cannot replace it.
- A file that fails the check in step 2 is replaced in step 3.
- The unpack hashes the decoder output while it writes it.
  When that hash differs from the pin, the result is `failed(unpack_mismatch)`, and step 4 does not run. That means the build is broken.
- When the file that the loader reads back after step 3 differs from the pin, the result of step 3 is `store_io`, and step 4 runs. That means the store is broken.
- `missing_symbol`, `null_language`, and `abi_mismatch` end the attempt at any step, because the pinned bytes themselves are wrong.
- Step 4 runs only when steps 2 and 3 end with `no_store`, `store_noexec`, `store_io`, or `open_failed`.
  These reasons come from the place of the file, so the same bytes from memory can still load.
- Step 5 runs only when steps 2 and 3, and on Linux also step 4, end with one of these reasons, or with `memory_denied`.
- `out_of_memory` ends the attempt at any step, because a later step needs memory too.
  On macOS, step 4 does not exist, so step 5 follows step 3.
- When step 5 also fails, the attempt fails with a `Failure` that holds the reason of each step that ran.
  The Grammar shows plain text, and Presentation shows one status message, as the section "Readiness event" says.

Linux also gets step 5, after step 4:

- A Memory load fails in cases where a file still loads.
  `vm.memfd_noexec=2` forbids executable memfds, not executable files.
  A process without a mounted `/proc` cannot `dlopen` `/proc/self/fd/<fd>`.
  An LSM rule can deny the executable mapping of a memfd. Whether it allows a file in the temporary folder depends on the policy. Under SELinux, a confined domain often cannot run `tmp_t` files either. The spike did not test an LSM.
- Step 5 adds no code for Linux, because macOS needs the same temp store code.
- Step 4 comes first on Linux, because a Memory load writes nothing into `/tmp`, which all users share.
  So the owner check and a folder that another user made first matter only after step 4 failed.
  The cost of this order: a Memory load decodes again in each process, but the temp store decodes once for all processes of the user.
  It applies only while the store in the cache home cannot load, which is rare.
- bbr does not go around a rule of the administrator. A `noexec` temporary folder fails `forbidsExec`, and step 5 then fails with `store_noexec`.
- The diagnostic log gets the reason and the closed cause of each step that failed, also when a later step succeeds.
  The log takes no free text and no paths, so the `dlerror` text and the errno name go only to the status message, as the section "Readiness event" says.
- The executable directory comes from `std.process.executableDirPath`, which resolves symlinks.
  So a Homebrew link in `bin/` finds the package folder of its Cellar prefix.
- The loader opens a file with `std.c.dlopen` right after the check of the same file.
  It reads `std.c.dlerror` on failure and keeps the text for the status message.
  `std.DynLib.open` maps every failure to `error.FileNotFound`, so it would lose the reason.
- `src/highlight/user_grammar.zig` already opens a UserGrammar library, looks up its symbol, and checks a null `TSLanguage` and the ABI version.
  The loader follows the same steps after each open, also after a Memory load.

### Load from memory

The operator asked for a load from memory where the store cannot load.
The findings per OS decide where it exists.

```zig
/// What the loader needs from the OS. The executable passes `native`. Tests pass a counting wrapper of `native`.
pub const LoaderOs = struct {
    ctx: *anyopaque,
    /// The effective user ID for the owner check of the temp store. `native` reads `geteuid`.
    euid: std.posix.uid_t,
    /// `dlopen` of a checked file.
    openFile: *const fn (ctx: *anyopaque, path: [:0]const u8, diag: *Diagnostic) OpenError!*anyopaque,
    /// A Memory load of checked bytes. Null where the OS has none.
    openMemory: ?*const fn (ctx: *anyopaque, name: [:0]const u8, bytes: []const u8, diag: *Diagnostic) OpenError!*anyopaque,
    /// `dlsym` on a handle from `openFile` or `openMemory`.
    lookup: *const fn (ctx: *anyopaque, handle: *anyopaque, symbol: [:0]const u8) ?*const anyopaque,
    /// True when the file system of the folder forbids executable mappings.
    forbidsExec: *const fn (ctx: *anyopaque, dir_path: [:0]const u8) bool,
    /// The real clock, for the touch before an open and for the age rule. Tests set the time.
    now: *const fn (ctx: *anyopaque, io: std.Io) std.Io.Timestamp,
};

pub const OpenError = error{ OpenFailed, MemoryDenied, OutOfMemory };

/// Owned by the loader task. An open copies the `dlerror` text or the errno name into it,
/// because the `dlerror` buffer is static and the next `dlopen` overwrites it.
pub const Diagnostic = struct { text: std.ArrayList(u8) };
```

- `ctx` lets the counting wrapper keep its counters in a value of the test, not in globals, because loader tasks run on `std.Io.Group` threads.
- The counting wrapper calls `native` and adds fault injection, so a test can fail one call or return a fake denial.
  A `missing_symbol` test uses a fixture entry with another name than `javascript`, so the real `lookup` finds no `tree_sitter_<name>`.
- One function `finishLoad(handle)` looks up `tree_sitter_<name>`, checks a null `TSLanguage`, and checks the ABI version. Every open path calls it.
- `native.forbidsExec` reads `ST_NOEXEC` from `statvfs` on Linux and `MNT_NOEXEC` from `statfs` on macOS.
  On `ENOENT` it asks the nearest existing parent. On any other error it returns false, so the open reports the real failure.

#### Linux

`native.openMemory` exists on Linux:

1. The loader decodes the Embedded GrammarLibrary into memory and checks its size and SHA-256 against the pin.
   A mismatch gives `failed(unpack_mismatch)`.
2. It calls `memfd_create("bbr-grammar-<name>", MFD_CLOEXEC | MFD_EXEC)`.
   `MFD_EXEC` is `0x0010`. Zig 0.16 std has no constant for it, so bbr defines it with a comment that names `include/uapi/linux/memfd.h`.
   bbr calls `std.os.linux.memfd_create` and reads `std.os.linux.errno`.
   `std.posix.memfd_create` does not work here: it maps `EINVAL` to `error.NameTooLong` and `EACCES`, `EPERM`, and `ENOSYS` to `unexpectedErrno`.
   The syscall is a parameter of the Linux code, so a unit test can return each errno.
3. When the call fails with `EINVAL`, the kernel is most likely older than 6.3 and does not know `MFD_EXEC`.
   The loader calls `memfd_create` once more with `MFD_CLOEXEC` only.
   On those kernels, every memfd allows execution.
4. When the call fails with `EACCES` or `EPERM`, the administrator forbids executable memfds, for example with `vm.memfd_noexec=2`.
   The loader stops with `failed(memory_denied)`.
   It does not retry with `MFD_NOEXEC_SEAL`. In the spike, that flag still let `dlopen` map the code at `vm.memfd_noexec=2`, so it would go around the administrator's rule.
   `ENOSYS`, `EMFILE`, and `ENFILE` also give `failed(memory_denied)`, and the status message shows the errno name. `ENOMEM` gives `failed(out_of_memory)`.
5. It writes all bytes to the memfd, then calls `dlopen("/proc/self/fd/<fd>", RTLD_NOW | RTLD_LOCAL)`.
   A failure gives `failed(open_failed)` with the `dlerror` text. Without a mounted `/proc`, the text is `cannot open shared object file`.
6. It keeps the memfd open until the process ends, as it keeps the `dlopen` handle.
   In the spike, a closed memfd let a later memfd get the same number, and `dlopen` of the same path returned the first library.

Evidence:

- The memfd_create(2) man page says that `EINVAL` means unknown bits in `flags`.
  The kernel header `include/uapi/linux/memfd.h` gains `MFD_NOEXEC_SEAL` and `MFD_EXEC` in Linux 6.3, in commit 105ff5339f49 ("mm/memfd: add MFD_NOEXEC_SEAL and MFD_EXEC").
- The kernel document `Documentation/userspace-api/mfd_noexec.rst` defines the pid-namespaced sysctl `vm.memfd_noexec`.
  Value 0 makes a memfd without either flag executable, value 1 makes it `MFD_NOEXEC_SEAL`, and value 2 rejects a memfd without `MFD_NOEXEC_SEAL`.
  But in the spike at value 2, `MFD_CLOEXEC` alone succeeded, because the kernel adds `MFD_NOEXEC_SEAL` before the value-2 check, and `dlopen` of that memfd still loaded.
  So a retry with `MFD_CLOEXEC` alone after `EACCES` would go around the administrator's rule. The loader retries only after `EINVAL`.
- The kernel checks a noexec mount on the mapped file, not on the `/proc` link (`mm/mmap.c`, `path_noexec`).
  So the noexec `/proc` of a container does not stop the load.
- SELinux can deny the executable mapping of a memfd with `execmem` or the `memfd_file` class (`security/selinux/hooks.c`).
  The spike did not run an enforcing SELinux policy. The loader reports such a denial as `open_failed` with the `dlerror` text.
- A Docker spike on the OrbStack kernel 7.2, with glibc 2.36 on arm64 and amd64, measured these cases with a 12 MB library:

  | Case | Result |
  | --- | --- |
  | `MFD_CLOEXEC \| MFD_EXEC`, `vm.memfd_noexec` 0 or 1 | Loads. Create, write, `dlopen`, `dlsym`, the call, and `dlclose` took 3.7 to 4.1 ms, one sample per case. |
  | `MFD_CLOEXEC \| MFD_EXEC`, `vm.memfd_noexec` 2 | `EACCES` |
  | An unknown flag bit | `EINVAL` |
  | A file on a `noexec` tmpfs | `dlopen` fails with `failed to map segment from shared object`. `statvfs` sets `ST_NOEXEC`. |
  | `/proc` not mounted | `dlopen` fails with `cannot open shared object file` |

- No kernel older than 6.3 ran, so the `EINVAL` retry is not tested on a real old kernel.
- The pages of a memfd are shmem. They stay in memory or swap while the process runs, about the raw size of each loaded GrammarLibrary.
  A later process decodes again, because a Memory load leaves no file.

#### macOS

macOS has no supported way to load a dynamic library from memory.
So `native.openMemory` is null on macOS.

- `dlopen` takes a path. Its manual says that it "examines the mach-o file specified by path", and `dlfcn.h` declares no other load function.
- `NSCreateObjectFileImageFromMemory` and `NSLinkModule` are deprecated since macOS 10.5 in `mach-o/dyld.h`.
  The header says "NSObjectFileImage can only be used with MH_BUNDLE files", and a GrammarLibrary is an `MH_DYLIB`.
- dyld-1378 `dyld/DyldAPIs.cpp` lines 3412 to 3414 return `NSObjectFileImageInappropriateFile` for a file that is not a bundle.
  Lines 3439 to 3474 write the bytes to a temporary file in `$TMPDIR`, or in `/tmp/` for a restricted process, and load that file. Lines 3476 to 3495 unlink it after the load.
  So the API is a file load, not a load from memory.
- A spike on macOS 27.2.1 on arm64, and on x86_64 under Rosetta, confirmed it:
  the API rejected an `MH_DYLIB`, loaded an `MH_BUNDLE` from a file `NSCreateObjectFileImageFromMemory-XXXXXXXX` in `$TMPDIR`, and failed when `$TMPDIR` did not exist or was not writable.
- Apple silicon requires a valid code signature for every page of code.
  A loader that bbr writes itself would need the JIT rules, and Apple documents no way to register such code as a dynamic library.
  The documentation of `com.apple.security.cs.allow-unsigned-executable-memory` calls `NSCreateObjectFileImageFromMemory` "long-deprecated" and "fundamentally insecure".
- On the host, the home folder, `~/Library/Caches`, `$TMPDIR`, and `/tmp` are on the Data volume without `noexec`.
  `statfs` reports `MNT_NOEXEC` for real noexec volumes such as `/System/Volumes/VM`.
  So a noexec store on macOS needs a custom mount, and the host shows no such mount.

So on macOS, a store that is missing or cannot load gets no Memory load.
The loader goes on to the temp store in `$TMPDIR`, as the section "Temp store" describes.
On the host, a dylib in the per-user `$TMPDIR` loaded.

### Loader states

A `linked` build has no loader. `BuiltInPackages` reads the linked parser symbols, as in M27.

An `embedded` build has one `GrammarLibraries` value per process.
It owns one state per BuiltInGrammar:

```zig
pub const LibraryState = union(enum) {
    /// No highlight asked for this Grammar since the process started.
    idle,
    /// One loader task runs the lookup order, the check, and the open.
    loading,
    /// Checked and loaded. Never unloaded before the process ends.
    ready: *const c.TSLanguage,
    /// The last attempt failed. The next request starts a new attempt.
    failed: Failure,
};

/// The reason of each step of the lookup order that ran and failed in the last attempt.
pub const Failure = struct {
    /// Steps 1 to 3: the package folder and the store.
    store: FailureReason,
    /// Step 4, the Memory load. Null when step 4 did not run.
    memory: ?FailureReason = null,
    /// Step 5, the temp store. Null when step 5 did not run.
    temp_store: ?FailureReason = null,
    /// Set when `temp_store` is `temp_store_foreign`.
    foreign: ?Foreign = null,
    /// The `dlerror` text or the errno name of each step, for the status message only.
    detail: std.EnumArray(FailureStep, Detail) = .initFill(.{}),
};

pub const FailureStep = enum { store, memory, temp_store };

/// A copy of the `dlerror` text or the errno name, cut to the buffer.
pub const Detail = struct {
    bytes: [200]u8 = undefined,
    len: u8 = 0,
};

pub const Foreign = union(enum) {
    /// The temp root belongs to another user, or others can write it and it has no sticky bit.
    root_open,
    /// The folder is a symlink.
    symlink,
    /// The folder belongs to this user ID.
    owner: std.posix.uid_t,
    /// The folder gives access to group or others.
    open,
};
```

- `GrammarLibraries` exposes the store folder and the temp store folder of the process, so Presentation can name them in the status message.
  `GrammarLibraries.messageFolders()` returns them as a `MessageFolders` value, and `MessageFolders.writeFailureMessage` writes the message.
  Presentation gets this value, not the loader, because a build without the Tree-sitter headers, such as `bbr-buffer-search-bench`, also compiles Presentation.
- `GrammarLibraries.readySet()` returns each Grammar whose state is `ready`, so the TUI can read the ready set after it installs the listener.

```zig
pub const FailureReason = enum {
    no_store,        // no cache home resolves, and the package folder has no good file
    store_noexec,    // the file system of the store forbids executable mappings
    store_io,        // a folder or a file could not be made, written, renamed, or read, or the file read back differs from the pin
    unpack_mismatch, // the decoded bytes do not match their pin
    memory_denied,   // Linux: memfd_create failed, for example with vm.memfd_noexec=2
    out_of_memory,
    open_failed,     // dlopen failed, of a file or of /proc/self/fd/<fd>
    temp_store_foreign, // a temp store folder fails the owner check, or the temp root lets other users rename it
    missing_symbol,  // tree_sitter_<name> is missing
    null_language,   // tree_sitter_<name> returned null
    abi_mismatch,    // ts_language_abi_version is outside the runtime's range
};
```

Transitions:

| From | Event | To |
| --- | --- | --- |
| `idle` | A request of either kind | `loading`, and a new loader task starts |
| `failed(_)` | A request of kind `open` | `loading`, and a new loader task starts |
| `failed(_)` | A request of kind `passive` | `failed(_)`. No task starts |
| `loading` | A request | `loading`. No new task starts |
| `ready` | A request | `ready` |
| `loading` | The open and the checks succeed | `ready`, readiness event `ready` |
| `loading` | The attempt fails | `failed(failure)`, readiness event `failed(failure)` |

- A request comes from `BuiltInPackages.get` when a Highlighting needs a Grammar that is not ready.
  The Highlighting caller passes the kind:

  ```zig
  pub const RequestKind = enum {
      /// The File Enrichment of the File that the reviewer opens, also for its injected regions.
      open,
      /// A speculative Enrichment, a Review Search Enrichment, a re-highlight, a code block, or a CLI caller other than `wait`.
      passive,
  };
  ```

  So each File that opens gives a failed Grammar a new attempt, as the operator rule says.
  A speculative Enrichment or a code block starts a first attempt but never repeats a failed one.
  A store that always fails, such as one on a file system that forbids executable mappings, costs one attempt per opened File, not one per highlight.
- `wait` makes a request of kind `open`.
- A request never blocks and never reads the disk.
- The loader task never runs on the input or paint path.
  `GrammarLibraries` owns an `std.Io.Group` and starts each loader task in it.
  `deinit` cancels the group and awaits it. A canceled unpack leaves a `.partial-` file, which the `.partial-` rule above deletes later.
- The TUI installs the readiness callback after Presentation starts and removes it before Presentation's `deinit`.
  The callback never blocks, as the section "Readiness event" says, so a late event after the removal is dropped.
- A CLI caller, such as the capture dump, uses `wait`.
  `wait` makes a request and blocks until the state leaves `loading`.
- The loader keeps each `dlopen` handle, and on Linux each memfd, until the process ends, because a prepared `RuntimePackage` holds the `TSLanguage` pointer.
- The listener runs after the state change, under its own listener mutex, not under the state mutex.
  `finish` takes the listener mutex before the state mutex and calls the listener after it releases the state mutex.
  So a listener call never blocks a request, and the events of one Grammar reach the listener in the order of its state changes.
  When the listener sees `ready`, `request` and the highlighter already read `ready` for that Grammar.
  Ticket 05 relies on this order: a re-highlight that the event queues finds the Grammar ready, and a stale `failed` event never follows a `ready` event.
  The operator confirmed this rule on 2026-12-14.
- A mutex in `GrammarLibraries` guards each state change.
  The loader publishes `ready` with a release store of the `TSLanguage` pointer.
  The highlighter reads the pointer with an acquire load and no lock.
- `BuiltInPackages.get` prepares a package slot only after it reads `ready`.
  Ticket 02 gives each slot its own once-state, so a prepared Grammar never waits for another Grammar.

### Highlighting result

```zig
/// In the core `bbr.highlight` module, which does not know `BuiltInGrammar`.
/// Bit i is the BuiltInGrammar with ordinal i. The executable asserts at comptime that all ordinals fit.
pub const GrammarSet = std.bit_set.IntegerBitSet(64);

pub const Result = struct {
    spans: []const Span,
    /// BuiltInGrammars that this Highlighting needed but whose GrammarLibrary was not ready.
    /// Empty means the result is complete.
    awaiting: GrammarSet = .initEmpty(),
};
```

- If the host Grammar of a File is not ready, the result has no Spans and sets the host bit in `awaiting`.
- If an injected Grammar is not ready, the host Spans stay and the injected region is plain.
  The result sets the injected bit in `awaiting`.
- `idle`, `loading`, and `failed` all set the bit, because a later attempt can succeed.
- An active UserGrammar keeps its precedence. A UserGrammar never injects, so its result has an empty `awaiting`.

### File side state for re-highlight

This is option A of [ticket 01](issues/01-decide-how-a-ready-grammarlibrary-reaches-an-admitted-file.md).

```zig
const OwnedSide = struct {
    // ...existing fields...
    /// The authored bytes that the highlighter read. The arena already holds them, so this costs no memory.
    authored: []const u8,
    /// Copied from the Highlighting result.
    awaiting: bbr.highlight.GrammarSet,
};

const StoredFile = struct {
    // ...existing fields...
    /// A re-highlight request for this File is queued or in flight.
    rehighlighting: bool = false,
};

pub const Storage = struct {
    // ...existing fields...
    /// Every BuiltInGrammar that is ready in this process.
    /// `Storage.init` takes it as a parameter, and each readiness event `ready` adds to it.
    ready_grammars: bbr.highlight.GrammarSet,
};

pub const EnrichmentNeed = enum { none, enrich, rehighlight };
```

- `Storage.enrichmentNeed(file_idx)` replaces `needsEnrichment(file_idx)`.
  - It returns `enrich` when a side is `pending`.
  - It returns `rehighlight` when a content side's `awaiting` meets `ready_grammars` and `rehighlighting` is false.
  - It returns `none` in every other case.
  Each queue site in Presentation switches on the enum, so a new queue site cannot forget the re-highlight.
- `Storage.init(allocator, diff_files, ready)` gets the ready set from Presentation, which reads it from `GrammarLibraries`.
  A `linked` build passes the full set.
  So a Refresh after a readiness event still re-highlights a File whose worker read `loading`.
- A worker can read `loading`, then the readiness event arrives, then Presentation admits the File with `awaiting`.
  So after each admission, Presentation queues the File when `enrichmentNeed` returns `rehighlight`.
- `authored` is needed because ADR-0019 stores the visible text in `blob`.
  The highlighter must read the authored bytes, and `sanitizeBlob` keeps them in the same arena.
- A re-highlight request carries the File index and a retained reference to each content side to highlight.
  Its task copies `authored` into a new `OwnedSide`, highlights it, and sanitizes it as `enrichSide` does.
  It never fetches.
- The re-highlight result goes through the Frame job, as an Enrichment result does.
  - `admissible` gets a re-highlight branch.
    A re-highlight entry is stale when one of the sides that it retained is no longer the stored side of that File, for example after an eviction or a Refresh.
  - A Frame job with a stale re-highlight entry is dropped as a whole, with no message, and Presentation requests a new Frame.
    `refuseEnrichments` is not called, so no `.action_refused` appears.
  - `Storage.stageRehighlight(file_idx, result)` swaps the side pointers and calls `destroy` on each old side.
    The reference count of `OwnedSide` keeps a Read Lease on an old side valid.
    It updates `known_bytes`, bumps the revision, and calls `stageCacheEnforcement`, as `stageAdmission` does.
    So the Buffer, the decorations, and Review Search rebuild from the new Spans.
- `rehighlighting` goes back to false when the result is admitted or dropped, and when a queued request is canceled or discarded.
  An eviction keeps it, because the request still runs. Its stale drop ends it, so a later event or focus check queues one request for the new sides.
  It also goes back to false when the task fails, also with `OutOfMemory`.
- A focused File gets its Spans without a refetch and without a `pending` state.
- The same rule covers an injected Grammar, because the host side's `awaiting` holds the injected bit.
- A re-highlight only follows a `ready` event, so a failed Grammar never loops.
  Its next attempt comes from the next highlight that needs it.

### Readiness event

```zig
// In src/tui/app.zig. The listener writes it, and the event loop drains it.
const GrammarMailbox = struct {
    mutex: std.Io.Mutex = .init,
    /// The newest Outcome of each Grammar that the loop has not drained yet.
    outcomes: std.EnumArray(BuiltInGrammar, ?Outcome) = .initFill(null),
};

// In AppEvent (src/tui/app.zig). A wakeup with no payload.
grammar_libraries,

// In the Presentation input:
grammar_library: struct { grammar: BuiltInGrammar, outcome: Outcome },
```

- The loader calls a listener that the TUI installs. A CLI process installs none.
- The listener writes the Outcome into the mailbox and posts the wakeup with `tryPostEvent`. It never blocks on the event queue.
  A blocking post could wait forever: at teardown, the loop no longer drains the queue, and `setListener(null)` waits on the listener mutex that the blocked listener holds.
- The loop drains the mailbox each time it takes an event of any kind, before it handles that event, and dispatches one Presentation input per Outcome.
  `nextEvent` in `src/tui/app.zig` does both, so a unit test can see the drain.
  So when the queue is full and the wakeup is lost, one of the queued events drains the mailbox.
- The newest Outcome of a Grammar replaces an older one that the loop has not drained. A `ready` state never changes, so a `ready` Outcome is never lost.
- The TUI reads the ready set from `GrammarLibraries` after it installs the listener, and dispatches each ready Grammar as a `ready` Outcome.
  A Grammar that became ready before the install is then not lost. Adding a Grammar to the ready set twice changes nothing.
- On `ready`, Presentation adds the Grammar to `Storage.ready_grammars`.
  Then it runs the focus queue and the speculative queue.
  It also clears the Review Search `acquired` mark of each File that now needs a re-highlight.
  Review Search sets `done` from `enrichmentNeed`, so it waits for these Files.
- On `failed`, Presentation shows one status message with the reason of each step that ran, in the order of the lookup.
  An example on Linux is `sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64/6d4d6863fb502456 forbids executable files (store_noexec), memory load denied (memory_denied: EACCES), temp store /tmp/bbr-grammar-libraries-1000/linux-x86_64/6d4d6863fb502456 belongs to uid 1001 (temp_store_foreign)`.
  For `no_store`, the store part says that neither `XDG_CACHE_HOME` nor `HOME` is set.
  The store part and the temp store part name the build folder, as `bbr grammar status` does.
  For `temp_store_foreign`, the temp store part uses `Failure.foreign`. It names the owner, or says that the folder is a symlink, is open to other users, or sits in a temp root that lets other users rename it.
  So the user sees each problem that the user can fix.
- The message also shows the `dlerror` text of each step that failed with `open_failed`, and the errno name of a Memory load that failed with `memory_denied` or `out_of_memory`, after the reason of that step.
  The text follows the reason in the same parentheses, as in `(open_failed: <dlerror text>)` and `(memory_denied: EACCES)`.
  The errno name is the C name, such as `EACCES`.
  The operator asked for this on 2026-12-14.
  `Failure` holds the text of each step in a fixed buffer, `Failure.detail`, so the Outcome owns no memory. A longer text is cut before the first UTF-8 sequence that does not fit.
  The message passes the terminal text filter like all TUI text, because `dlerror` text can hold any byte of a path.
  The diagnostic log takes only the closed cause of each step, with no free text and no path.
- Presentation shows the message for the first failure of a Grammar in the process, and again only when the `Failure` changes. `Failure.eql` compares the reasons, `foreign`, and the text of each `detail`.
  So repeated attempts from many Files give one message.
- Code highlighting blocks (`src/tui/code_highlighting.zig`) keep the `awaiting` set of their result.
  On `ready`, each ready block whose `awaiting` meets the ready set goes back to the state that queues its Highlighting.
  Each schedule pass of the code Highlighting makes the same check, so a block that ran during the event gets its Highlighting again.
  An attempt that gives no new result, such as one that runs out of memory, leaves a block with an earlier result `ready`, so a later schedule pass retries it.
  When the attempt failed before its worker ran or in its worker, the retry waits for the next Presentation input.
  So a launch failure that repeats at once cannot keep the App in its command drain.

### Commands

The `bbr grammar` verbs for UserGrammars do not change.
M33 adds one verb:

| Command | Effect |
| --- | --- |
| `bbr grammar status` | One line per BuiltInGrammar with its state, its embedded and unpacked sizes, the file path that a load would use, and the license of the parser |

- The states are `linked`, `package`, `unpacked`, `temp unpacked`, `not unpacked`, `damaged`, `temp damaged`, and `package damaged`.
  `package`, `unpacked`, and `temp unpacked` mean that the package folder, the store, or the temp store holds a file that matches the pin. The state names the first of them in the lookup order.
  `damaged` and `temp damaged` mean that the store or the temp store holds `file_name` with other bytes. The next load that uses that store replaces it.
  `package damaged` means that the package folder holds `file_name` with other bytes. bbr skips it, and the line also shows the store state.
- Before the Grammar lines, `status` prints one line with the build folder in the store and one of `usable`, `no cache home`, `forbids executable files`, `belongs to another user or is open to other users`, or `cannot be opened`.
  On Linux, each value except `usable` adds `, tries memory`, because `status` never creates a memfd and cannot know that a Memory load works.
- A second line shows the build folder in the temp store and one of `usable`, `not made`, `forbids executable files`, `belongs to uid <n>`, `symlink`, `open to other users`, or `temp root open to other users`.
  `status` runs the owner check, but it never makes a folder.
- `status` reads and checks files. It never unpacks and never calls `dlopen`.
- `status` earns its place, because it is the only view outside the TUI of where a Grammar's file comes from and whether it matches its pin.
  A packager also uses it to check the package folder.
  The reason of a failed `dlopen` is in the TUI status message and the diagnostic log, not in `status`.
- M33 has no `fetch`, no import, and no `prune`.
  `fetch` and the import served the download. Each build now carries its own bytes.
  `prune` is not needed, because the cleanup deletes the build folder of an old build 30 to 31 days after its last use, at the next daily cleanup of another build. Deleting the store removes all build folders at once.
  One build fills at most 50,954,624 bytes of store on `macos-aarch64`, the raw sum of its 29 GrammarLibraries.

## Tests

- The hermetic Capture tests keep the `linked` build, as answer 9 says.
  `zig build test` builds every test module `linked`.
- One build step builds an `embedded` capture dump.
  It runs with an empty temporary `XDG_CACHE_HOME`, unpacks each GrammarLibrary, and highlights one fixture per Grammar.
  Its output must equal the output of the `linked` capture dump. CI runs it on each runner.
- The same step runs the `embedded` capture dump once more with `XDG_CACHE_HOME` and `HOME` unset and `TMPDIR` set to an empty temporary folder.
  So no cache home resolves.
  On Linux, every GrammarLibrary takes the Memory load, and no folder appears in `TMPDIR`.
  On macOS, every GrammarLibrary takes the temp store, and `TMPDIR` then holds `bbr-grammar-libraries-<euid>/<target_name>/` with 29 files.
  The output must equal the output of the `linked` capture dump on each runner.
- The pack tool decodes every Embedded GrammarLibrary in memory and compares the size and the SHA-256 with the pin, in every build.
- The step `test-grammar-libraries` compresses `tests/fixtures/xz_pack_input.bin` with the pinned encoder and compares the SHA-256 of the stream with a value pinned in `build.zig`. CI runs it on all four runners.
- Loader tests run in `zig build test` with a temporary store and package folder, the fixture table, and the counting `LoaderOs` of the section "Delivery".
  They cover a damaged store file, a damaged package file, a missing cache home, build folders, the folder touch, the cleanup of other build folders, the lock of a build folder, the margin of the age rule, one cleanup per process, request kinds, and concurrent requests.
  The counting `LoaderOs` proves that no open ran on a file or on bytes that failed their check.
- Loader tests for the fallback order use the counting `LoaderOs` and a temporary folder as the temp root.
  The counting `forbidsExec` answers per folder, so a test can make the store or the temp root unusable.
  Unless a case says otherwise, `forbidsExec` returns true for the temp root, so step 5 fails with `store_noexec`:
  - `forbidsExec` returns true for the store. No file is written in the store, `openMemory` runs once with the pinned bytes, and the state becomes `ready`.
  - No cache home resolves. `openMemory` runs once, and the state becomes `ready`.
  - `openFile` fails on a good store file. `openMemory` runs once, the store file stays, and the state becomes `ready`.
  - `openMemory` is null, as on macOS, and the store forbids executable mappings. No file is written, and the state becomes `failed(.{ .store = .store_noexec, .temp_store = .store_noexec })`.
  - `openMemory` is null, and no cache home resolves. The state becomes `failed(.{ .store = .no_store, .temp_store = .store_noexec })`.
  - `openMemory` fails with a denial. The state becomes `failed(.{ .store = .store_noexec, .memory = .memory_denied, .temp_store = .store_noexec })`.
  - The store forbids executable mappings, and the fixture entry's stream decodes to bytes that differ from its pin. The state becomes `failed(.{ .store = .unpack_mismatch })`, and neither `openMemory` nor the temp store runs.
  - `openMemory` fails with `out_of_memory`. The temp store does not run.
  - The Linux `memfd_create` parameter returns `EINVAL`, then success. The loader calls it twice, the second time with `MFD_CLOEXEC` only.
  - The Linux `memfd_create` parameter returns `EACCES`. The loader calls it once, and the Failure holds `memory_denied`.
  - A store file loads but has no `tree_sitter_<name>`. `openMemory` does not run, and the state becomes `failed(.{ .store = .missing_symbol })`.
  - `openMemory` succeeds. No temp store folder appears.
- Loader tests for the temp store use the counting `LoaderOs`, a temporary folder as the temp root with `forbidsExec` false, and a store that forbids executable mappings:
  - `openMemory` is null, as on macOS. The loader unpacks into the temp store with folder modes 0700 and file mode 0600, and the state becomes `ready`.
  - `openMemory` fails with a denial, as on Linux at `vm.memfd_noexec=2`. The loader unpacks into the temp store, and the state becomes `ready`.
  - A second `GrammarLibraries` value with the same temp root loads the same Grammar with no decode and no write.
  - The temp store folder exists, and `LoaderOs.euid` names another user than its owner. No file is read or written, the folder stays as it was, and the `Failure` holds `temp_store_foreign` with `.owner`.
  - The temp store folder has mode 0755. The `Failure` holds `temp_store_foreign` with `.open`, and the folder stays as it was.
  - The temp store folder is a symlink to a folder of the user. The `Failure` holds `temp_store_foreign` with `.symlink`, and the target folder gets no file.
  - The temp root has mode 0777 and no sticky bit. The `Failure` holds `temp_store_foreign` with `.root_open`.
  - The temp root has mode 0555. The `Failure` holds `store_io`.
  - The cleanup deletes an old build folder in the temp store, as in the store.
  - Every step fails. One status message names the store folder, the Memory load, and the temp store folder with its reason.
- OS tests run in `zig build test` with `LoaderOs.native`:
  - On Linux, `openMemory` loads the bytes of the `bbr-user-grammar-fixture` library, and `tree_sitter_javascript` returns a `TSLanguage` that is not null.
  - On Linux, `forbidsExec` returns for `/proc` what the `noexec` option of `/proc` in `/proc/self/mounts` says, and false for a temporary folder.
  - On macOS, `openMemory` is null, and `forbidsExec` returns false for a temporary folder.
  - The owner check accepts a folder that the test makes with mode 0700, and refuses a symlink to it.
- Storage tests for re-highlight use a fake Highlighter whose result sets `awaiting`. They need no GrammarLibrary.
- Every test process that runs an `embedded` bbr sets `XDG_CACHE_HOME` to a temporary folder.
- Each new guard gets an entry in `MUTATIONS` in `tools/check_guard_mutations.py`.
  The guards are the pin check before `openFile`, the pin check before `openMemory`, the owner check of the temp store, and the stale check in `admissible`.
  The entry for the owner check names the `temp_store_foreign` test with another owner.
  The entry for the pin check before `openMemory` names the `unpack_mismatch` test of the fallback cases.

## Out of scope

- A musl or static Linux build.
- A signature check on GrammarLibraries.
- A GrammarLibrary for a UserGrammar.
- Stripping the release debug information, and `-Dcpu=baseline`. A separate ticket handles both.
- Any download or network access for GrammarLibraries.

## Questions for the operator

None open. The operator answered every question of this SPEC on 2026-12-13.
