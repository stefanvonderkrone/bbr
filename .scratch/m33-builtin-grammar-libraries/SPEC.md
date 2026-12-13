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
A ReleaseSafe executable for `macos-aarch64` is 58,419,472 bytes, and one for `linux-x86_64` is 101,662,920 bytes.
On `macos-aarch64`, `__TEXT,__const` holds the parse tables and is 47,014,584 bytes.
The parse tables are sparse and compress 12 times with flate, but the executable stores them raw.

## Solution

The build compiles the parser of each BuiltInGrammar as a shared library, a GrammarLibrary.
It compresses each GrammarLibrary with `std.compress.flate` and embeds the compressed bytes and a SHA-256 pin in the executable.
The executable links no parser code.

The first time a File needs a Grammar, a loader task finds or makes the GrammarLibrary file.
It reads a read-only package folder first, then the per-user store.
If neither holds a file that matches the pin, it unpacks the embedded bytes into the store.
It checks the SHA-256 of the file against the pin before each `dlopen`.
Until the GrammarLibrary is ready, the File shows plain text.
When it is ready, bbr highlights the admitted File again in place.

The executable keeps the identity of each BuiltInGrammar.
That identity is the name, the GrammarMatch rules, the queries, the Capture map, the Injection catalog, the pin, and the compressed GrammarLibrary.
So a BuiltInGrammar keeps its precedence rules and its Injection rights, and bbr works offline.

A spike measured the result on `macos-aarch64`.
The embedded executable is 12,976,448 bytes, down from 58,419,472 bytes.
The 29 compressed GrammarLibraries and their table add 4,368,096 bytes to it.
On `linux-x86_64`, the embedded executable is 54,800,760 bytes, and 40,699,620 bytes of that are DWARF sections.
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
  The steps of the first use of `sql` on macOS sum to about 100 ms in the spike.

The brief answers 1, 2, 6, 7, 9, 11, and 12 stand.
Answer 8 names `BBR_GRAMMAR_DIR` and `zig-out/lib` for a development build.
Question 2 asks the operator to confirm that the package folder replaces both.

## Terms

**GrammarLibrary**:
The shared library that holds the parser of one BuiltInGrammar for one target.
The executable embeds it compressed and pins the SHA-256 of its unpacked bytes.
_Avoid_: plugin, parser download, grammar bundle.

**Embedded GrammarLibrary**: the record in the executable that holds the file name, the size, the SHA-256 pin, and the compressed bytes of one GrammarLibrary.

**GrammarLibrary store**: the per-user folder that holds the unpacked GrammarLibraries of one target. It is a cache. Deleting it loses nothing.

**Package folder**: the read-only folder `<exe dir>/../lib/bbr/grammar-libraries/<target>/` that a package can fill. bbr never writes it.

**Unpack**: decompress an Embedded GrammarLibrary into a file in the GrammarLibrary store.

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
  Its table of Embedded GrammarLibraries and its open function are parameters.
  The executable passes the generated table and `dlopen` in `embedded` mode.
  Tests pass a table built from the `bbr-user-grammar-fixture` library of `build.zig` and a counting open function.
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
    /// A raw deflate stream from `std.compress.flate.Compress` at level `best`.
    compressed: []const u8,
};

