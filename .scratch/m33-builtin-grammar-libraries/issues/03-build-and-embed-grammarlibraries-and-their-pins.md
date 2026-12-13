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
- Find `xz` with `b.findProgram(&.{"xz"}, &.{})` once, at configure time.
  When it fails, use `"xz"` as argv[0], add one `b.addFail` step with the text of the SPEC section "Compression with xz", and make each `xz` step depend on it.
  The text starts with no `error:`, because the build runner prints that prefix.
  `zig build test` and `zig build -Dgrammar-delivery=linked` must still work on a machine without `xz`.
- Add one `b.addSystemCommand` per GrammarLibrary with the exact `xz` command of the SPEC.
  Pass the library with `setStdIn(.{ .lazy_path = ... })`, take the stream with `captureStdOut`, and call `clearEnvironment`.
  Do not use `removeEnvironmentVariable`. The SPEC says why.
- Add the host tool `tools/pack_grammar_libraries.zig`.
  It takes each library and its stream, hashes the library, copies the stream to `<name>.xz`, and writes the `grammar_libraries` Zig file of the SPEC.
  It decodes each stream with `std.compress.xz.Decompress` and fails the build when the size or the SHA-256 differs from the pin.
  It fails the build for a library larger than 16 MiB, with a message that names the Grammar and the dictionary flag.
  The build runs it with `addRunArtifact` and an output directory, and imports the Zig file as the module `grammar_libraries`.
- In `.github/workflows/ci.yml` and `.github/workflows/release.yml`, add a step before the first build in each job that needs the streams.
  On macOS it runs `command -v xz || brew install xz`. On every runner it then runs `xz --version`.
  The SPEC says why: the Ubuntu runner inventories list `xz-utils`, but the macOS inventories do not.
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
- Run the build with `PATH` set to a folder without `xz` and with `-Dgrammar-delivery=embedded`. It fails with the SPEC's error text.
  `zig build test` with the same `PATH` passes. Record both runs in the ticket comments.
- Run the build twice, with `XZ_OPT=--block-size=1MiB` set and unset, each with its own empty `--cache-dir`. The `<name>.xz` outputs are byte-equal.
- Run the build twice with one `--cache-dir` and a changed `PWD` or another unrelated variable. The second run starts no `xz` command.
- The first CI run after this ticket prints `xz --version` on all four runners. Record the versions in [measurements.md](../measurements.md).
- `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=embedded -Dinstall-grammar-libraries=true` installs 29 files in `zig-out/lib/bbr/grammar-libraries/<target_name>/`.
  The `shasum -a 256` of each file starts with the 16 hex digits in its name and equals its pin.
- `nm` on the `embedded` executable finds no `tree_sitter_sql` symbol.
- Record the executable size of both modes for the host target in the ticket comments.
  [measurements.md](../measurements.md) gives 58,435,104 bytes (`linked`) and 11,071,872 bytes (xz spike) on `macos-aarch64`.
  Explain a difference of more than 1% from the spike.
