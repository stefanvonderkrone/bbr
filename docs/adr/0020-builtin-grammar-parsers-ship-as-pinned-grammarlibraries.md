# BuiltInGrammar parsers ship as pinned GrammarLibraries inside the executable

ADR-0009 compiled every BuiltInGrammar into the executable, so Highlighting needed no network and no cache. M27 grew the set to 29 BuiltInGrammars, and the raw parse tables made the ReleaseSafe executable about 58 MB on macOS and 102 MB on Linux. The parse tables compress about 20 times with xz. bbr now builds the parser of each BuiltInGrammar as a separate shared library, a GrammarLibrary. The executable embeds each GrammarLibrary compressed, unpacks it into a per-user store on first use, and loads it with `dlopen`. This decision changes the delivery part of ADR-0009. The identity of a BuiltInGrammar stays in the executable.

## Decision

- The executable keeps the tree-sitter runtime, the queries, the GrammarMatch rules, the Capture maps, the Injection catalog, a SHA-256 pin per GrammarLibrary, and the compressed GrammarLibrary. It links no `parser.c` and no `scanner.c`.
- All 29 BuiltInGrammars move. No core set stays linked.
- The build that makes the executable also builds the GrammarLibraries and computes their pins. No hand-edited checksum exists.
- The build compresses each GrammarLibrary with the `xz` program of XZ Utils. It runs `xz` single-threaded, with fixed flags and an empty environment, so `XZ_OPT` and `XZ_DEFAULTS` have no effect. bbr decodes with `std.compress.xz`, because Zig 0.16 std has an xz decoder but no xz encoder.
- bbr downloads nothing. A GrammarLibrary comes from a read-only package folder next to the executable, or from the per-user store, or from an unpack of the embedded bytes into the store. bbr has no `BBR_GRAMMAR_DIR`.
- Sometimes the store cannot give a loaded GrammarLibrary. It can be missing, forbid executable mappings, or fail the open. Then bbr on Linux loads the checked bytes from memory with `memfd_create` and `dlopen` of `/proc/self/fd/<fd>`. macOS has no supported load from memory, so there the Grammar shows plain text and one status message.
- bbr checks the size and the SHA-256 against the pin before each `dlopen`, of a file or of a memfd. A file in the store that fails the check is replaced by a fresh unpack. There is no trust prompt and no signature check.
- The store is a cache under `$XDG_CACHE_HOME`. Each file name holds the first 16 hex digits of its SHA-256. An unpack deletes the files that no bbr used for 30 days.
- A File whose GrammarLibrary is not ready shows plain text. When the GrammarLibrary becomes ready, bbr highlights the admitted File again in place. It uses the retained bytes and does not fetch again.
- Each File that opens gives a Grammar that is not ready a new load attempt. Other highlights start only a first attempt. At most one load attempt per GrammarLibrary runs at a time.
- `-Dgrammar-delivery=embedded` makes the small executable. `-Dgrammar-delivery=linked` keeps the M27 executable, and the hermetic Capture tests use it.

## Consequences

- An xz spike shrinks the ReleaseSafe `macos-aarch64` executable from 58,435,104 to 11,071,872 bytes. The 29 compressed GrammarLibraries and their table add 2,463,856 bytes to it. On Linux, the DWARF sections stay until a separate ticket strips them.
- Every machine that builds the small executable needs `xz` on `PATH`. A build without it fails with a message that names `xz`, how to install it, and `-Dgrammar-delivery=linked`. The `linked` build and its tests need no `xz`.
- The `xz` manual does not promise equal output across XZ Utils versions. XZ Utils 5.2.5, 5.4.5, 5.8.1, 5.8.4, and 5.8.5 gave equal streams in the spike. A changed stream changes the executable bytes but not the pin.
- The release archive shrinks by only about 5%, because gzip already compressed the parse tables. The gain is the installed size.
- bbr works offline. No network code, no release asset, and no mirror exist for GrammarLibraries.
- The compressed bytes are part of the executable, so the decoder never reads bytes from outside the executable. The concern of the brief about the std decompressor and hostile input does not apply.
- The first use of a Grammar on a machine costs the unpack, the check, and the first `dlopen`. For `sql` on macOS with xz, it took a median of 148 ms, and the first `dlopen`, the symbol lookup, and the call took 113 ms of it. The decode was 27 ms. A read and check of the file took about 5 ms right after the write, and a Python test opened an already opened file in under 1 ms in a later process.
- One build writes up to about 51 MB of GrammarLibraries per target into the user's cache, but only for the Grammars that the user opens. Files of other builds stay until no bbr used them for 30 days.
- bbr runs native code from a file in the user's cache. The pin from the same build protects it. A process that runs as the same user can replace a file between the check and the load, but such a process can already change bbr itself.
- On Linux, a store on a file system that forbids executable mappings costs each process a decode and a load from memory, and the memfd pages stay in memory while the process runs. An administrator who sets `vm.memfd_noexec=2` turns that path off, and bbr respects it.
- On macOS, a store that is missing or forbids executable mappings leaves the BuiltInGrammars without highlighting. A package can fill the package folder instead.
- A Linux GrammarLibrary needs `dlopen`, so a static Linux executable stays `linked`.
- If macOS releases get a Developer ID signature with Hardened Runtime, each GrammarLibrary needs the same Team ID signature before the build computes its pin.
- A prepared `RuntimePackage` holds the `TSLanguage` of a GrammarLibrary, so bbr never unloads a GrammarLibrary before the process ends.
- A new Grammar version reaches users only with a new bbr release, because the queries in the executable must match the parser.