pub const entries = [_]EmbeddedGrammarLibrary{
    .{ .name = "sql", .file_name = "bbr-grammar-sql-c2c07369....dylib", .size = 11790728, .sha256 = .{ ... }, .compressed = @embedFile("sql.deflate") },
    // one entry per BuiltInGrammar
};
```

- The tool reads each linked library, computes its SHA-256, compresses it, and writes `<name>.deflate` next to the Zig file.
  No hand-edited checksum exists.
- The executable maps `entries` to `std.EnumArray(BuiltInGrammar, *const EmbeddedGrammarLibrary)` at comptime.
  A missing or extra name is a compile error.
- The build compiles each GrammarLibrary with `.strip = true`, `-ffile-prefix-map=<build root>=.`, and `link_libc = true`.
  [measurements.md](measurements.md) shows that without these settings, the libraries hold object paths, modification times, and the absolute build path.
- The built library keeps the file name `libbbr-grammar-<name>.<ext>`.
  On macOS, its install name and its ad hoc signature hold that name, so the file cannot hold its own digest.
  `file_name` adds the digest. `dlopen` does not depend on the file name.
- The tool uses only std. Question 1 asks the operator about xz, which needs a program outside std.
- `THIRD_PARTY_NOTICES` does not change, because every executable still ships every parser.
- `-Dinstall-grammar-libraries=true` installs every GrammarLibrary under its `file_name` into `<prefix>/lib/bbr/grammar-libraries/<target_name>/`.
  That is the package folder of `<prefix>/bin/bbr`.
  The default is false.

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
  So it lives under the cache home, not the data home that the brief named.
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

For each attempt, the loader takes the first step that gives a good file:

1. The package folder holds `file_name`, and its size and SHA-256 match the pin.
2. The store holds `file_name`, and its size and SHA-256 match the pin.
3. The loader unpacks into the store. Then it checks the new file as in step 2.

- A file that fails the check in step 1 is skipped. bbr cannot replace it.
- A file that fails the check in step 2 is replaced in step 3.
- A file that fails the check after step 3 gives `failed(unpack_mismatch)`. That means the build or the store is broken.
- The executable directory comes from `std.process.executableDirPath`, which resolves symlinks.
  So a Homebrew link in `bin/` finds the package folder of its Cellar prefix.
- The loader opens the file with `std.c.dlopen` right after the check of the same file.
  It reads `std.c.dlerror` on failure and keeps the text for the status message and the diagnostic log.
  `std.DynLib.open` maps every failure to `error.FileNotFound`, so it would lose the reason.
- `src/highlight/user_grammar.zig` already opens a UserGrammar library, looks up its symbol, and checks a null `TSLanguage` and the ABI version.
  The loader follows the same steps.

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
    store_io,        // a folder or a file could not be made, written, renamed, or read
    unpack_mismatch, // the unpacked file does not match its pin
    out_of_memory,
    open_failed,     // std.DynLib.open failed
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
- The loader keeps each `std.DynLib` handle until the process ends, because a prepared `RuntimePackage` holds the `TSLanguage` pointer.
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
  The diagnostic log gets the `dlerror` text or the file system error.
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
- A build check decodes every Embedded GrammarLibrary in memory and compares the bytes with the library file that the build linked.
- Loader tests run in `zig build test` with a temporary store and package folder, the fixture table, and the counting open function of the section "Delivery".
  They cover a damaged store file, a damaged package file, a missing cache home, the age rule, request kinds, and concurrent requests.
  The counting open function proves that no open ran on a file that failed its check.
- Storage tests for re-highlight use a fake Highlighter whose result sets `awaiting`. They need no GrammarLibrary.
- Every test process that runs an `embedded` bbr sets `XDG_CACHE_HOME` to a temporary folder.
- Each new guard gets an entry in `MUTATIONS` in `tools/check_guard_mutations.py`.
  The guards are the pin check before `std.DynLib.open` and the stale check in `admissible`.

## Out of scope

- A musl or static Linux build.
- A signature check on GrammarLibraries.
- A GrammarLibrary for a UserGrammar.
- Stripping the release debug information, and `-Dcpu=baseline`. A separate ticket handles both.
- Any download or network access for GrammarLibraries.

## Questions for the operator

Each question has a default. The tickets follow the default until the operator answers.

1. **Should the build compress with xz instead of std flate?**
   Only flate has an encoder in Zig 0.16 std. zstd and xz have only decoders.
   With `xz -9e`, the 29 blobs on `macos-aarch64` are 2,448,316 bytes instead of 4,366,663 bytes.
   The executable would be about 11.1 MB instead of 13.0 MB. I computed this. I did not build it.
   The cost is an `xz` program on every machine that builds `embedded`, or a vendored xz encoder for the build.
   The std xz decoder is also slower. It took 29.2 ms for `sql` against 10.1 ms for flate, median of 35 decodes.
   So xz adds about 19 ms to the first use of `sql`, which sums to about 100 ms with flate. The first `dlopen` is most of it in both cases.
   The size change needs no build to confirm it. The spike executable grew by the blob sum plus 1,433 bytes, so the linker adds each blob as it is.
   Default: std flate, because it adds no build dependency.
   Instead, the build could call `xz` and the loader could use `std.compress.xz`.
2. **Can the package folder replace `BBR_GRAMMAR_DIR` and `zig-out/lib` of answer 8?**
   Answer 8 gave a development build a place to find GrammarLibraries, because a development build had no release to download from.
   Now each build embeds its own GrammarLibraries, so a development build needs no outside file.
   `BBR_GRAMMAR_DIR` could only serve files whose bytes equal the embedded ones, because the pin check rejects all others.
   `zig build -Dinstall-grammar-libraries=true` fills `zig-out/lib/bbr/grammar-libraries/<target>/`, which is the package folder of `zig-out/bin/bbr`.
   Default: no `BBR_GRAMMAR_DIR`. The package folder covers `zig-out/lib`.
   Instead, bbr could read `BBR_GRAMMAR_DIR` before the package folder.
3. **Is the cache home the right place for the store?**
   The brief put the store under the data home.
   The SPEC moves it to `$XDG_CACHE_HOME`, because bbr can make each file again from the executable.
   Tools that clean caches then delete it, and the next first use of each Grammar unpacks again.
   Default: the cache home.
   Instead, the store could stay under the data home, as the brief said.
4. **Should bbr fall back to a temporary folder when the store cannot load?**
   A store fails when no cache home resolves, or when its file system forbids executable mappings.
   `src/highlight/user_grammar.zig` already copies a UserGrammar library to `/tmp` before it opens it.
   Default: no fallback. The Grammar shows plain text with one status message, and a package can fill the package folder.
   Instead, the loader could unpack into a private folder under `/tmp` for the process and delete it at exit.
   That costs the unpack again in every process.
