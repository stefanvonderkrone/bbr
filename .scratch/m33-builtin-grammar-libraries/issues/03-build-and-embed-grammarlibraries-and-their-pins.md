# 03: Build and embed GrammarLibraries and their pins

Status: ready-for-agent
Blocked by: none
Spec: [M33 SPEC](../SPEC.md)

## What to build

A developer runs `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=embedded`.
The build makes 29 GrammarLibraries, compresses them, and embeds them with their pins in an executable that links no parser code.
`-Dgrammar-delivery=linked` stays the default in this ticket, so no reviewer loses highlighting before the loader exists.
Follow the SPEC sections "Delivery", "Embedded GrammarLibrary table", and "Compression with xz".

- Add the build option `-Dgrammar-delivery=linked|embedded` and pass `GrammarDelivery` to the executable through the build options.
  The build fails in `embedded` mode for a target that the SPEC does not allow, with a message that names `-Dgrammar-delivery=linked`.
- In `embedded` mode, the executable module gets the runtime and the queries from `addTreeSitter`, but no parser source.
  Each manifest entry gets a `b.addLibrary(.{ .linkage = .dynamic })` named `bbr-grammar-<name>`.
  It uses the target and the optimize mode of the executable, `.strip = true`, `-ffile-prefix-map=<build root>=.`, and `link_libc = true`.
- Add the `xz` package of the SPEC section "Compression with xz" to `build.zig.zon`: the Git URL with the commit of `v5.8.5` and its hash.
  Add `.{ .name = "xz", .licence = "COPYING.0BSD" }` to `zig_packages`, so `requireListed` passes and `THIRD_PARTY_NOTICES` gets the 0BSD text.
- Add `addXzPack`. It compiles the 25 liblzma files of the SPEC with its macros and flags into a static library for `b.graph.host`, always `ReleaseFast`.
  Set `TUKLIB_FAST_UNALIGNED_ACCESS` only for an `x86_64` or `aarch64` host, and `_POSIX_C_SOURCE=200809L` only for a Linux host.
- Add the host tool `tools/xz_pack.zig`. It links the library through `@cImport` of `lzma.h` and writes one stream with the settings of the SPEC.
- Run the tool once per GrammarLibrary with `addRunArtifact`, the library as a file argument, and an output file argument.
  No test step depends on these steps.
- Add the host tool `tools/pack_grammar_libraries.zig`.
  It takes each library and its stream, hashes the library, copies the stream to `<name>.xz`, and writes the `grammar_libraries` Zig file of the SPEC.
  It decodes each stream with `std.compress.xz.Decompress` and fails the build when the size or the SHA-256 differs from the pin.
  It fails the build for a library larger than 16 MiB, with a message that names the Grammar and the dictionary size.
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
  The pack tool's decode check runs in it.
  `zig build test` does not run it, because it compiles every parser once more.
  `.github/workflows/ci.yml` runs it on each runner, as it runs `test-user-grammar-load`.
  Record the time of the step on the host, cold and warm cache, in the ticket comments. CI has a 45-minute job limit.
  Change one byte of one stream in a scratch run and see the step fail with the Grammar's name. Record the run in the ticket comments.
- Run `zig build test-grammar-libraries` with `PATH` set to a folder that holds `zig` and `python3` but no `xz`. It passes, so no outside `xz` program takes part.
- `zig build test --summary all` lists no step of `addXzPack` or `tools/xz_pack.zig`.
- Compare the streams of the host target with the streams of the `xz` 5.8.4 program and the flags of [measurements.md](../measurements.md). All 29 are byte-equal.
- Add the dedicated fixture `tests/fixtures/xz_pack_input.bin`, about 1 MB with repeats, so it does not depend on the target or on a vendor update.
  Compress it with the tool and with the `xz` 5.8.4 program and the flags of [measurements.md](../measurements.md). Both SHA-256 values must be equal. Pin the value in `build.zig`, and record both in measurements.md.
- The step `test-grammar-libraries` compresses the fixture and compares the SHA-256 of the stream with the pinned value.
  CI runs the step on all four runners, so the tool gives the same bytes on every host, also on real `x86_64` hardware, where the emulated spike build failed.
  Change the dictionary size in a scratch run and see the step fail. Record the run in the ticket comments.
- `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=embedded -Dinstall-grammar-libraries=true` installs 29 files in `zig-out/lib/bbr/grammar-libraries/<target_name>/`.
  The `shasum -a 256` of each file starts with the 16 hex digits in its name and equals its pin.
- `nm` on the `embedded` executable finds no `tree_sitter_sql` symbol.
- Record the executable size of both modes for the host target in the ticket comments.
  [measurements.md](../measurements.md) gives 58,435,104 bytes (`linked`) and 11,071,872 bytes (xz spike) on `macos-aarch64`.
  Explain a difference of more than 1% from the spike.
