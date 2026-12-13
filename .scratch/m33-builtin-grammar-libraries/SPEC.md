# M33 BuiltInGrammar libraries on demand

Status: ready-for-agent
Milestone: M33

The [M33 brief](brief.md) records the design.
Its section "Answers from the grilling, 2026-12-13" is binding.
This SPEC turns the brief into buildable form.
The implementation tickets live in [issues](issues/).
The decision is [ADR-0020](../../docs/adr/0020-builtin-grammar-parsers-ship-as-pinned-grammarlibraries.md).
It changes the delivery model of [ADR-0009](../../docs/adr/0009-built-in-grammars-now-user-grammars-later.md).
The measurements are in [measurements.md](measurements.md).

## Problem Statement

The bbr executable carries the parser code of all 29 BuiltInGrammars.
A ReleaseSafe executable for `macos-aarch64` is 58,420,384 bytes.
Its `__TEXT,__const` section holds the parse tables and is 47,014,584 bytes.
Every reviewer downloads and stores every parser, also for the languages that the reviewer never opens.

## Solution

The parser code of each BuiltInGrammar leaves the executable and becomes a GrammarLibrary.
The release publishes one GrammarLibrary per BuiltInGrammar and target.
bbr downloads a GrammarLibrary in the background on first use, checks its SHA-256 pin, and loads it.
Until then the File shows plain text.
When the GrammarLibrary is ready, bbr highlights the admitted File again in place.

The executable keeps the identity of each BuiltInGrammar.
That identity is the name, the GrammarMatch rules, the queries, the Capture map, the Injection catalog, and the pin.
So a BuiltInGrammar keeps its precedence rules and its Injection rights.

A spike gives the lower bound of the result on `macos-aarch64`.
An executable without parser code and without the loader is 8,608,960 bytes, down from 58,420,384 bytes.
The loader, the downloader, and the pin table add to that. Ticket 09 measures the real size.
A reviewer who reads Go, TypeScript, JSON, and YAML stores 2,027,496 bytes of GrammarLibraries on that target.

## Terms

**GrammarLibrary**:
The shared library that holds the parser of one BuiltInGrammar for one release target.
The executable pins its SHA-256.
bbr downloads it on first use, or the reviewer fetches or imports it in advance.
_Avoid_: plugin, parser download, grammar bundle.

**GrammarLibrary pin**: the record in the executable that names one GrammarLibrary by asset name, size, and SHA-256.

**GrammarLibrary store**: the folder that holds the downloaded GrammarLibraries of one target.

**Readiness event**: the message from the GrammarLibrary loader to Presentation that a BuiltInGrammar became ready or failed.

**Re-highlight**: a new Highlighting of the retained blob of an admitted File.
It runs after a GrammarLibrary that the first Highlighting awaited becomes ready.

A GrammarLibrary is not a UserGrammar.
A UserGrammar comes from the user, needs a trust prompt, and takes no part in Injection.
A GrammarLibrary comes from the bbr release, needs no prompt, and keeps every BuiltInGrammar right.
The doc comments in `src/highlight/` get the term GrammarLibrary in ticket 04.

## Data shapes

### Delivery

```zig
pub const ReleaseTarget = enum { macos_x86_64, macos_aarch64, linux_x86_64, linux_aarch64 };

pub const Delivery = union(enum) {
    /// `-Dgrammar-delivery=linked`. Every parser is in the executable, as in M27.
    linked,
    /// `-Dgrammar-delivery=library`.
    library: struct {
        /// `-Drelease-tag=v<version>`. Null in a development build, which downloads nothing.
        release_tag: ?[]const u8,
        target: ReleaseTarget,
        pins: std.EnumArray(BuiltInGrammar, Pin),
    },
};
```

