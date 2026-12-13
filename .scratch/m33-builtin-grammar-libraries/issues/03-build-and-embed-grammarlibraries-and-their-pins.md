# 03: Build and embed GrammarLibraries and their pins

Status: ready-for-agent
Blocked by: none
Spec: [M33 SPEC](../SPEC.md)

## What to build

A developer runs `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=embedded`.
The build makes 29 GrammarLibraries, compresses them, and embeds them with their pins in an executable that links no parser code.
`-Dgrammar-delivery=linked` stays the default in this ticket, so no reviewer loses highlighting before the loader exists.
Follow the SPEC sections "Delivery" and "Embedded GrammarLibrary table".

- Add the build option `-Dgrammar-delivery=linked|embedded` and pass `GrammarDelivery` to the executable through the build options.
  The build fails in `embedded` mode for a target that the SPEC does not allow, with a message that names `-Dgrammar-delivery=linked`.
- In `embedded` mode, the executable module gets the runtime and the queries from `addTreeSitter`, but no parser source.
  Each manifest entry gets a `b.addLibrary(.{ .linkage = .dynamic })` named `bbr-grammar-<name>`.
  It uses the target and the optimize mode of the executable, `.strip = true`, `-ffile-prefix-map=<build root>=.`, and `link_libc = true`.
- Add the host tool `tools/pack_grammar_libraries.zig`.
  It hashes each library, compresses it with `std.compress.flate.Compress` (raw container, level `best`), and writes the blobs and the `grammar_libraries` Zig file of the SPEC.
  The build runs it with `addRunArtifact` and an output directory, and imports the Zig file as the module `grammar_libraries`.
- The executable maps `entries` to `std.EnumArray(BuiltInGrammar, *const EmbeddedGrammarLibrary)` at comptime. A missing or extra name is a compile error.
- `language()` in `src/highlight/tree_sitter_highlighter.zig` is the only reader of the parser symbols today.
  In `embedded` mode it must not reference `tree_sitter_<name>`.
  Until ticket 04, an `embedded` executable highlights nothing, and `BuiltInPackages.get` returns `error.MissingBuiltInGrammar` as it does for a missing source today.
- Add `-Dinstall-grammar-libraries=true`. It installs each GrammarLibrary under its `file_name` into `<prefix>/lib/bbr/grammar-libraries/<target_name>/`.
- `zig build test` keeps `linked` for every test module.

## Check

- `zig build test` passes. Check the exit code.
- A new build step `test-grammar-libraries` builds the `embedded` blob table for the host target.
  A small Zig test decodes each blob with `std.compress.flate.Decompress` and compares the bytes with the library file that the build linked, and the SHA-256 with the pin.
  `zig build test` does not run it, because it compiles every parser once more.
  `.github/workflows/ci.yml` runs it on each runner, as it runs `test-user-grammar-load`.
  Record the time of the step on the host, cold and warm cache, in the ticket comments. CI has a 45-minute job limit.
  Change one byte of one blob in a scratch run and see the step fail. Record the run in the ticket comments.
- `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=embedded -Dinstall-grammar-libraries=true` installs 29 files in `zig-out/lib/bbr/grammar-libraries/<target_name>/`.
  The `shasum -a 256` of each file starts with the 16 hex digits in its name and equals its pin.
- `nm` on the `embedded` executable finds no `tree_sitter_sql` symbol.
- Record the executable size of both modes for the host target in the ticket comments.
  [measurements.md](../measurements.md) gives 58,419,472 bytes (`linked`) and 12,976,448 bytes (spike) on `macos-aarch64`.
  Explain a difference of more than 1% from the spike.
