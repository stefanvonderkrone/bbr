# Check stderr writes on TUI paths

Status: ready-for-agent
Blocked by: none

## Problem

The TUI owns the terminal in raw mode. A direct stderr write on a TUI path puts text on top of the painted screen. ADR 0014 says that a site on a TUI path cannot print. The ADR also says that the one diagnostic record of the site is the evidence.

The same mistake happened twice. M27 commit `5eb344e4` removed `Diagnostic.report`, which wrote a failed lazy query to stderr through `std.debug.lockStderr`. The user grammar code had the write first (`src/highlight/user_grammar.zig`), and the built-in grammar code copied it (`src/highlight/tree_sitter_highlighter.zig`). No check failed on either write.

A plain line check is not enough. `src/main.zig` has about 100 valid `std.debug.print` and stderr calls on CLI paths, and `src/cli_failure.zig` writes CLI messages on purpose.

## Proposal

- Find the modules that only TUI paths reach, such as `src/tui/`, `src/highlight/`, and the File Enrichment code. Triage decides the list.
- Add a line check in `tools/` that fails on `std.debug.print`, `lockStderr`, and `stderr()` in production code of those modules. Read source through `zig_files` in `tools/source_lines.py`, and skip `test` blocks with the shared `production` filter.
- The message names the fix: return `Handle.fail`, and let the boundary record the failure.
- A shared module that the CLI also reaches, such as `src/highlight/user_grammar.zig`, writes its CLI message only through `bbr.cli_failure.fail`. Triage decides whether such a module is in the checked list.

## Acceptance criteria

- [ ] `Diagnostic.report` is gone from `src/highlight/query_predicates.zig`. `src/highlight/tree_sitter_highlighter.zig` and `src/highlight/user_grammar.zig` no longer call it. The failure is the one record of `Handle.fail`.
- [ ] A CLI path that showed the query message, such as `bbr grammar`, still shows it through `bbr.cli_failure.fail`.
- [ ] `Failure.report` moves out of `src/tui/config.zig` to the CLI code in `src/main.zig`, its only caller.
- [ ] The check covers the production code of `src/tui/` and `src/highlight/`. It fails on `std.debug.print`, `lockStderr`, and `stderr()`.
- [ ] The check fails on the `Diagnostic.report` of `main` before this ticket.
- [ ] The check passes on the tree after this ticket. The check exempts only the sites that the 2026-12-01 review lists, each with its reason.
- [ ] `tests/` holds the regression tests of the check, and `zig build test` runs the check.
- [ ] The rule is a section in the matching doc under `docs/rules/`.

## Comments

### 2026-11-18 filed

The operator asked for this ticket after the M27 stderr fix.

### 2026-11-23 triage

- The write is still on `main`. `Diagnostic.report` in `src/highlight/query_predicates.zig` writes through `std.debug.lockStderr`. `src/highlight/tree_sitter_highlighter.zig` line 56 and `src/highlight/user_grammar.zig` line 300 call it. The fix `5eb344e4` is only on the unmerged branch `m27-zig-builtin-grammar`.
- The operator decided: this ticket fixes the write on `main`. The check has no allowlist for it. The m27 merge then resolves a small conflict.
- Checked modules: `src/tui/` and `src/highlight/`. `src/highlight/user_grammar.zig` is in the list. It writes a CLI message only through `bbr.cli_failure.fail`.
- `Failure.report` in `src/tui/config.zig` is called only by `reportConfigFailure` in `src/main.zig`, on a CLI path. Move it to the CLI code instead of an exemption.
- The `benchmark*` functions in `src/tui/presentation.zig` print their results with `std.debug.print`. Only benchmark binaries call them. The check exempts them by name. This leaves a gap: a production function with a `benchmark` prefix passes the check. Write the gap into the rule section.

### 2026-12-01 review

- Only `benchmarkBufferSearch` is `pub`. The other benchmark functions are private. `benchmarkBufferSearch` and the other benchmark functions call them. Each of the ten functions prints with `std.debug.print`.
- The check exempts each benchmark function by its full name, not by a `benchmark` prefix. A prefix lets a new function such as `benchmarkRender` write to stderr without review. A new benchmark function then needs a review and a new entry. These are the ten exempt functions in `src/tui/presentation.zig`:
  - `benchmarkBufferSearch`
  - `benchmarkInitialSession`
  - `benchmarkNavigationRestoration`
  - `benchmarkSearchSelection`
  - `benchmarkHiddenSearchNavigation`
  - `benchmarkDisclosureHandoff`
  - `benchmarkAuthoredSearchInput`
  - `benchmarkCacheFrames`
  - `benchmarkReviewDestination`
  - `benchmarkSidebar`
- This list replaces the prefix gap of the 2026-11-23 triage. The rule section states no prefix gap.
- Three production writes in `src/tui/app.zig` match the check. Each one is an exempt site, and the rule section names its reason:
  - `runPresentation` writes a failed draft load to `std.Io.File.stderr()`. The terminal is not in raw mode yet.
  - `externalEditSmoke` prints with `std.debug.print` after a failed terminal restoration, then exits. The TUI no longer owns the screen. The message names the retained file. Only the `external-edit-smoke` command in `src/main.zig` calls this function.
  - `drainPresentationCommands` prints with `std.debug.print` after a failed terminal restoration of an External Edit, then exits. The TUI no longer owns the screen. The message names the retained file.
- `TestStderr` in `src/tui/app.zig` is a test helper outside a `test` block. It reads `std.Io.File.stderr().handle` and writes nothing. The `production` filter does not skip it. The check exempts it by name, or the ticket moves it into test-only code.
- The other `std.debug.print` calls in `src/tui/` are in `test` blocks. The `production` filter skips them.