- `build.zig` generates the `library` value into a Zig file that the executable imports.
- `ReleaseTarget` prints as `macos-x86_64`, `macos-aarch64`, `linux-x86_64`, or `linux-aarch64` in asset names and folders.
- The build fails in `library` mode for any other target, with a message that names `-Dgrammar-delivery=linked`.
- The build fails when `-Drelease-tag` does not equal `v` plus the version before `+`.
  This rule ties the tag to the version check in `.github/workflows/release.yml`.

### GrammarLibrary identity and pin

```zig
pub const Pin = struct {
    /// `bbr-grammar-<name>-<target>-<first 16 hex digits of sha256>.<dylib|so>`.
    asset_name: []const u8,
    size: u64,
    sha256: [32]u8,
};
```

- `<name>` is the tag of `BuiltInGrammar`, which is the nvim-treesitter name, such as `c_sharp`.
- The build computes `size` and `sha256` from the linked library after the link step.
  A small host tool reads the library files and writes the generated Zig file.
  No hand-edited checksum exists.
- The executable and its pins come from the same build, so a pin always matches the library of that build.
- The built library keeps the file name `libbbr-grammar-<name>.<ext>`.
  Its install name and its macOS signature identifier hold that file name, so the file cannot hold its own digest.
  The asset name adds the digest after the build.
  `dlopen` does not depend on the file name.

The build compiles each GrammarLibrary with these settings:

- `.strip = true`. Without it, macOS libraries hold the path and the modification time of each object file.
- `-ffile-prefix-map=<build root>=.`. Without it, the `assert` calls in 9 scanners store the absolute source path on Linux.
- A named target with the baseline CPU and a minimum OS version that `build.zig` states as a constant.
  The target is never `native`, because a native target follows the CPU and the OS version of the build machine.
  For macOS, the constant is the 15.0 minimum that `build.zig` already sets.
  For Linux, it is the default glibc version of Zig 0.16.
- `link_libc = true` and no other library.

[measurements.md](measurements.md) shows the result on one host.
With these settings, two builds of the same parser sources were byte-equal for all four targets.
The builds used other cache folders, another Worktree path, and an unrelated source change.
All builds ran on one Mac with one Zig, so the equality between release runners is not measured yet.
Ticket 08 compares a runner build with a local build.
If they are equal, the asset name changes only when the parser source, its compile flags, or the Zig version change.

### GrammarLibrary store

```text
$XDG_DATA_HOME/bbr/grammar-libraries/          mode 0700
  <target>/                                    mode 0700
    bbr-grammar-<name>-<target>-<sha16>.<ext>  mode 0600, the asset name
    .partial-<asset name>-<random hex>         mode 0600, a download in progress
```

- Only `src/xdg.zig` reads the XDG variables, as `tools/check_xdg_reads.py` checks.
- The asset name keys the store.
  A file is the GrammarLibrary of a pin when its name, its size, and its SHA-256 match the pin.
- A download writes a `.partial-` file in the same folder and checks its size and its SHA-256.
  Then it renames the file into place.
  A failed download deletes its `.partial-` file and never replaces a good file.
- bbr never deletes a pinned file on its own.
  `bbr grammar prune` deletes the files that the current executable does not pin, and stale `.partial-` files.
- A damaged file has the name of a pin but other bytes.
  A download replaces a damaged file through the `.partial-` file and the rename, because the pin protects the new bytes.
  With downloads off, the damaged file stays, and the Grammar becomes `failed(digest_mismatch)`.

### Lookup order

The loader looks for the file of a pin in this order.
It takes the first file whose size and SHA-256 match.

| Build | Order |
| --- | --- |
| Release build (`release_tag` is set) | The GrammarLibrary store, then the package folder `<exe dir>/../lib/bbr/grammar-libraries/<target>/`, then a download if `grammar_download = "auto"` |
| Development build (`release_tag` is null) | `$BBR_GRAMMAR_DIR`, then `zig-out/lib` next to the executable (`<exe dir>/../lib`), then the GrammarLibrary store. No download |

- The package folder lets a package manager install GrammarLibraries, as answer 10 says.
  bbr only reads it. Question 5 asks the operator to confirm it.
