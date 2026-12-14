# BuiltInGrammar parsers ship as pinned GrammarLibraries inside the executable

ADR-0009 compiled every BuiltInGrammar into the executable, so Highlighting needed no network and no cache. M27 grew the set to 29 BuiltInGrammars, and the raw parse tables made the ReleaseSafe executable about 58 MB on macOS and 102 MB on Linux. The parse tables compress about 20 times with xz. bbr now builds the parser of each BuiltInGrammar as a separate shared library, a GrammarLibrary. The executable embeds each GrammarLibrary compressed, unpacks it into a per-user store on first use, and loads it with `dlopen`. This decision changes the delivery part of ADR-0009. The identity of a BuiltInGrammar stays in the executable.

## Decision

- The executable keeps the tree-sitter runtime, the queries, the GrammarMatch rules, the Capture maps, the Injection catalog, a SHA-256 pin per GrammarLibrary, and the compressed GrammarLibrary. It links no `parser.c` and no `scanner.c`.
- All 29 BuiltInGrammars move. No core set stays linked.
- The build that makes the executable also builds the GrammarLibraries and computes their pins. No hand-edited checksum exists.
- The build compresses each GrammarLibrary in the xz format with liblzma of XZ Utils 5.8.5. `build.zig.zon` pins the Git commit of that tag with a hash, and `build.zig` compiles the encoder files as a host tool. No `xz` program on the build machine takes part. bbr decodes with `std.compress.xz`, because Zig 0.16 std has an xz decoder but no xz encoder.
- bbr downloads nothing. A GrammarLibrary comes from a read-only package folder next to the executable, or from the per-user store, or from an unpack of the embedded bytes into the store. bbr has no `BBR_GRAMMAR_DIR`.
- Sometimes the store cannot give a loaded GrammarLibrary. It can be missing, forbid executable mappings, or fail the open. Then bbr on Linux loads the checked bytes from memory with `memfd_create` and `dlopen` of `/proc/self/fd/<fd>`. macOS has no supported load from memory.
- When those steps fail, bbr on both OSes unpacks into a temp store `<temp root>/bbr-grammar-libraries-<euid>/<target>/<build_id>/`, with `$TMPDIR` or else `/tmp` as the temp root. Later processes of the same user reuse it. The temp store has the rules of the store and an owner check. bbr never uses a folder that another user owns or can write. When this also fails, the Grammar shows plain text and one status message.
- bbr checks the size and the SHA-256 against the pin before each `dlopen`, of a file or of a memfd. A file in the store that fails the check is replaced by a fresh unpack. There is no trust prompt and no signature check.
- The store is a cache under `$XDG_CACHE_HOME`. Each build unpacks into its own build folder `<target>/<build_id>/`, where `<build_id>` is the first 16 hex digits of a SHA-256 over the names and pins of the build. Each file name holds the first 16 hex digits of its SHA-256. A load sets the modification time of its build folder when the folder is older than 1 day. Right after that touch, or after it makes its build folder, the loader deletes each other build folder older than 31 days. So a build folder in use stays, and the folder of an old build goes 31 days after its last use. The operator chose whole build folders over single files on 2026-12-14.
- A File whose GrammarLibrary is not ready shows plain text. When the GrammarLibrary becomes ready, bbr highlights the admitted File again in place. It uses the retained bytes and does not fetch again.
- Each File that opens gives a Grammar that is not ready a new load attempt. Other highlights start only a first attempt. At most one load attempt per GrammarLibrary runs at a time.
- `-Dgrammar-delivery=embedded` makes the small executable. `-Dgrammar-delivery=linked` keeps the M27 executable, and the hermetic Capture tests use it.

## Consequences

- An xz spike shrinks the ReleaseSafe `macos-aarch64` executable from 58,435,104 to 11,071,872 bytes. The 29 compressed GrammarLibraries and their table add 2,463,856 bytes to it. Ticket 06 measured the shipped build, stripped and with the baseline CPU: `macos-aarch64` 57,194,400 to 9,924,352 bytes, `linux-x86_64` 57,719,912 to 11,072,248 bytes.
- The compressor is part of the source pin, so no outside program version enters the streams. In the spike, on 3 host setups, the pinned tool gave the same 58 streams as the `xz` 5.8.4 program. The setups were macOS arm64, Linux arm64, and a cross-built Linux amd64 tool under emulation. A CI check covers the real runners. A new XZ Utils version reaches bbr only through a change of `build.zig.zon`.
- A cold build compiles 25 liblzma files and the host tool once. `zig build test` compiles neither.
- `THIRD_PARTY_NOTICES` lists XZ Utils with its 0BSD licence, because every Zig package of bbr gets an entry, although the encoder runs only in the build.
- The release archive shrinks by 23 to 24% in ticket 06, much less than the executable, because gzip already compresses the parse tables well. The main gain is the installed size.
- bbr works offline. No network code, no release asset, and no mirror exist for GrammarLibraries.
- The compressed bytes are part of the executable, so the decoder never reads bytes from outside the executable. The concern of the brief about the std decompressor and hostile input does not apply.
- The first use of a Grammar on a machine costs the unpack, the check, and the first `dlopen`. For `sql` on macOS with xz, it took a median of 148 ms, and the first `dlopen`, the symbol lookup, and the call took 113 ms of it. The decode was 27 ms. A read and check of the file took about 5 ms right after the write, and a Python test opened an already opened file in under 1 ms in a later process.
- One build writes up to about 51 MB of GrammarLibraries per target into the user's cache, but only for the Grammars that the user opens. The build folder of an old build stays for 31 days after its last use, and then the next build that runs deletes it. A new bbr version whose parsers did not change keeps the build id and reuses the unpacked files.
- bbr runs native code from a file in the user's cache. The pin from the same build protects it. A process that runs as the same user can replace a file between the check and the load, but such a process can already change bbr itself.
- On Linux, a store on a file system that forbids executable mappings costs each process a decode and a load from memory, and the memfd pages stay in memory while the process runs. An administrator who sets `vm.memfd_noexec=2` turns that path off, and bbr respects it.
- On macOS, a store that is missing or forbids executable mappings sends the GrammarLibraries to the per-user `$TMPDIR`, or `/tmp`. Only the first process pays the unpack.
- On Linux, `/tmp` is shared. The user ID in the folder name gives each user a folder. Another user who makes that folder first can stop the temp store of a user, but not the store in the cache home or the load from memory.
- A Linux GrammarLibrary needs `dlopen`, so a static Linux executable stays `linked`.
- If macOS releases get a Developer ID signature with Hardened Runtime, each GrammarLibrary needs the same Team ID signature before the build computes its pin.
- A prepared `RuntimePackage` holds the `TSLanguage` of a GrammarLibrary, so bbr never unloads a GrammarLibrary before the process ends.
- A new Grammar version reaches users only with a new bbr release, because the queries in the executable must match the parser.
