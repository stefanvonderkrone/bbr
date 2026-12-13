# BuiltInGrammar parsers ship as pinned GrammarLibraries

ADR-0009 compiled every BuiltInGrammar into the executable, so Highlighting needed no network and no cache. M27 grew the set to 29 BuiltInGrammars, and the parse tables made the ReleaseSafe executable about 58 MB on macOS. Most reviewers read a few languages, but every reviewer downloads and stores every parser. bbr now builds the parser of each BuiltInGrammar as a separate shared library, a GrammarLibrary, and loads it on first use. This decision changes the delivery part of ADR-0009. The identity of a BuiltInGrammar stays in the executable.

## Decision

- The executable keeps the tree-sitter runtime, the queries, the GrammarMatch rules, the Capture maps, the Injection catalog, and a SHA-256 pin per GrammarLibrary. Only `parser.c` and `scanner.c` move out.
- All 29 BuiltInGrammars move. No core set stays linked.
- The build that makes the executable also builds the GrammarLibraries and generates the pins from their bytes. No hand-edited checksum exists.
- `-Dgrammar-delivery=library` is the release build. `-Dgrammar-delivery=linked` keeps the M27 executable, and the hermetic Capture tests use it.
- A GrammarLibrary comes from the GitHub release of the same tag, from a configured `https` mirror, or from a local folder. bbr downloads it automatically in the background. A setting turns downloads off.
- bbr checks the size and the SHA-256 against the pin before each `std.DynLib.open`. The pin is the only trust check. There is no trust prompt and no signature check.
- The asset name holds the first 16 hex digits of the SHA-256. The asset name keys the store. The build compiles GrammarLibraries so that the same parser sources give the same bytes. So a new release downloads a GrammarLibrary again only when its bytes change.
- A File whose GrammarLibrary is not ready shows plain text. When the GrammarLibrary becomes ready, bbr highlights the admitted File again in place. It uses the retained blob and does not fetch again.
- bbr retries a failed download once per process. `bbr grammar fetch` retries by hand, and a later request in a running bbr finds the fetched file.

## Consequences

- A spike without the loader shrinks the ReleaseSafe `macos-aarch64` executable from 58,420,384 to 8,608,960 bytes. The loader adds to that. A GrammarLibrary is between about 10 KB (`json`) and 11.8 MB (`sql`).
- bbr runs native code that it downloaded. The pin from the same build is the protection. A process that runs as the same user can replace a file between the check and the load, but such a process can already change bbr itself.
- The first use of a language on a machine without its GrammarLibrary needs the network. Offline reviewers use `bbr grammar fetch --from`, a mirror, a package that installs into the read-only package folder, or a `linked` build.
- Each release publishes 116 more assets, about 200 MB in total. Publication never deletes an asset, so an older bbr keeps its downloads.
- A Linux GrammarLibrary needs `dlopen`, so a static Linux executable is not possible while M33 applies.
- If macOS releases get a Developer ID signature with Hardened Runtime, each GrammarLibrary needs the same Team ID signature before the build computes its pin.
- A prepared `RuntimePackage` holds the `TSLanguage` of a GrammarLibrary, so bbr never unloads a GrammarLibrary before the process ends.
- A new Grammar version reaches users only with a new bbr release, because the queries in the executable must match the parser.