- In a development build, `zig-out/lib` holds the libraries under their built name `libbbr-grammar-<name>.<ext>`.
  `$BBR_GRAMMAR_DIR` can hold either name.
- The pin check is the same for every place.

### Loader states

A `linked` build has no loader. `BuiltInPackages` reads the linked parser symbols, as in M27.

A `library` build has one `GrammarLibraries` value per process.
It owns one state per BuiltInGrammar:

```zig
pub const LibraryState = union(enum) {
    /// No use asked for this Grammar yet in this process.
    idle,
    /// The loader task looks the file up, downloads it, checks it, or loads it.
    loading: Attempt,
    /// Checked and loaded. Never unloaded before the process ends.
    ready: *const c.TSLanguage,
    /// The attempt failed.
    failed: struct { reason: FailureReason, attempt: Attempt },
    /// Downloads are off or the build is a development build, and no place holds a good file.
    unavailable,
};

pub const Attempt = enum { first, retry };

pub const FailureReason = enum {
    // A retry can fix these.
    network,         // connect, TLS, proxy, timeout, or a redirect away from https
    http_status,     // a status other than 200 after redirects
    too_large,       // the body grew past the pinned size
    digest_mismatch, // the size or the SHA-256 differs from the pin
    store_io,        // the store folder or the file could not be written or read
    // A retry of the same pinned bytes cannot fix these.
    open_failed,     // std.DynLib.open failed
    missing_symbol,  // tree_sitter_<name> is missing
    abi_mismatch,    // ts_language_abi_version is outside the runtime's range
};
```

Transitions:

| From | Event | To |
| --- | --- | --- |
| `idle` | A request | `loading(first)` |
| `loading(a)` | A place holds a good file, and the open and the checks succeed | `ready`, readiness event `ready` |
| `loading(a)` | No place holds a good file, and downloads are off | `unavailable`, readiness event `failed` |
| `loading(first)` | A step fails with a reason that a retry can fix | `failed(reason, first)`, readiness event `failed` |
| `loading(a)` | A step fails with `open_failed`, `missing_symbol`, or `abi_mismatch` | `failed(reason, retry)`, readiness event `failed` |
| `failed(_, first)` | A request | `loading(retry)`, with a download |
| `loading(retry)` | A step fails | `failed(reason, retry)`, readiness event `failed` |
| `failed(_, retry)` or `unavailable` | A request | `loading(retry)` without a download. It finds the file that `bbr grammar fetch` stored in the meantime, or it goes back to the same state with no readiness event |

- A request never blocks and never reads the disk.
  It moves the state and starts the loader task, or it returns the current state.
- At most one loader task runs per Grammar.
  A request for a Grammar in `loading` starts nothing, so one Grammar never downloads twice at once.
- The loader task never runs on the input or paint path.
- A CLI caller, such as `bbr grammar fetch` or the capture dump, uses `wait`.
  `wait` blocks until the state leaves `loading`.
- The loader opens the library with `std.DynLib.open` right after the check of the same file.
  It keeps the handle until the process ends, because a prepared `RuntimePackage` holds the `TSLanguage` pointer.
- A mutex in `GrammarLibraries` guards each state change.
  The loader publishes `ready` with a release store of the `TSLanguage` pointer.
  The highlighter reads the pointer with an acquire load and no lock.
- `BuiltInPackages.get` prepares a package slot only after it reads `ready`.
  Ticket 02 gives each slot its own once-state, so a prepared Grammar never waits for another Grammar.
  `get` never downloads, so its wait stays at the query preparation.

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
- `idle`, `loading`, and `failed(_, first)` set the bit.
  `failed(_, retry)` and `unavailable` also set the bit, because a later request can still find a fetched file.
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
    /// `Storage.init` copies it from `GrammarLibraries`, and each readiness event `ready` adds to it.
    ready_grammars: bbr.highlight.GrammarSet,
};

