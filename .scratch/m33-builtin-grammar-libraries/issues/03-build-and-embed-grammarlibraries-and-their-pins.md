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

## Comments

Measurements, 2026-12-13, on the host of [measurements.md](../measurements.md) (Apple M5 Pro, macOS 27.2.1, Zig 0.16.0), commit `23713d06`.
The load average was between 4.5 and 5.6 from other agents.
The section "Fixture of the pinned encoder" of [measurements.md](../measurements.md) holds the fixture values.

- The executable sizes come from the build before PR #81: not stripped, native CPU.
  A `linked` ReleaseSafe `macos-aarch64` executable is 58,409,440 bytes. The spike measured 58,435,104 bytes, 0.04% more.
  An `embedded` ReleaseSafe executable is 10,930,784 bytes. The spike measured 11,071,872 bytes, so this build is 141,088 bytes (1.27%) smaller.
  The difference comes from the queries, an inference that I did not prove byte for byte.
  The spike defined a stub `tree_sitter_<name>`, so its executable kept the queries and the query preparation.
  In this build, `language()` returns null at comptime in `embedded` mode, so the compiler drops every use of the embedded queries.
  The query files under `vendors/tree-sitter` hold 129,397 bytes, and the TypeScript and TSX queries repeat the JavaScript query.
  A line of the `sql` highlight query occurs 6 times in the `linked` executable and 0 times in the `embedded` executable.
  Ticket 04 reads the queries again, so its executable grows back to about the spike size.
- The 29 streams sum to 2,447,852 bytes, and the 29 libraries to 50,954,624 bytes. Both equal the spike to the byte.
- All 29 ReleaseSafe streams of `macos-aarch64` are byte-equal to the streams of the `xz` 5.8.4 program with `env -i` and `--format=xz --check=none --threads=1 --lzma2=preset=9e,dict=16MiB --no-adjust`.
- `zig build test-grammar-libraries`, Debug libraries, empty local and global Zig caches: 13.97 s and 13.75 s, 2 runs.
  Warm: 0.553 s median, 0.494 to 0.591 s, 5 runs.
  The cold run compiles the pack tool in 5 s and `xz_pack` in 4 s, and the `sql` stream takes 3 s. These run in parallel with the 29 libraries.
  CI has a 45-minute job limit, so the step costs well under 1% of it.
- Scratch run: a patch of the pack tool flipped one byte of the `sql` stream. The step failed with `pack_grammar_libraries: the xz stream of sql does not decode to its GrammarLibrary <path>/libbbr-grammar-sql.dylib.`
  I removed the patch.
- Scratch run: `dictionary_size = 8 << 20` in `tools/xz_pack.zig`. The step failed with `xz_pack: the stream of <path>/tests/fixtures/xz_pack_input.bin has SHA-256 70311f67…, but build.zig pins a7538169…`.
  I restored the value.
- `zig build test-grammar-libraries` passed with an empty local cache and `PATH` set to a folder with links to `zig`, `python3`, `git`, and `xcrun`, plus `/bin`. `command -v xz` found nothing.
  `build.zig` runs `git` and `xcrun` when it configures, so the folder needs them. No `xz` program took part.
- `zig build test --summary all` passed: 105 of 105 steps and 2,154 tests. No line of its summary names `lzma`, `xz_pack`, `bbr-grammar-`, or a run of `pack_grammar_libraries`.
- The fixture `tests/fixtures/xz_pack_input.bin` has 1,048,576 bytes and SHA-256 `1515bf40…`. Its stream has 269,388 bytes.
  The tool and the `xz` 5.8.4 program both give the SHA-256 `a75381698afb542a4577d81c4245c28039be6f97a8efd5859aedf129cb5a4976`. `build.zig` pins it.
- `zig build -Doptimize=ReleaseSafe -Dgrammar-delivery=embedded -Dinstall-grammar-libraries=true` installed 29 files in `lib/bbr/grammar-libraries/macos-aarch64/`.
  The `shasum -a 256` of each file starts with the 16 hex digits of its name, and each size and SHA-256 equals its pin in the generated table.
- `nm` on the `embedded` executable finds no `tree_sitter_sql`. `bbr --version` runs.
- `zig build test-grammar-libraries -Dtarget=x86_64-linux-gnu` passed on the host. It built 29 `.so` files, such as `bbr-grammar-sql-38f1c2ab3700e43e.so`, with `target_name` `linux-x86_64`.
- `zig build -Dgrammar-delivery=embedded -Dtarget=x86_64-linux-musl -l` fails with `-Dgrammar-delivery=embedded needs a macOS target or a Linux target with a dynamic glibc, not x86_64-linux-musl. Use -Dgrammar-delivery=linked.`
  `zig build -Dinstall-grammar-libraries=true -l` fails with `-Dinstall-grammar-libraries=true needs -Dgrammar-delivery=embedded.`
  `-Dtarget=x86_64-linux-gnu` with `embedded` configures.

OCR round 1, 2026-12-13, on `ea49b00c..23713d06`:

- Fixed: `tests/check_benchmark_builds_test.py` had no case for the new host tools of `HOST_TOOLS`. A new case fails when a tool name leaves the list.
- Fixed: the ticket comments and measurements.md had no records yet. This comment and the section "Fixture of the pinned encoder" add them.
- Dismissed: `src/highlight/xz_stored_stream.zig` is the root of a module of the pack tool test and a file of the exe module. These are two separate compilations of two targets, so no compilation holds the file twice. The loader tests of ticket 04 live in the exe module and import it by path.
- Dismissed: a test for the two configure checks. They run before any step, the runs above show both messages, and a test would configure the whole build twice in `zig build test`.
- Dismissed: no LZMA-compressed stream in the unit tests. `test-grammar-libraries` decodes all 29 real streams on every run, and the scratch run above shows that it fails on one changed byte.

OCR round 2, 2026-12-13, on `ea49b00c..09c900cc`:

- Fixed: `test-grammar-libraries` packed the streams but compiled no code that reads the generated table.
  The step now also builds the test `M33 table maps the generated GrammarLibraries of an embedded build` with the generated module and runs it on a native target.
  The test maps the table with `byGrammar` and checks each name, file name prefix, size, and xz magic.
  A scratch patch of the pack tool that dropped the last entry made the step fail with `grammar_libraries has no entry for BuiltInGrammar php`. I removed the patch.
  In `zig build test`, the linked exe tests skip this one test.
- Fixed: the doc comment of `Mismatch`.
- Ticket 06: `zig build test -Dgrammar-delivery=embedded` builds the exe tests `embedded`, because they share `exe.root_module`. The SPEC gives the fix to ticket 06. The default `zig build test` stays `linked`.
- Dismissed: `dictionary_size` is in both tools. The pack tool's message names both files, and the fixture pin fails when the encoder value changes.
- Dismissed: no README change. Ticket 06 updates `README.md` and `FEATURES.md` when `embedded` becomes the default.
