# M33 BuiltInGrammar libraries on demand

Status: ready-for-agent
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
It compresses each GrammarLibrary with the `xz` program and embeds the compressed bytes and a SHA-256 pin in the executable.
bbr decodes the bytes with `std.compress.xz`.
The executable links no parser code.

The first time a File needs a Grammar, a loader task finds or makes the GrammarLibrary file.
It reads a read-only package folder first, then the per-user store in the cache home.
If neither holds a file that matches the pin, it unpacks the embedded bytes into the store.
It checks the SHA-256 of the file against the pin before each `dlopen`.
On Linux, when the store cannot give a loaded GrammarLibrary, the loader loads the checked bytes from memory.
macOS has no supported way to do that, so there the Grammar shows plain text and one status message.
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
  The build runs the `xz` program of XZ Utils, and bbr decodes with `std.compress.xz`.
  The section "Compression with xz" gives the flags, the program lookup, and the error.
- bbr has no `BBR_GRAMMAR_DIR`.
  The package folder covers a development build, because `zig build -Dinstall-grammar-libraries=true` fills the package folder of `zig-out/bin/bbr`.
  This replaces brief answer 8.
- The store lives in the cache home.
- When the store cannot give a loaded GrammarLibrary, bbr loads it from memory where the OS allows it.
  The section "Lookup order" gives the order, and the section "Load from memory" gives the findings per OS.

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
- The default is `linked` until ticket 06.
  Ticket 06 makes `embedded` the default for the targets that support it.
- The hermetic Capture tests and every test module that calls `addTreeSitter` stay `linked`, as answer 9 says.
- `GrammarLibraries` compiles in both modes, so `zig build test` runs its tests.
  Its table of Embedded GrammarLibraries and its `LoaderOs` are parameters. The section "Load from memory" defines `LoaderOs`.
  The executable passes the generated table and `LoaderOs.native` in `embedded` mode.
  Tests pass a table built from the `bbr-user-grammar-fixture` library of `build.zig` and a counting `LoaderOs`.
- `zig build test` must not need `xz`, and std has no xz encoder.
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
    /// One xz stream with one LZMA2 filter and no check, from the command of the section "Compression with xz".
    compressed: []const u8,
};