pub const EnrichmentNeed = enum { none, enrich, rehighlight };
```

- `Storage.enrichmentNeed(file_idx)` replaces `needsEnrichment(file_idx)`.
  - It returns `enrich` when a side is `pending`.
  - It returns `rehighlight` when a content side's `awaiting` meets `ready_grammars` and `rehighlighting` is false.
  - It returns `none` in every other case.
  Each queue site in Presentation switches on the enum, so a new queue site cannot forget the re-highlight.
- `Storage.init` copies the ready set from the loader.
  So a Refresh after a readiness event still re-highlights a File whose worker read `loading`.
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

### Readiness event

```zig
// In AppEvent (src/tui/app.zig):
grammar_library: struct {
    grammar: BuiltInGrammar,
    outcome: enum { ready, failed },
},
```

- The loader posts it through a callback that the TUI installs. A CLI process installs none.
- On `ready`, Presentation adds the Grammar to `Storage.ready_grammars`.
  Then it runs the focus queue and the speculative queue.
  It also clears the Review Search `acquired` mark of each File that now needs a re-highlight.
  Review Search sets `done` from `enrichmentNeed`, so it waits for these Files.
- On `failed` with `attempt == .first`, Presentation makes one new request for that Grammar when an admitted File awaits it.
  That request starts the one automatic retry.
- On `failed` after the retry, or for `unavailable`, Presentation shows one status message for that Grammar.
  An example is `sql highlighting unavailable: download failed (run bbr grammar fetch sql)`.
  It shows the message once per Grammar and state, not once per File.
- Code highlighting blocks (`src/tui/code_highlighting.zig`) keep the `awaiting` set of their result.
  On `ready`, each ready block whose `awaiting` meets the ready set goes back to the state that queues its Highlighting.

### Settings

```toml
[highlight]
grammar_download = "auto"   # or "never"
grammar_mirror = ""         # an https base URL that serves the release asset names
```

The brief proposed a `[highlight.grammars]` table.
The keys go into `[highlight]` instead, because `[grammars.<name>]` already names UserGrammar overrides.
Two tables with `grammars` in the name would mean different things.

### Commands

The `bbr grammar` verbs for UserGrammars do not change.
M33 adds:

| Command | Effect |
| --- | --- |
| `bbr grammar status` | One line per BuiltInGrammar: `linked`, `ready`, `missing`, or `damaged`. It also prints the license of each parser |
| `bbr grammar fetch <name>...` | Downloads the named GrammarLibraries. Exit code 0 only when each one ends checked |
| `bbr grammar fetch --all` | Downloads every pinned GrammarLibrary |
| `bbr grammar fetch --from <folder> [<name>... \| --all]` | Imports files from a local folder. Each file must match its pin. Either name form is accepted |
| `bbr grammar prune` | Deletes the files of the current target folder that the executable does not pin, and stale `.partial-` files |

- In `status`, `ready` means that a place holds a good file.
  `damaged` means that a file has the name of a pin and fails its check.
  The loader reports such a file as `failed(digest_mismatch)`.
- `fetch` ignores `grammar_download = "never"`, because the reviewer asks for it.
- In a `linked` build, each verb prints that the build links every parser and exits with code 0.

## Download rules

- The URL is `https://github.com/<owner>/bbr/releases/download/<release_tag>/<asset_name>`.
  With a mirror, it is `<grammar_mirror>/<asset_name>`.
  `<owner>` is the public repository owner that the README names.
- The request carries no `Authorization` header and no Bitbucket Credential.
  It uses its own HTTP client setup, not the Bitbucket client.
- Each redirect must stay on `https`. A redirect to another scheme fails with `network`.
- The request uses the proxy policy of M19 and the system certificates.
- The request has a connect timeout and a total timeout.
- The body limit is the pinned size. A larger body stops the download with `too_large`.
- bbr writes the body as raw bytes. No archive reader or decompressor sees it.
- bbr checks the size and the SHA-256 of the `.partial-` file and renames it into place.
  Then the loader checks the file again and opens it.

