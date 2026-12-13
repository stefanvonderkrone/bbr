# BuiltInGrammar parsers ship as pinned GrammarLibraries inside the executable

ADR-0009 compiled every BuiltInGrammar into the executable, so Highlighting needed no network and no cache. M27 grew the set to 29 BuiltInGrammars, and the raw parse tables made the ReleaseSafe executable about 58 MB on macOS and 102 MB on Linux. The parse tables compress about 12 times. bbr now builds the parser of each BuiltInGrammar as a separate shared library, a GrammarLibrary. The executable embeds each GrammarLibrary compressed, unpacks it into a per-user store on first use, and loads it with `dlopen`. This decision changes the delivery part of ADR-0009. The identity of a BuiltInGrammar stays in the executable.

## Decision

- The executable keeps the tree-sitter runtime, the queries, the GrammarMatch rules, the Capture maps, the Injection catalog, a SHA-256 pin per GrammarLibrary, and the compressed GrammarLibrary. It links no `parser.c` and no `scanner.c`.
- All 29 BuiltInGrammars move. No core set stays linked.
- The build that makes the executable also builds the GrammarLibraries, computes their pins, and compresses them with `std.compress.flate`. No hand-edited checksum exists.
- bbr downloads nothing. A GrammarLibrary comes from a read-only package folder next to the executable, or from the per-user store, or from an unpack of the embedded bytes into the store.
- bbr checks the size and the SHA-256 against the pin before each `std.DynLib.open`. A file in the store that fails the check is replaced by a fresh unpack. There is no trust prompt and no signature check.
- The store is a cache under `$XDG_CACHE_HOME`. Each file name holds the first 16 hex digits of its SHA-256. An unpack deletes the files that no bbr used for 30 days.
- A File whose GrammarLibrary is not ready shows plain text. When the GrammarLibrary becomes ready, bbr highlights the admitted File again in place. It uses the retained bytes and does not fetch again.
- Each File that opens gives a Grammar that is not ready a new load attempt. Other highlights start only a first attempt. At most one load attempt per GrammarLibrary runs at a time.
- `-Dgrammar-delivery=embedded` makes the small executable. `-Dgrammar-delivery=linked` keeps the M27 executable, and the hermetic Capture tests use it.

## Consequences

- A spike shrinks the ReleaseSafe `macos-aarch64` executable from 58,419,472 to 12,976,448 bytes. The 29 compressed GrammarLibraries and their table add 4,368,096 bytes to it. On Linux, the DWARF sections stay until a separate ticket strips them.
- The release archive shrinks by only about 5%, because gzip already compressed the parse tables. The gain is the installed size.
- bbr works offline. No network code, no release asset, and no mirror exist for GrammarLibraries.
- The compressed bytes are part of the executable, so the decoder never reads bytes from outside the executable. The concern of the brief about the std decompressor and hostile input does not apply.
- The first use of a Grammar on a machine costs the unpack, the check, and the first `dlopen`. For `sql` on macOS the measured steps sum to about 100 ms, and the first `dlopen` is most of it. A read and check of the file took about 6 ms right after the write, and a Python test opened an already opened file in under 1 ms in a later process.
- One build writes up to about 51 MB of GrammarLibraries per target into the user's cache, but only for the Grammars that the user opens. Files of other builds stay until no bbr used them for 30 days.
- bbr runs native code from a file in the user's cache. The pin from the same build protects it. A process that runs as the same user can replace a file between the check and the load, but such a process can already change bbr itself.
- A store on a file system that forbids executable mappings makes `dlopen` fail. A package can fill the package folder instead.
- A Linux GrammarLibrary needs `dlopen`, so a static Linux executable stays `linked`.
- If macOS releases get a Developer ID signature with Hardened Runtime, each GrammarLibrary needs the same Team ID signature before the build computes its pin.
- A prepared `RuntimePackage` holds the `TSLanguage` of a GrammarLibrary, so bbr never unloads a GrammarLibrary before the process ends.
- A new Grammar version reaches users only with a new bbr release, because the queries in the executable must match the parser.