pub const entries = [_]EmbeddedGrammarLibrary{
    .{ .name = "sql", .file_name = "bbr-grammar-sql-c2c07369....dylib", .size = 11790728, .sha256 = .{ ... }, .compressed = @embedFile("sql.xz") },
    // one entry per BuiltInGrammar
};
```

- The tool reads each linked library and its xz stream, computes the SHA-256 of the library, and copies the stream to `<name>.xz` next to the Zig file.
  No hand-edited checksum exists.
- The tool decodes each stream with `std.compress.xz.Decompress` and compares the size and the SHA-256 with the pin.
  A mismatch fails the build and names the Grammar.
  So the build proves on every run that the std decoder reads what `xz` wrote.
- The executable maps `entries` to `std.EnumArray(BuiltInGrammar, *const EmbeddedGrammarLibrary)` at comptime.
  A missing or extra name is a compile error.
- The build compiles each GrammarLibrary with `.strip = true`, `-ffile-prefix-map=<build root>=.`, and `link_libc = true`.
  [measurements.md](measurements.md) shows that without these settings, the libraries hold object paths, modification times, and the absolute build path.
- The built library keeps the file name `libbbr-grammar-<name>.<ext>`.
  On macOS, its install name and its ad hoc signature hold that name, so the file cannot hold its own digest.
  `file_name` adds the digest. `dlopen` does not depend on the file name.
- `THIRD_PARTY_NOTICES` does not change, because every executable still ships every parser.
  XZ Utils runs only in the build and puts no code into the executable.
- `-Dinstall-grammar-libraries=true` installs every GrammarLibrary under its `file_name` into `<prefix>/lib/bbr/grammar-libraries/<target_name>/`.
  That is the package folder of `<prefix>/bin/bbr`.
  The default is false.

### Compression with xz

Zig 0.16 std has an xz decoder and no xz encoder.
So the build runs the `xz` program of XZ Utils once per GrammarLibrary, and bbr decodes with `std.compress.xz.Decompress`.

The build runs this command for each GrammarLibrary:

```sh
xz --format=xz --check=none --threads=1 --lzma2=preset=9e,dict=16MiB --no-adjust --stdout
```

- The build adds one `b.addSystemCommand` per GrammarLibrary.
  The library file goes to stdin with `setStdIn(.{ .lazy_path = ... })`, and `captureStdOut` gives the stream.
  So the Zig build cache keeps each stream, and the build runs only the commands whose library changed.
- Each command calls `clearEnvironment`, so `xz` runs with an empty environment.
  `xz` reads `XZ_DEFAULTS` and `XZ_OPT` before its arguments, and the empty environment removes both.
  `xz` needs no other variable, because argv[0] is the absolute path that `findProgram` returns.
  `removeEnvironmentVariable` is wrong here. It copies the whole parent environment into the step, and the Zig build cache hashes each variable. So a change of `PWD` or `TERM_SESSION_ID` would run all 29 commands again.
  In the spike, an inherited `XZ_OPT=--block-size=1MiB` changed 12 of 29 streams.
- Each flag has a reason:

  | Flag | Reason |
  | --- | --- |
  | `--format=xz` | `std.compress.xz` reads only the `.xz` container. |
  | `--check=none` | The std decoder skips the check value, and the SHA-256 pin covers the bytes. |
  | `--threads=1` | The manual says that 1 selects the single-threaded encoder and that other values select the multi-threaded encoder, which writes other bytes. In the spike with 5.8.4, `-T0` and no `-T` made each of the 29 streams 8 bytes longer and different. |
  | `--lzma2=preset=9e,dict=16MiB` | One LZMA2 filter and no BCJ filter, because the std decoder accepts only one LZMA2 filter. The 16 MiB dictionary gives the same stream sizes as `-9e` for all 29 libraries, and it lowers the peak memory of the `sql` compression from 176 MB to 143 MB. |
  | `--no-adjust` | `xz` fails instead of a silent change of the settings when a memory limit is too low. |
  | `--stdout` | The stream goes to the captured stdout. |

- The dictionary must hold the whole library to find matches across it.
  The largest library, `sql`, is 11.8 MB.
  The pack tool fails the build for a library larger than 16 MiB, with a message that names the Grammar and the dictionary flag.
  So a larger parser cannot lose compression without notice.

How the build finds `xz`:

- The build calls `b.findProgram(&.{"xz"}, &.{})` once, at configure time.
  `findProgram` searches `<prefix>/bin` of each `--search-prefix`, then `PATH`.
  It adds no fixed folder, so a Homebrew `xz` must be on `PATH`.
- When `findProgram` fails, the build uses `"xz"` as argv[0], adds one `b.addFail` step with the text below, and makes each `xz` step depend on it.
  `build.zig` cannot know which steps the user asked for, but only the steps that need the streams run the Fail step.
  So `zig build -Dgrammar-delivery=linked` and every `linked` test step work without `xz`.
- The build runner prints `error:` before the text of a Fail step, so the text itself starts with no `error:`.

  ```text
  -Dgrammar-delivery=embedded needs the program `xz` from XZ Utils, and the build found no `xz` on PATH or in a --search-prefix.
  Install it: macOS `brew install xz`. Debian and Ubuntu `sudo apt-get install xz-utils`. Fedora `sudo dnf install xz`. Arch `sudo pacman -S xz`. Alpine `apk add xz`.
  Or build the larger executable with `-Dgrammar-delivery=linked`, which needs no xz.
  ```

Byte-equal streams:

- The single-threaded encoder with fixed flags and a cleared environment writes the same bytes on each run.
  In the spike, two runs gave equal streams for all 58 libraries of `macos-aarch64` and `linux-x86_64`.
- The `xz` manual says in the section "Compressed output may vary" that the output can change between XZ Utils versions and builds, also with the same options.
  So no flag can promise byte-equal streams across all future versions.
- The spike compressed the same 58 libraries with XZ Utils 5.2.5, 5.4.5, 5.8.1, 5.8.4, and 5.8.5 on arm64, and with 5.4.5 on amd64.
  All 290 streams equal the streams of 5.8.4.
- A changed stream changes only the executable.
  The pin and `file_name` come from the unpacked bytes, so the store and the package folder stay valid.
  The decode check of the pack tool fails the build if a future `xz` writes a stream that std cannot read.
- The build does not check the `xz` version. "Questions for the operator" asks about this.

`xz` on the CI runners:

- `ubuntu-24.04` and `ubuntu-24.04-arm`: the runner image inventories list `xz-utils 5.6.1+really5.4.5-1ubuntu0.4`.
  The sources are `images/ubuntu/Ubuntu2404-Readme.md` in `actions/runner-images` and the ARM inventory that the run log of CI run 49115559799 names.
- `macos-15` and `macos-15-intel`: the inventories have no `xz` line.
  `images/macos/toolsets/toolset-15.json` in `actions/runner-images` installs the Homebrew formula `zstd`. On the host, `brew deps zstd` printed `lz4` and `xz`, and Homebrew links a dependency that is not keg-only, as `xz` is, into its `bin` folder.
  So `xz` is very likely on `PATH`, but no run log proves it.
- Ticket 03 adds a CI step to each job that needs the streams: `command -v xz || brew install xz` on macOS, then `xz --version` on every runner.
  The first CI run then proves the program and records its version in the log.

### GrammarLibrary store

```text
$XDG_CACHE_HOME/bbr/grammar-libraries/                   mode 0700
  <target_name>/                                         mode 0700
    bbr-grammar-<name>-<sha16>.<ext>                     mode 0600, the file_name
    .partial-bbr-grammar-<name>-<sha16>.<ext>-<16 hex>   mode 0600, an unpack in progress
