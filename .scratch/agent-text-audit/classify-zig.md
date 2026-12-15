# Classification of ZIG.md claims

Scope: `ZIG.md` (31 KB) on branch `agent-text-audit`.
Std source checked: `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std`.
Rule for std API claims: RESTATES when the compiler error for the wrong use names the right API. JUDGMENT when the wrong use compiles but misbehaves.
Note: `tools/check_doc_symbols.py` scans only `AGENTS.md`, `CODING_STANDARDS.md`, and `docs/rules/*.md`. No check reads `ZIG.md`. So no `file:line` citation in `ZIG.md` is checked.

## Header and source lookup

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| header | Re-verify every section when Zig is bumped | JUDGMENT | Process rule. Duplicated by the checklist at the end. Keep one. |
| header | Toolchain is Zig 0.16.0; `zig version` names it | RESTATES | `build.zig.zon:5` `minimum_zig_version = "0.16.0"`. The build fails on an older compiler. |
| header | `zig env` reports `std_dir`, `global_cache_dir` | RESTATES | `zig env` output. |
| header | `build.zig.zon` pins libvaxis and zf commits and hashes | RESTATES | `build.zig.zon:7-13`. |
| header | All facts read from installed stdlib, not memory | JUDGMENT | Provenance note. Cut. It is not checkable and adds no action. |
| header | Companion skill at `.claude/skills/zig/SKILL.md` | RESTATES | Path resolves through symlink `.claude/skills -> ../.agents/skills`. |
| header | Skill has a "Keep this skill and ZIG.md current" section | STALE | `.agents/skills/zig/SKILL.md:37` heading is "Keep the references current". |
| source lookup | Use `std_dir` / `global_cache_dir` from `zig env` | JUDGMENT | Concise. Keep. Duplicates the zig skill "Read the installed source first". Keep one copy. |
| source lookup | Locations change with host, toolchain, cache overrides | JUDGMENT | Cut. Implied by "run `zig env`". |
| source lookup | Find a package under `<cache>/p` by its `build.zig.zon` hash | JUDGMENT | Non-obvious. Keep. |
| source lookup | 0.16 can store packages as `<hash>.tar.gz` | JUDGMENT | Non-obvious. Keep. |
| source lookup | `tar -tf` then `tar -xOf` example | JUDGMENT | Useful recipe. The 3 lines of prose after it restate the code block. Cut them. |
| source lookup | Extract to temp dir for multi-file search | JUDGMENT | Generic shell advice. Cut to one line or drop. |
| source lookup | Empty search does not prove file is missing | JUDGMENT | Non-obvious. Keep. |
| source lookup | Cache holds several versions; checkout hash selects | JUDGMENT | Keep. Merge with the hash step. |

