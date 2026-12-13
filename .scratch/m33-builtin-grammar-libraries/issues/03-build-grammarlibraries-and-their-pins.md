# 03: Build GrammarLibraries and their pins

Status: ready-for-agent
Blocked by: none
Spec: [M33 SPEC](../SPEC.md)

## What to build

A developer runs `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=library`.
The build makes an executable without parser code, 29 GrammarLibraries in `zig-out/lib`, and a generated pin table that the executable imports.
`-Dgrammar-delivery=linked` stays the default in this ticket, so no reviewer loses highlighting before the loader exists.

- Add the build option `-Dgrammar-delivery=linked|library` and `-Drelease-tag=<tag>`.
  The build fails when the tag does not equal `v` plus the version before `+`.
  The build fails in `library` mode for a target that is not one of the four release targets, with a message that names `-Dgrammar-delivery=linked`.
- In `library` mode, `addTreeSitter` adds the runtime and the queries to the executable but no parser source.
  Each manifest entry gets a `b.addLibrary(.{ .linkage = .dynamic })` named `bbr-grammar-<name>`.
  It uses the settings of the SPEC section "GrammarLibrary identity and pin": `strip`, `-ffile-prefix-map`, a named target, and `link_libc`.
- A host tool hashes each linked library and writes the generated Zig file with `Delivery` and the `Pin` of each BuiltInGrammar, as the SPEC names them.
- `language()` in `src/highlight/tree_sitter_highlighter.zig` is the only reader of the parser symbols today.
  In `library` mode it must not reference `tree_sitter_<name>`.
  Until ticket 04, a `library` executable highlights nothing, and `BuiltInPackages.get` returns `error.MissingBuiltInGrammar` as it does for a missing source today.
- `zig build test` keeps the `linked` build.

## Check

- `zig build test` passes. Check the exit code.
- `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=library` installs 29 files in `zig-out/lib`, and `shasum -a 256` of each equals the pin in the generated file.
- A new build step, or a script under `tests/`, builds the libraries twice and compares the bytes. It fails if one library differs.
  The two builds use two empty cache folders and two copies of the source tree at different paths.
  On macOS, run it once with `.strip = false` to see it fail. On Linux, run it once without the prefix map to see it fail.
  [measurements.md](../measurements.md) shows both failures.
- `nm` on the `library` executable finds no `tree_sitter_sql` symbol.
- Record the executable size of both modes for the host target in the ticket comments.