## Release publication

- Ticket 08 adds a release step that builds the GrammarLibraries and their pins with `-Drelease-tag=<tag>`.
  The archive stays `linked` until ticket 09.
- Each build uploads its 29 GrammarLibraries under their asset names with its archive.
- `tools/publish_release.py` expects the four archives, `SHA256SUMS`, and the 116 GrammarLibraries that the four builds report.
  `SHA256SUMS` lists each GrammarLibrary.
  The final check compares the remote asset names with that set.
- Publication never deletes an asset.
  Each tag has its own assets, so the GrammarLibraries of older releases stay.
- A second run for the same tag must build the same asset names.
  A different digest gives an asset that the check does not expect, and publication fails with the name of that asset.
- `THIRD_PARTY_NOTICES` keeps the license of each parser, because the release still ships every parser.

## Tests

- The hermetic Capture tests keep the `linked` build, as answer 9 says.
  `zig build test` builds `linked`.
- One build step loads the real GrammarLibraries of the host target in a `library` build.
  It highlights one fixture per Grammar. CI runs it on each runner.
- Download tests use a fake transport behind the downloader seam. No test reaches the network.
- Storage tests for re-highlight use a fake Highlighter whose result sets `awaiting`. They need no GrammarLibrary.
- Each new guard gets an entry in `MUTATIONS` in `tools/check_guard_mutations.py`.
  The guards are the pin check before `std.DynLib.open`, the body size limit, the `https` redirect rule, and the stale check in `admissible`.

## Out of scope

- A musl or static Linux build.
- A signature check on GrammarLibraries.
- A GrammarLibrary for a UserGrammar.
- Compressed downloads, unless the operator answers question 2 with yes.

## Questions for the operator

Each question has a default. The tickets follow the default until the operator answers.

1. **When does the one automatic retry run?**
   Answer 4 says that bbr retries a failed download once per process.
   Default: the retry starts when the `failed` event arrives and an admitted File awaits that Grammar.
   Without such a File, it starts on the next request for the Grammar. No timer exists.
   Instead, the retry could wait a fixed time, or only the command could retry.
2. **Should a GrammarLibrary download compressed?**
   `gzip -9` makes `sql` 14 times smaller: 11,751,912 bytes become 849,279 bytes.
   The brief forbids a decoder, because the std decompressor can panic on hostile input.
   A second pin on the compressed bytes, checked before the decoder runs, gives the decoder only bytes that the release built.
   Default: raw files, as the brief says.
   Instead, the release could publish `.gz` assets with two pins each.
   The store keeps raw files either way.
3. **Should the Linux release executable drop its debug sections?**
   The Linux executables carry about 41 MB of DWARF, also after M33.
   On `linux-x86_64`, the spike `library` executable is 50,511,456 bytes, and its other sections sum to 9,809,650 bytes.
   macOS keeps no DWARF in the executable.
   Default: M33 does not change it, because it changes what a crash report on Linux shows.
   Instead, a follow-up ticket could strip the Linux release executable.
4. **Should the release executable also use a named target?**
   The release builds the executable for `native`, so its CPU features and its minimum OS version follow the runner.
   M33 builds GrammarLibraries for a named target, as the byte-equal measurement needs.
   Default: M33 changes only the GrammarLibraries.
   Instead, a follow-up ticket could build the executable for the same named targets.
   This is an inference from `build.zig` and `release.yml`. No run on a release runner checked it.
5. **Is the read-only package folder right for answer 10?**
   Answer 10 says that a packager can fill the store in advance.
   But the store is under `$XDG_DATA_HOME` of each user, and a package manager installs for all users.
   Default: a release build also reads `<exe dir>/../lib/bbr/grammar-libraries/<target>/`, after the store.
   bbr never writes there.
   Instead, packagers could ship a `linked` build, or a setting could name the folder.