## 1. Writergate

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 1 | Reader/Writer are non-generic vtable types with own buffer | RESTATES | Compiler rejects old `std.io.Reader(...)` generic use. `std/Io/Reader.zig`, `std/Io/Writer.zig`. |
| 1 | Buffers are explicit `[]u8` | RESTATES | Function signatures require the buffer argument. |
| 1 | Format with `writer.print`; no anytype stream | RESTATES | Type errors on old generic writer. |
| 1 | `File.writer` starts positional at offset 0; overwrites redirected output | ENFORCED | `tools/check_stdio_writers.py` fails any non-`writerStreaming` stderr and any stdout writer outside `src/stdout.zig`. Cut to a pointer. |
| 1 | Use `writerStreaming` for stderr; stdout only via `bbr.stdout` | ENFORCED | `tools/check_stdio_writers.py` (docstring states the same rule). |
| 1 | `File.Writer` returns `WriteFailed`, cause in `err` | JUDGMENT | Compiles and loses the cause silently. Keep. Verified `std/Io/File/Writer.zig` has `err` field. |
| 1 | `bbr.stdout` returns cause; closed pipe is `StdoutClosed` | RESTATES | `src/stdout.zig:6,30-46` doc comment and error sets. |
| 1 | `cli_failure.fail` keeps native stderr cause, no BrokenPipe map | RESTATES | `src/cli_failure.zig:6`. Belongs in code doc comment, not ZIG.md. |
| 1 | `drainStreaming` keeps buffered bytes after failed write | JUDGMENT | Verified `std/Io/File/Writer.zig:123`. Compiles; second flush retries. Keep. |
| 1 | So the helper stops after the first failed write | RESTATES | Behavior lives in `src/cli_failure.zig`. Could be a unit test (see top list #6). |
| 1 | `lockStderr` returns `LockedStderr.file_writer` | RESTATES | Verified `std/debug.zig:282`, `std/Io.zig:2404`. Field access errors name the type. |
| 1 | `unlockStderr` flushes that writer | JUDGMENT | Compiles if you also flush or forget. Short. Keep. |
| 1 | Grammar `Diagnostic.report` uses this pair | RESTATES | `src/highlight/query_predicates.zig:30-33`. Cut. |
| 1 | I/O wrappers target these interfaces; prefer `*std.Io.Reader` | JUDGMENT | Design preference. Only 3 non-test `*std.Io.Reader` params in src. Keep one line or cut. |

## 2. std.Io and concurrency

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 2 | `std.Io` centralizes I/O; we use `std.Io.Threaded` | RESTATES | `src/main.zig:2` doc comment. |
| 2 | Code sample `Threaded.init(gpa, .{})` + `threaded.io()` | STALE (misleading) | bbr never builds `Threaded` in production. `main` uses `init.io` (§2.5 says so). Only `fake_client.zig:147` uses `global_single_threaded`. Cut the sample. |
| 2 | `async_limit` defaults to cpu_count-1, falls back | RESTATES | Verified `std/Io/Threaded.zig:1639`. bbr never sets it. Cut. |
| 2 | Work spawns via vtable `async`/`concurrent`/`groupAsync` | RESTATES | `std/Io.zig` VTable. |
| 2 | `http.Client` needs `io`, so no hand-rolled `Thread.Pool` | JUDGMENT | Design decision. Belongs in an ADR. "supersedes an earlier note" is history; cut it. |
| 2 | vaxis loop on main thread; results return as custom events | JUDGMENT | Architecture. Duplicates `src/tui` docs and ADRs. Pointer only. |
| 2 | UI state mutated only on main thread | JUDGMENT | Not checkable cheaply. Keep in TUI state rules, not ZIG.md. |
| 2 | Epoch token guards stale results | RESTATES | Domain fact owned by TUI docs. Cut here. |
| 2 | `concurrent` returns `Future(Ret)` or `ConcurrencyUnavailable` | RESTATES | Signature in `std/Io.zig`. |
| 2 | Production spawn uses `std.Io.concurrent` directly | STALE (implied) | Production spawns must go through `diagnostics.concurrent` (`tools/check_task_spawns.py`, `src/tui/file_enrichment.zig:270`). Add the pointer. |
| 2 | Args tuple copied by value; slice copies header only | JUDGMENT | Compiles, then use-after-free. Keep. |
| 2 | `future.await(io)` takes `*Future` | RESTATES | Compiler error on const future. |
| 2 | Await every future before tearing down worker state | JUDGMENT | Compiles, then UAF. Keep. Partly testable with leak checks but not generally. |
| 2 | `vaxis.Loop(T)` generic over own union; post with `postEvent` | RESTATES | `src/tui/app.zig:78` `vaxis.Loop(AppEvent)`. |
| 2 | tty thread posts only fields it finds via `@hasField` | JUDGMENT | Non-obvious libvaxis behavior. Contradicts §7 "superset" claim in tone. Merge with §7. |
| 2 | Exhaustive `union(enum)` switch must not have `else` | RESTATES | Compiler error "unreachable else prong". Cut. |
| 2 | No `std.heap.ThreadSafeAllocator` in 0.16 | RESTATES | grep of std finds no `ThreadSafeAllocator`. Use fails with "no member named". Keep only the next claim. |
| 2 | Workers use `page_allocator`; gpa main-thread-only | JUDGMENT | Compiles and races. Keep. Note `std/process` `Init.gpa` comment says thread-safe, so the rule is bbr policy. Say so. |
| 2 | Hand ownership across threads via the event | JUDGMENT | Keep, short. |
| 2 | `Io.failing` panics on `swapCancelProtection` | JUDGMENT | Verified: `failing` uses `unreachableSwapCancelProtection` (`std/Io.zig:2742`; doc cites 2745). Runtime panic. Keep. Fix line. |
| 2 | Enter cancel protection only after worker starts | ENFORCEABLE | Test: run the sequential fallback path with `std.Io.failing` and assert no panic. S. May already exist; grep found no `Io.failing` test. |
| 2 | `process.run` returns `RunResult{term,stdout,stderr}`, caller owns | RESTATES | Signature in `std/process.zig`; leak via `testing.allocator`. |
| 2 | `Term` and `Cwd` union shapes | RESTATES | Verified `std/process/Child.zig:94-107`. Switch exhaustiveness gives them. Cut. |

## 2.5 Process entry

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 2.5 | Verified by building M0 | JUDGMENT | Provenance. Cut. |
| 2.5 | `main` can take `std.process.Init` / `Init.Minimal` | RESTATES | `src/main.zig` uses it. |
| 2.5 | Init sample fields gpa, io, arena, environ_map, minimal.args | RESTATES | Verified `std/process.zig` Init struct. Field errors name the fields. |
| 2.5 | Do not build `Threaded` yourself; `init.io` is one | JUDGMENT | Compiles both ways. Keep, short. Could be ENFORCEABLE: line check banning `Io.Threaded.init(` in `src/` outside tests. S. |
| 2.5 | `getEnvVarOwned` is gone; use `env.get` | RESTATES | grep finds no `getEnvVarOwned` in std. Compile error. |
| 2.5 | `env.get` borrows for process lifetime; no free | JUDGMENT | Double free compiles. Keep, short. |
| 2.5 | `Map.get` asserts key has no `=`/NUL | JUDGMENT | Runtime assert. Keep. |
| 2.5 | Test maps via `Environ.Map.init` + `.put` | RESTATES | Repo tests show the pattern. |

## 3. std.http.Client

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 3 | Client is a plain struct literal, `defer deinit` | RESTATES | `init` missing is a compile error. `src/http/std_client.zig:16`. |
| 3 | `request(method, uri, options)` signature, line 1681 | RESTATES | Verified `Client.zig:1681`. |
| 3 | `fetch(FetchOptions)` line 1801 | RESTATES | Verified `Client.zig:1801`. |
| 3 | `fetch` returns only status; body via `response_writer` | JUDGMENT | A caller can compile and get no body. Keep one line. bbr does not call `fetch` (grep). Consider cutting. |
| 3 | `Writer.Allocating` init/toOwnedSlice/written | RESTATES | Compiler names members. |
| 3 | FetchOptions field names, `status.class()` enum | RESTATES | Field and enum errors name them. |
| 3 | `initDefaultProxies` takes `*const Environ.Map` | RESTATES | Signature; `std_client.zig:37`. |
| 3 | TLS built in; no OpenSSL | RESTATES | No C link for TLS in `build.zig`. Cut. |
| 3 | `request` and `fetch` thread-safe; pool has mutex | JUDGMENT | Verified `Client.zig:1-4,1675`. Not visible from types. Keep. |
| 3 | Client allocator must be thread-safe | JUDGMENT | Verified `Client.zig:27`. Also in `std_client.zig:20` doc. Keep one copy (the code doc). |
| 3 | `Request` is not thread-safe; each worker owns one | JUDGMENT | Keep. |
| 3 | Await workers before `Client.deinit` | JUDGMENT | Verified `Client.zig:1304`. Keep. |
| 3 | bbr keeps one TUI Client on `page_allocator` | RESTATES | `src/main.zig:271`. Cut. |
| 3 | Use `std.Uri.parse`; do not hand-roll | ENFORCEABLE | Line check: fail on `indexOf(u8, .*"://")` or `"://"` literal scans in `src/` outside `std_client.zig`. S. Low value; current code complies. |
| 3 | `Uri.parse` requires a scheme | JUDGMENT | Runtime error. `std_client.zig:168` uses `parseAfterScheme` fallback. Keep. |
| 3 | `Uri.Component` is `union{raw,percent_encoded}`; switch sample | RESTATES | Type error on direct slice use. |
| 3 | `bitbucket/url.zig` uses `std.Uri` | RESTATES | `src/bitbucket/url.zig:10,34` says it. Cut. |
| 3 | `fetch` hides response headers; use `request` path | JUDGMENT | Keep. bbr does this in `std_client.zig:80-98,183`. |
| 3 | `receiveHead` / `iterateHeaders` line refs | RESTATES | Verified `Client.zig:1133,644`. |
| 3 | `Response.reader` invalidates head strings | JUDGMENT | Verified `Client.zig:736` `invalidateStrings`. Compiles, dangling. Keep. Could be ENFORCEABLE as a test in `std_client.zig` that reads headers then body. S. |
| 3 | Proxy fields `http_proxy`/`https_proxy: ?*Proxy` | RESTATES | std field names. |
| 3 | `initDefaultProxies` reads env names, line ~1318 | RESTATES | Verified `Client.zig:1318`. |
| 3 | `Proxy` struct shape; CONNECT and Basic supported | RESTATES | std struct. |
| 3 | No NO_PROXY, NTLM, Kerberos, intercepting TLS | JUDGMENT | Non-obvious limit. Keep. Duplicates ADR-0003. Pointer. |
| 3 | bbr rejects non-empty bypass list with proxy set | ENFORCED | `validateProxyEnvironment` `std_client.zig:154` and its tests. Cut. |
| 3 | All wrapped behind `HttpClient` seam | RESTATES | `src/http/client.zig:39`. |

## 4. Allocators

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 4 | `Allocator` is ptr+vtable; seams copy it | RESTATES | `HttpClient`, `PendingReviewStore`, `Highlighter` exist (`src/root.zig:9,41,87`). Cut. |
| 4 | Arena `init`, `allocator()` | RESTATES | Compiler. |
| 4 | `reset(ResetMode) bool`, ResetMode variants | RESTATES | Verified `ArenaAllocator.zig:86`. |
| 4 | `queryCapacity` excludes node storage | JUDGMENT | Semantics not in the type. Keep. |
| 4 | Arena frees only the last allocation individually | JUDGMENT | Keep. |
| 4 | `retain_capacity` keeps pages; cites "§11 of design doc" | JUDGMENT | The design-doc pointer is vague. Cut the pointer. |
| 4 | `retain_with_limit` can return false but arena stays usable | JUDGMENT | Verified. Keep. Note `src/tui/session.zig:117` treats false as `OutOfMemory`, which contradicts "usable". Flag for review. |
| 4 | bbr uses `retain_with_limit` for Buffer and frame arenas | RESTATES | `src/tui/arena_ring.zig:55`, `src/tui/app.zig:256`. Cut. |
| 4 | `GeneralPurposeAllocator` or `c_allocator` backs global tier | STALE | No `GeneralPurposeAllocator` in 0.16 std (`std/heap.zig:20` has `DebugAllocator`). No GPA or `c_allocator` in `src/`. bbr uses `init.gpa`. |
| 4 | `getOrPut` returns borrowed ptrs; caller inits value | JUDGMENT | Uninit value compiles. Keep, short. |
| 4 | Session mention labels use this map | RESTATES | `src/tui/session.zig:95`. Cut. |

## 4.5 Dropping an error

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 4.5 | Only sanctioned drop: `catch` switch naming each error, no `else` | ENFORCED | `tools/check_diagnostics.py` (`cause_drops`, `else_drops`). Rule belongs in `docs/rules/diagnostics.md`. Pointer here. |
| 4.5 | Compiler rejects site when callee gains an error | RESTATES | Compiler behavior of exhaustive error switch. |
| 4.5 | Compiler rejects a name the callee cannot return | RESTATES | Compiler error. |
| 4.5 | `dumpErrorReturnTrace` and TigerBeetle use this form | JUDGMENT | Precedent citation. Cut; it does not guide action. |
| 4.5 | check counts `_ = err;` as drop | ENFORCED | `tools/check_diagnostics.py`. Its failure message should say this. |
| 4.5 | `else` drop = handler neither records nor returns | ENFORCED | `check_diagnostics.py:158 else_drops`. |
| 4.5 | `switch (err)` subject is not a use | ENFORCED | Same check. |
| 4.5 | Capture used elsewhere means cause flows | ENFORCED | Same check. Move 4 lines to the check docstring. |

## 5. Build system

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 5 | `standardTargetOptions` / `standardOptimizeOption` | RESTATES | `build.zig:5,20`. |
| 5 | `addModule` / `createModule` / `addImport` | RESTATES | `build.zig:23-45`. |
| 5 | Build reads env from `b.graph.environ_map` | RESTATES | Verified `std/Build.zig:121`; `build.zig:527,534`. |
| 5 | `runAllowFail` runs Git, returns owned stdout | RESTATES | `build.zig:578`. |
| 5 | `addOptions` / `addOption` / `module.addOptions` | RESTATES | `build.zig:47-49`. |
| 5 | Deps via `url`+`hash`; `dependency` or `lazyDependency` | RESTATES | `build.zig.zon`, `build.zig:30-31`. bbr uses `dependency`, not lazy. |
| 5 | `minimum_zig_version` guards the toolchain | RESTATES | `build.zig.zon:5`. |
| 5 | Pin exact commits, no floating refs | ENFORCEABLE | Line check in a `tools/check_*.py`: every `.url` in `build.zig.zon` must end in `#<40 hex>`. S. |
| 5 | A file belongs to one module; error text | RESTATES | Compiler error "file exists in modules 'bbr' and 'root'" names the cause. |
| 5 | Reach shared decls through `bbr.*`, not path | ENFORCEABLE | Line check: in files under exe-module roots, fail on `@import("../...")` that resolves into a `bbr`-module file. M. The compile error already catches it, so low value. |
| 5 | Vendored C attaches to one module; that module sets `link_libc` | RESTATES | `build.zig:36-53` with comment. |
| 5 | SQLite on exe module only; `bbr` module stays C-free | ENFORCED | `build.zig` gives `mod` no C sources. `@cImport` in `bbr` fails to compile without libc/include path. Comment at `build.zig:36-39` says it. |
| 5 | `@cImport` then works; cflags shown as `-cflags ... --` | JUDGMENT | Debug hint. Cut or keep one line. |
| 5 | Zig 0.16 cannot build libc++ for macOS 26 minimum | RESTATES | `build.zig:6-14` comment and code. |
| 5 | `build.zig` sets minimum to macOS 15; SDK via `xcrun` | RESTATES | `build.zig:13,17`. |
| 5 | SDK headers need `-Wno-elaborated-enum-base` | RESTATES | `addRe2` cpp flags `build.zig:610+`. |

## 5.5 Bounded file reads

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 5.5 | `readFileAlloc` returns `StreamTooLong` at limit even at EOF | JUDGMENT | Off-by-one compiles. Keep. |
| 5.5 | Pass `.limited(max + 1)` for inclusive limit | ENFORCEABLE | Line check: fail on `readFileAlloc(...limited(N))` and `allocRemaining(...limited(N))` without `+ 1` in `src/` (non-test). Baseline existing sites: `grammar_cli.zig:78,132,400` use no `+ 1`. S. |
| 5.5 | API text-file helper accepts exactly 1 MiB | ENFORCEABLE | Test in `src/api/output.zig` with a 1 MiB and a 1 MiB+1 file. S. Code: `output.zig:74`. |
| 5.5 | Line refs `Dir.zig:1326-1338`, `Reader.zig:367-386` | RESTATES | Verified. |
| 5.5 | `openFile` sets O_NONBLOCK only for lock_nonblocking | JUDGMENT | Verified `Dir.zig:547`, `Threaded.zig:4821`. Hang on FIFO compiles. Keep. |
| 5.5 | Use `posix.openat` NONBLOCK, wrap File, check `stat.kind` | RESTATES | Implemented at `src/config_source.zig:28-35`. Keep one pointer line. |
| 5.5 | O_NONBLOCK no effect on regular file reads | JUDGMENT | Keep, short. |
| 5.5 | `File.Reader.err` holds cause; map ReadFailed to `err.?` | JUDGMENT | Verified `File/Reader.zig:19`. Compiles and loses cause. Keep. Possibly ENFORCEABLE via `check_diagnostics.py` (fail on `error.ReadFailed =>` prong that does not read `.err`). M. |
| 5.5 | `.blocked` CancelProtection suppresses `Canceled` | JUDGMENT | Verified `Io.zig:1322-1343`. Keep. |
| 5.5 | Wrap must-finish writes in `swapCancelProtection(.blocked)`, restore | RESTATES | Std doc example at `Io.zig:1334-1335`; used `src/tui/app.zig:1006-1019`. |
| 5.5 | `linux.mknodat` makes a FIFO without libc | RESTATES | Verified `os/linux.zig:990`. Test helper fact only. Cut. |

## 6. Testing

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 6 | `test` blocks and `std.testing` expect API | RESTATES | Language basics. Cut. |
| 6 | `testing.allocator` detects leaks; defer free | RESTATES | Test failure output names the leak. |
| 6 | `std.testing.io` for process tests | RESTATES | Verified `std/testing.zig:35`. Used in repo. |
| 6 | TDD relies on seam fakes, no network/disk/C | JUDGMENT | Architecture. Belongs in ADR-0003. Pointer. |
| 6 | Cannot read env in a `test` block | JUDGMENT | Verified `Environ.Block` is `GlobalBlock` only on windows/wasi/freestanding (`process/Environ.zig:25-33`). Doc says "wasi/freestanding", omits windows. Minor STALE detail. |
| 6 | Real credentials go in `zig build check` | RESTATES | `build.zig:151-153` step description. |
| 6 | Tests run only via `_ = @import` chains from test root | JUDGMENT | Non-obvious; silent. Keep. `src/main.zig:1484` comment also says it. Keep one copy. |
| 6 | Confirm per-step test count rises (`--summary all`) | ENFORCEABLE | Check `tools/check_test_reach.py`: list every `src/**/*.zig` containing `test "`, walk `_ = @import` chains from `src/root.zig` and `src/main.zig` test blocks, fail on unreached files. M. Highest value: the doc says this hid a real bug. |
| 6 | Story: main.zig gained `test { _ = @import("tui/app.zig") }` | JUDGMENT | History. Cut. |
| 6 | Replaying fake + `next` link loops forever | JUDGMENT | Non-obvious. Keep, cut to 2 lines. |
| 6 | Hang shows as stuck `test --listen=-` binary | JUDGMENT | Debug hint. Keep 1 line. |
| 6 | Fix fixture with `responses` sequence or single page | ENFORCEABLE | `FakeHttpClient` could panic after N identical replays of a body with `next` (test-only guard in `src/http/fake_client.zig`). S. Turns a hang into a failure. |
| 6 | Run `zig test src/root.zig` under `sleep N; kill` to find hang | JUDGMENT | Useful. Keep. |
| 6 | Never `pkill -9` a `zig build` | JUDGMENT | Keep. Belongs in zig skill, not API notes. |
| 6 | `iN`/`uN` names shadow primitives | RESTATES | Compiler error "name shadows primitive 'i2'" gives the fix (`@"i2"`). Cut. |

## 6.5 Benchmarking and SIMD

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 6.5 | Use `Clock.awake.now(io)` for elapsed time | RESTATES | `src/benchmark/harness.zig:82,96,136,219` does it. Shared harness. |
| 6.5 | `awake` is monotonic; line refs | RESTATES | Verified `Io.zig:739`. |
| 6.5 | `untilNow(io,.awake).toNanoseconds()` | RESTATES | Verified `Io.zig:906,1002`. |
| 6.5 | Real clock only for wall-clock data | ENFORCEABLE | Line check: fail on `Clock.real` in `src/benchmark/`. S. Low value. |
| 6.5 | Feed results to `doNotOptimizeAway` | RESTATES | `harness.zig:86,124,206`. |
| 6.5 | Checksum detects behavior changes | JUDGMENT | Keep short. |
| 6.5 | `suggestVectorLength` returns `?comptime_int`, null = scalar | RESTATES | Verified `simd.zig:85`. Type tells it. |
| 6.5 | Keep scalar tail; compare fast vs scalar paths | ENFORCEABLE | Test pattern: differential test over lengths 0..2*vec and offsets. Likely exists for ASCII scan. S per SIMD site. |
| 6.5 | bbr uses SIMD only for narrow ASCII early exit | RESTATES | Code location owns this. Cut. |
| 6.5 | Fixture build outside timed region; fresh arena per sample | RESTATES | `harness.zig:136-142` encodes it. |
| 6.5 | Counting allocator at same layer in every benchmark | JUDGMENT | Non-obvious metric pitfall. Keep. |
| 6.5 | Bound quadratic work with saturating ops before alloc | JUDGMENT | Design rule. Belongs in CODING_STANDARDS.md. |
| 6.5 | bbr applies it to LCS and SideBySide matching | RESTATES | Code. Cut. |

## 7. libvaxis

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 7 | Verified against `ca781b3` (`vaxis-0.6.0`) | RESTATES | `build.zig.zon:8-9`. Would go stale silently. ENFORCEABLE: script compares hash in ZIG.md with `build.zig.zon`. S. Better: drop the hash from ZIG.md. |
| 7 | `vaxis.init(io, alloc, env_map, opts)` | RESTATES | Signature; compiler. |
| 7 | Everything writes to `*std.Io.Writer`; `Tty.init` sample | RESTATES | Signatures. |
| 7 | Loop init sample; `nextEvent` | RESTATES | `src/tui/app.zig:78`. |
| 7 | Custom event union must be superset of `vaxis.Event` names | ENFORCED | Loop code references those fields; a missing field is a compile error. Partly conflicts with §2 `@hasField` note. Merge. |
| 7 | `key.matches` examples | RESTATES | API. |
| 7 | `setMouseMode` signature and Mouse fields | RESTATES | Signature, types. |
| 7 | Validate negative mouse coords before unsigned cast | JUDGMENT | `@intCast` panics at runtime in safe builds. Keep. |
| 7 | Cells borrow text until `render()` | JUDGMENT | Compiles, corrupts. Keep. Stated twice (also last bullet). Merge. |
| 7 | OSC 52 `copyToSystemClipboard` signature and package hash | RESTATES | Signature. Hash duplicates `build.zig.zon`. |
| 7 | Clipboard allocator needed only for requests | JUDGMENT | Keep, short. |
| 7 | Core `bbr` module stays vaxis-free | ENFORCED | `build.zig:23-28` gives `mod` no vaxis import; `@import("vaxis")` in `bbr` is a compile error. |
| 7 | Headless `Screen.init` + detached Window literal | RESTATES | Used in `src/tui/selected_version_hardening_test.zig:126` and others. Pointer to a helper is enough. |
| 7 | `Window.print` needs no `Vaxis.init` | JUDGMENT | Keep, short. |
| 7 | "This is how M2 asserts band colors" | JUDGMENT | History. Cut. |
| 7 | `Window.print` takes Segments, returns PrintResult | RESTATES | Signature; `render.zig:857,915`. |
| 7 | Use segment slice for partial styling | JUDGMENT | Keep one line. |
| 7 | `.wrap = .none` does not clip; use 1-row child | JUDGMENT | Compiles, bleeds. Keep. |
| 7 | `rgbFromUint`; Color union; `std.meta.eql` | RESTATES | Types. |
| 7 | Gutter text from arena reset after render | JUDGMENT | Duplicate of "cells borrow text". Merge. |

## 8 to 10, checklist

| section | claim | class | evidence / proposed check |
|---|---|---|---|
| 8 | `tcgetattr` returns `TermiosGetError!termios`; pipe gives `NotATerminal` | RESTATES | Verified `posix.zig:1161`. Error set is in the type. |
| 8 | `tcsetattr(fd,.NOW,term)` takes value | RESTATES | Verified `posix.zig:1176`. |
| 8 | auth login restores with `defer` | RESTATES | `src/main.zig:918-925`. |
| 8 | macOS `ECHO`/`ECHONL` are bool fields | RESTATES | Verified `c.zig:9332`. Type. |
| 8 | Prompt clears both and writes own newline | RESTATES | `src/main.zig:925`. |
| 9 | Linux `openDir` uses O_PATH unless `.iterate` | JUDGMENT | Verified `Threaded.zig:5268`. Linux-only runtime BADF; macOS dev never sees it. Keep. |
| 9 | `setPermissions` on O_PATH fails BADF | JUDGMENT | Verified `Threaded.zig:8948`. Keep, merge with above. |
| 9 | Pass `.iterate = true`; `createDirPathOpen` option | ENFORCEABLE | Line check: fail when a function calls `.setPermissions(` on a Dir opened without `.iterate = true` in the same function. M. The Linux test already catches it in CI. |
| 9 | Auth storage tests verify on Linux | ENFORCED | Auth storage tests. Only on Linux CI. Pointer. |
| 10 | `readLink` returns length or `NotLink` | RESTATES | Error set in type. Verified `Dir.zig:1263`. |
| 10 | `realPathFileAlloc` owned, follows chains, needs target | JUDGMENT | Existence requirement is runtime. Keep, short. |
| 10 | `File.Atomic.replace` renames over the entry | JUDGMENT | Replaces a symlink with a file. Keep. |
| 10 | To keep symlink, create in target dir and replace target | ENFORCEABLE | Test: save through a symlink, assert link survives. S. Check whether one exists near `createFileAtomic` users (`grammar_cli.zig:114`). |
| checklist | 28 re-verify items mirror section facts | JUDGMENT | Every item repeats a section claim. Collapse to "re-verify every section". ~2.6 KB saved. |
| checklist | `Snapshot.readRegular` | RESTATES | Correct: `readRegular` is a member of `Snapshot` (`src/config_source.zig:5,28`). |
| checklist | `dumpErrorReturnTrace` uses `error.WriteFailed => {}` | RESTATES | std internals; no bbr action depends on it. Cut. |

## Summary

Bytes per class (estimate, 31 KB total):

| class | bytes | share |
|---|---|---|
| RESTATES | ~13.5 KB | 44% |
| JUDGMENT | ~11.5 KB (of which ~3 KB is history, provenance, or duplicates to cut) | 37% |
| ENFORCED | ~2.0 KB | 6% |
| ENFORCEABLE | ~2.5 KB | 8% |
| STALE | ~0.8 KB | 3% |
| checklist overlap (counted above) | ~2.6 KB | |

STALE items to fix now:
1. §4 `GeneralPurposeAllocator`: it is gone in 0.16 (`DebugAllocator`), and bbr uses `init.gpa`.
2. Header: skill section name is "Keep the references current", not "Keep this skill and ZIG.md current".
3. §2 `Threaded.init` sample: bbr does not build its own runtime. Production spawns go through `diagnostics.concurrent`, not `io.concurrent`.
4. §6 `Environ.Block.global`: it also exists on windows, not only on wasi and freestanding.
5. §2 `Io.zig:2745`: the function starts at line 2742.

Flag for review: §4 says a `false` from `retain_with_limit` leaves the arena usable. But `src/tui/session.zig:117` maps `false` to `OutOfMemory`.

Ranked ENFORCEABLE conversions (value / effort):

1. **Test reach check** (`tools/check_test_reach.py`, M). Walk the `_ = @import` chains in test blocks from `src/root.zig` and `src/main.zig`. Fail on any `src/**/*.zig` with a `test "` that the walk does not reach. This replaces §6 discovery prose and the "watch the count" ritual. The doc says this gap hid a real bug.
2. **Inclusive read limit** (line check, S). Fail on a `readFileAlloc` or `allocRemaining` call with `.limited(N)` and no `+ 1` in non-test `src/`. Keep a baseline for the `grammar_cli.zig:78,132,400` sites, or fix them.
3. **Pinned dependency commits** (line check, S). Every `.url` in `build.zig.zon` must end in `#` plus 40 hex chars.
4. **Fake pagination guard** (S). `FakeHttpClient` fails the test after N identical replays of a body with a `next` link. This turns a silent hang into a failure.
5. **`Io.failing` fallback test** (S). Run the sequential fallback with `std.Io.failing` and assert that it completes. This enforces "enter cancel protection only after start".
6. **Exact 1 MiB API read test** (S). Test `src/api/output.zig` at 1 MiB and at 1 MiB + 1.
7. **Symlink-preserving save test** (S). Assert that an atomic save through a symlink keeps the link.
8. **No production `Io.Threaded.init`** (line check, S). Ban it in non-test `src/` and point to `init.io`.
9. **`ReadFailed` maps to `reader.err`** (extend `check_diagnostics.py`, M).
10. **`setPermissions` needs an `.iterate` dir** (line check, M). This one has low value because the Linux tests catch it.

Net: after the STALE fixes, cut the RESTATES rows and turn the ENFORCED rows into pointers. That brings `ZIG.md` to about 10 to 12 KB of JUDGMENT plus the source lookup recipe.