```

- `src/xdg.zig` gets `cacheHome`: `$XDG_CACHE_HOME`, else `$HOME/.cache`, else null.
  `tools/check_xdg_reads.py` adds `XDG_CACHE_HOME` to its list.
- The store is a cache, because the executable can make each file again.
  So it lives under the cache home, not the data home that the brief named. The operator confirmed this.
- The `file_name` keys the store.
  A file is the GrammarLibrary of a pin when its name matches and its size and SHA-256 match the pin.
- An unpack streams the decoder output into a new `.partial-` file and renames it to `file_name`.
  The rename replaces a damaged file in one step.
  The unpack never deletes the file of the current pin before the rename.
- Each successful load sets the modification time of the file that it opened in the store to now.
- After a rename, the unpack deletes the files in the same folder that no bbr used for a long time:
  - each other `bbr-grammar-<name>-*.<ext>` file with a modification time older than 30 days, and
  - each `.partial-` file older than 1 hour, from a crash during an unpack.
  So a Debug and a ReleaseSafe build, or two bbr versions, can share a store and never delete each other's files.
  A file that a process opened in the last 30 days stays, so no process loses a file between its check and its `dlopen`.
- The store holds the files of the builds that the user ran in the last 30 days, and only for the Grammars that those builds loaded.
- The package folder has the same file names. bbr only reads it.

### Lookup order

For each attempt, the loader takes the first step that gives a loaded GrammarLibrary:

1. The package folder holds `file_name`, its size and SHA-256 match the pin, and the open succeeds.
2. The store is usable, it holds `file_name`, its size and SHA-256 match the pin, and the open succeeds.
3. The store is usable, and step 2 found no file or a file that failed its check. The loader unpacks into the store, checks the new file as in step 2, and opens it.
4. Linux only: a Memory load, as the section "Load from memory" describes.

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
- Where no step 4 exists, as on macOS, the reason of the last step is the result.
  The Grammar shows plain text, and Presentation shows one status message, as the section "Readiness event" says.
- The diagnostic log gets the reason and the `dlerror` text or the file system error of each step that failed, also when a later step succeeds.
- The executable directory comes from `std.process.executableDirPath`, which resolves symlinks.
  So a Homebrew link in `bin/` finds the package folder of its Cellar prefix.
- The loader opens a file with `std.c.dlopen` right after the check of the same file.
  It reads `std.c.dlerror` on failure and keeps the text for the status message and the diagnostic log.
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
    /// `dlopen` of a checked file.
    openFile: *const fn (ctx: *anyopaque, path: [:0]const u8, diag: *Diagnostic) OpenError!*anyopaque,
    /// A Memory load of checked bytes. Null where the OS has none.
    openMemory: ?*const fn (ctx: *anyopaque, name: [:0]const u8, bytes: []const u8, diag: *Diagnostic) OpenError!*anyopaque,
    /// `dlsym` on a handle from `openFile` or `openMemory`.
    lookup: *const fn (ctx: *anyopaque, handle: *anyopaque, symbol: [:0]const u8) ?*const anyopaque,
    /// True when the file system of the folder forbids executable mappings.
    forbidsExec: *const fn (ctx: *anyopaque, dir_path: [:0]const u8) bool,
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
   `ENOSYS`, `EMFILE`, and `ENFILE` also give `failed(memory_denied)`, and the log keeps the errno name. `ENOMEM` gives `failed(out_of_memory)`.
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

So on macOS, a store that is missing or forbids executable mappings gives plain text and one status message.
A package can fill the package folder instead.
"Questions for the operator" asks whether macOS should unpack into `$TMPDIR` in that case.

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
    failed: FailureReason,
};

pub const FailureReason = enum {
    no_store,        // no cache home resolves, and the package folder has no good file
    store_noexec,    // the file system of the store forbids executable mappings
    store_io,        // a folder or a file could not be made, written, renamed, or read, or the file read back differs from the pin
    unpack_mismatch, // the decoded bytes do not match their pin
    memory_denied,   // Linux: memfd_create failed, for example with vm.memfd_noexec=2
    out_of_memory,
    open_failed,     // dlopen failed, of a file or of /proc/self/fd/<fd>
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
| `loading` | A step fails | `failed(reason)`, readiness event `failed(reason)` |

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
  `deinit` cancels the group and awaits it. A canceled unpack leaves a `.partial-` file, which the age rule above deletes later.
- The TUI installs the readiness callback after Presentation starts and removes it before Presentation's `deinit`.
  The callback only posts an `AppEvent`, so a late event after the removal is dropped.
- A CLI caller, such as the capture dump, uses `wait`.
  `wait` makes a request and blocks until the state leaves `loading`.
- The loader keeps each `dlopen` handle, and on Linux each memfd, until the process ends, because a prepared `RuntimePackage` holds the `TSLanguage` pointer.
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
  It also goes back to false when the task fails, also with `OutOfMemory`.
- A focused File gets its Spans without a refetch and without a `pending` state.
- The same rule covers an injected Grammar, because the host side's `awaiting` holds the injected bit.
- A re-highlight only follows a `ready` event, so a failed Grammar never loops.
  Its next attempt comes from the next highlight that needs it.

### Readiness event

```zig
// In AppEvent (src/tui/app.zig):
grammar_library: struct {
    grammar: BuiltInGrammar,
    outcome: union(enum) { ready, failed: FailureReason },
},
```

- The loader posts it through a callback that the TUI installs. A CLI process installs none.
- On `ready`, Presentation adds the Grammar to `Storage.ready_grammars`.
  Then it runs the focus queue and the speculative queue.
  It also clears the Review Search `acquired` mark of each File that now needs a re-highlight.
  Review Search sets `done` from `enrichmentNeed`, so it waits for these Files.
- On `failed`, Presentation shows one status message, such as `sql highlighting unavailable: GrammarLibrary failed to load (open_failed)`.
  For `store_noexec`, the message names the store folder, such as `sql highlighting unavailable: the GrammarLibrary store /path forbids executable files (store_noexec)`.
  For `no_store`, it says that neither `XDG_CACHE_HOME` nor `HOME` is set.
  When step 4 ran and failed, the message names the reason of the store step and the reason of step 4, such as `(store_noexec, then memory_denied)`.
  So the user still sees the store problem that the user can fix.
  The diagnostic log gets the `dlerror` text or the file system error of each step that failed.
  It shows the message for the first failure of a Grammar in the process, and again only when the reason changes.
  So repeated attempts from many Files give one message.
- Code highlighting blocks (`src/tui/code_highlighting.zig`) keep the `awaiting` set of their result.
  On `ready`, each ready block whose `awaiting` meets the ready set goes back to the state that queues its Highlighting.

### Commands

The `bbr grammar` verbs for UserGrammars do not change.
M33 adds one verb:

| Command | Effect |
| --- | --- |
| `bbr grammar status` | One line per BuiltInGrammar with its state, its embedded and unpacked sizes, the file path that a load would use, and the license of the parser |

- The states are `linked`, `package`, `unpacked`, `not unpacked`, `damaged`, and `package damaged`.
  `package` and `unpacked` mean that the package folder or the store holds a file that matches the pin.
  `damaged` means that the store holds `file_name` with other bytes. The next load replaces it.
  `package damaged` means that the package folder holds `file_name` with other bytes. bbr skips it, and the line also shows the store state.
- Before the Grammar lines, `status` prints one line with the store folder and one of `usable`, `no cache home`, or `forbids executable files`.
  On Linux, the two last values add `, tries memory`, because `status` never creates a memfd and cannot know that a Memory load works.
- `status` reads and checks files. It never unpacks and never calls `dlopen`.
- `status` earns its place, because it is the only view outside the TUI of where a Grammar's file comes from and whether it matches its pin.
  A packager also uses it to check the package folder.
  The reason of a failed `dlopen` is in the TUI status message and the diagnostic log, not in `status`.
- M33 has no `fetch`, no import, and no `prune`.
  `fetch` and the import served the download. Each build now carries its own bytes.
  `prune` is not needed, because each unpack deletes the files that no bbr used for 30 days.
  One build fills at most 50,954,624 bytes of store on `macos-aarch64`, the raw sum of its 29 GrammarLibraries.

## Tests

- The hermetic Capture tests keep the `linked` build, as answer 9 says.
  `zig build test` builds every test module `linked`.
- One build step builds an `embedded` capture dump.
  It runs with an empty temporary `XDG_CACHE_HOME`, unpacks each GrammarLibrary, and highlights one fixture per Grammar.
  Its output must equal the output of the `linked` capture dump. CI runs it on each runner.
- On Linux runners, the same step runs the `embedded` capture dump once more with `XDG_CACHE_HOME` and `HOME` unset.
  So no cache home resolves, and every GrammarLibrary takes the Memory load.
  Its output must equal the output of the `linked` capture dump, and no store folder appears.
- The pack tool decodes every Embedded GrammarLibrary in memory and compares the size and the SHA-256 with the pin, in every build.
- Loader tests run in `zig build test` with a temporary store and package folder, the fixture table, and the counting `LoaderOs` of the section "Delivery".
  They cover a damaged store file, a damaged package file, a missing cache home, the age rule, request kinds, and concurrent requests.
  The counting `LoaderOs` proves that no open ran on a file or on bytes that failed their check.
- Loader tests for the fallback order use the counting `LoaderOs`:
  - `forbidsExec` returns true for the store. No file is written in the store, `openMemory` runs once with the pinned bytes, and the state becomes `ready`.
  - No cache home resolves. `openMemory` runs once, and the state becomes `ready`.
  - `openFile` fails on a good store file. `openMemory` runs once, the store file stays, and the state becomes `ready`.
  - `openMemory` is null, as on macOS, and the store forbids executable mappings. No file is written, and the state becomes `failed(store_noexec)`.
  - `openMemory` is null, and no cache home resolves. The state becomes `failed(no_store)`.
  - `openMemory` fails with a denial. The state becomes `failed(memory_denied)`.
  - The store forbids executable mappings, and the fixture entry's stream decodes to bytes that differ from its pin. The state becomes `failed(unpack_mismatch)`, and `openMemory` runs 0 times.
  - The Linux `memfd_create` parameter returns `EINVAL`, then success. The loader calls it twice, the second time with `MFD_CLOEXEC` only.
  - The Linux `memfd_create` parameter returns `EACCES`. The loader calls it once, and the state becomes `failed(memory_denied)`.
  - A store file loads but has no `tree_sitter_<name>`. `openMemory` does not run, and the state becomes `failed(missing_symbol)`.
- OS tests run in `zig build test` with `LoaderOs.native`:
  - On Linux, `openMemory` loads the bytes of the `bbr-user-grammar-fixture` library, and `tree_sitter_javascript` returns a `TSLanguage` that is not null.
  - On Linux, `forbidsExec` returns for `/proc` what the `noexec` option of `/proc` in `/proc/self/mounts` says, and false for a temporary folder.
  - On macOS, `openMemory` is null, and `forbidsExec` returns false for a temporary folder.
- Storage tests for re-highlight use a fake Highlighter whose result sets `awaiting`. They need no GrammarLibrary.
- Every test process that runs an `embedded` bbr sets `XDG_CACHE_HOME` to a temporary folder.
- Each new guard gets an entry in `MUTATIONS` in `tools/check_guard_mutations.py`.
  The guards are the pin check before `openFile`, the pin check before `openMemory`, and the stale check in `admissible`.
  The entry for the pin check before `openMemory` names the `unpack_mismatch` test of the fallback cases.

## Out of scope

- A musl or static Linux build.
- A signature check on GrammarLibraries.
- A GrammarLibrary for a UserGrammar.
- Stripping the release debug information, and `-Dcpu=baseline`. A separate ticket handles both.
- Any download or network access for GrammarLibraries.

## Questions for the operator

Each question has a default. The tickets follow the default until the operator answers.

1. **Should macOS unpack into `$TMPDIR` when the store cannot load?**
   macOS has no load from memory, as the section "Load from memory" shows.
   On the host, the per-user `$TMPDIR` allows executable mappings, and a dylib there loaded.
   `src/highlight/user_grammar.zig` already copies a UserGrammar library to a folder under `/tmp` before it opens it.
   Default: no fallback. The Grammar shows plain text with one status message, and a package can fill the package folder.
   Instead, the loader could unpack into a private folder under `$TMPDIR` for the process and delete it at exit.
   That costs a full first use in every process, about 150 ms for `sql`, because each process makes a new file, and the first `dlopen` of a new file is most of that time.
   Or the loader could use `$TMPDIR/bbr-grammar-libraries/<target>/` as a second store with the same rules.
   On macOS, `$TMPDIR` is per user, so the store keeps its owner rule, and only the first process pays the first use.
2. **Should the build check the `xz` version?**
   The flags make the stream depend only on the `xz` version.
   The spike found equal streams for XZ Utils 5.2.5, 5.4.5, 5.8.1, 5.8.4, and 5.8.5, but the `xz` manual makes no such promise.
   A changed stream changes the executable bytes, not the pin, so no store file goes bad.
   Default: no check. The CI log records the version with `xz --version`.
   Instead, the build could fail for an `xz` version outside a tested list, so a release build is byte-equal to a local build.
   That list needs an update for each new XZ Utils version.
