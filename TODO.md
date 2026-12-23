# TODO

Actionable, near-term work. Grouped by milestone; check off as completed. Each item should be
small enough to land in one focused change with tests where the seam allows.

Sizes are relative effort (S/M/L), not calendar estimates. Dependencies noted per milestone.

## M0 — Walking skeleton  ·  S  ·  ✅ done
- [x] `build.zig` + `build.zig.zon`: pin libvaxis (`ca781b3`, min zig 0.16.0) and zf (`c35c421`).
- [x] `Credential` from env (`BITBUCKET_USERNAME` / `BITBUCKET_TOKEN` / `BITBUCKET_WORKSPACE`); fail clearly if missing.
- [x] `HttpClient` vtable seam + `StdHttpClient` (std.http.Client) + `FakeHttpClient`.
- [x] `initDefaultProxies` wired from env in `StdHttpClient`.
- [x] Bitbucket adapter: `getPullRequest(id)` → typed `PullRequest`; classify `ApiError`.
- [x] vaxis boots, alt-screen, quit key; render one PR's title/author/branches.
- [x] Test: FakeHttpClient fixture → parsed PullRequest; 401/429/5xx → correct `ApiError`. (8/8 pass)

## M1 — Diff model & parser (pure, no UI)  ·  S/M  ·  ✅ done
- [x] Bitbucket: `getDiff` (raw unified text). ✅ done. The parser supplies the File list used by the viewer; M17 closed the paginated `getDiffStat` deferral as obsolete because no accepted workflow needs its remote-only metadata.
- [x] Diff parser: RawDiff → `Diff`/`File`/`Hunk`/`Line` (Bitbucket line numbers authoritative). ✅ done — `src/diff/parser.zig`, zero-copy over the raw text.
- [x] `File` status (added/modified/removed/renamed). ✅ done. Full blob acquisition later shipped lazily in M9 because Bitbucket serves blobs from a separate endpoint.
- [x] Tests: fixtures — hunk boundaries, line numbering, adds/removes, `\ No newline`, count-omitted ranges, malformed headers, end-to-end getDiff→parse. **No UI.** ✅ 8 diff tests + 3 getDiff tests (19 total green).

## M2 — Unified diff viewer (open by id)  ·  M  ·  ✅ done
- [x] `Theme` abstraction + one default. ✅ `src/tui/theme.zig` — `dark`; selectable themes are M12.
- [x] Presentation: Sidebar (files) + DiffPane (unified) with neutral/green/red backgrounds. ✅ `src/diff/buffer.zig` (pure flatten → rows) + `src/tui/render.zig` (full-width bands, gutter line numbers, sidebar highlight).
- [x] Buffer-scoped arena. ✅ in `app.run` (buffer arena + per-frame gutter arena, reset after render). Background runtime + event queue + Session Epoch later shipped in M4, when PRs became switchable.
- [x] Basic navigation: arrows + core motions (`j`/`k`, `ctrl-d`/`ctrl-u`, `gg`/`G`, numeric Count). ✅ `src/tui/nav.zig` (pure) wired in `app.run`.
- [x] Test: headless surface asserts cell colors for a known Buffer. ✅ `render.zig` builds a detached Window over `Screen.init` and asserts band bg + sidebar highlight via `readCell`; nav math + buffer flatten unit-tested. Suite green.

## M3 — Comments (read)  ·  M  ·  ✅ done
- [x] Bitbucket: `getComments` (paginated), incl. resolved state + outdated verdict. ✅ `Client.getComments` follows `next` links; anchors carry path + old/new line; `resolved` from the resolution object; `AnchorState` honors Bitbucket's `inline.outdated`. `FakeHttpClient` gained a `responses` sequence for hermetic pagination tests.
- [x] Thread builder: flat comments → nested `Thread`s (by `parent.id`). ✅ `src/review/thread.zig` — resolves each comment to its ultimate root, buckets replies in creation order, promotes orphans, handles out-of-order input. Zero-copy over the comment slice.
- [x] ThreadPane: inline threads + PR-level comments; render ```suggestion``` blocks distinctly. ✅ woven in `buffer.buildWithComments` (PR-level section at top; inline threads under their anchored line; root/reply rows) and drawn in `render.zig` (`▸` root, `↳` reply, `±` suggestion with its own band). Multi-line bodies show the lead line + `…` (full markdown rendering is M11).
- [x] `resolved` state + reveal-resolved toggle (whole thread). ✅ M15 replaced the global `show_resolved` toggle with an in-place, per-Thread disclosure row that reveals the *whole* thread; status and keymap behavior are Session-scoped.
- [x] AnchorState display (current/moved/outdated from Bitbucket verdict); per-file Outdated grouping. ✅ outdated threads grouped in a per-file "Outdated (N)" section and **never hidden** (even when resolved). Outdated is derived from each comment's `links.code` revision vs the PR's current source/destination commits. The list endpoint omits `inline.outdated`, and line numbers do not determine it. See `src/bitbucket/client.zig`. Verified live on PR 42 (8 outdated roots). `moved` isn't produced remotely; local diff-walk ships in M14. M15 adds independent collapse/re-expand state for Outdated groups.
- [x] Tests: thread nesting, resolved toggle, outdated grouping. ✅ thread nesting/orphan/out-of-order (`thread.zig`), weaving + resolved toggle + outdated grouping (`buffer.zig`), headless comment/suggestion render (`render.zig`), paginated `getComments` (`client.zig`). Suite green 62/62.

## M4 — PR discovery & switching  ·  M  ·  ✅ done
- [x] Minimal read-only `GitClient`: current branch + tracking Remote (SSH/HTTPS + `url.insteadof`). ✅ `src/git/remote.zig` (pure, allocation-free URL→workspace/repo parser handling scp/ssh/https forms and longest-alias insteadof rewrites) + `src/git/client.zig` (`GitClient` seam; `ShellGitClient` shells out via `std.process.run` reading `git config --get-regexp url\..*\.insteadof`; `FakeGitClient` for tests). Detached HEAD / no origin / non-repo each map to a distinct `GitError`.
- [x] Bitbucket: list open PRs filtered by source branch. ✅ `Client.listPullRequests` follows `next` pagination, returns `[]PullRequestSummary`; optional `source_branch` filter via the `q` query language (`source.branch.name="…"`, percent-encoded). Verified live: paged through 71 open PRs of `sample`.
- [x] Startup resolution: arg → CWD auto-detect → picker; no-PR chooser; pre-filtered picker on multiple. ✅ `src/startup.zig` `resolve`: URL → explicit repo+id → auto-detect (repo from remote, adjacent PRs on the branch: 1 opens, >1 pre-filtered picker, 0 → all-open picker; empty repo → `empty`). Detached HEAD skips the branch filter.
- [x] PR Picker overlay (zf); URL parser; switch PRs with Epoch cancellation. ✅ `src/tui/picker.zig` (pure zf-ranked, navigable state machine), `src/bitbucket/url.zig` (web+API PR URL parser), and an async switch: `p` opens the picker, Enter bumps an Epoch and spawns a load worker (`std.Io.concurrent`) that builds the new `Session` off `page_allocator` and posts a `load_done` event; only the current epoch's result is applied (stale discarded). Futures are awaited before teardown.
- [x] Tests: remote URL parsing, branch detection (fake GitClient), resolution branches. ✅ remote parser (8), GitClient fakes (4), url parser (6), listPullRequests (4), resolution branches (7), picker (6), session loader over fake http (2), picker-overlay headless render (1). Suite green. `bbr detect [<repo>]` prints the resolution without the TUI (scriptable live check).

_Follow-through:_ SideBySide + folds shipped in M5, moved-anchor local diff-walk in M14, async Picker loading in M7, and Picker-open behavior resolved in M15. M24 replaced `startup.resolve` and the startup Pickers with Startup Detection and the Browser.

## M5 — Diff polish  ·  M  ·  ✅ done
- [x] Intra-line word-diff → emphasis `Segment`s; emphasized background. ✅ `src/diff/intraline.zig` (token-level LCS: word/whitespace/punct tokens, common tokens marked, the rest coalesced into emphasized runs; `similarity()` gates edit-vs-unrelated). Woven at buffer build: `computeEmphasis` pairs a removed run with the following added run by index and attaches segments when similar ≥ 0.5. `Row.line` is now a `LineRow` (line + emphasis); renderer draws the body as styled segments so only changed runs get the brighter `added_emphasis`/`removed_emphasis` band.
- [x] SideBySide layout projection over the same Buffer. ✅ `buildWithComments` branches on layout; the side-by-side path emits a `line_pair` row (context fills both sides, add/remove fills one, a modification aligns removed+added on one row carrying each side's emphasis). Inline threads woven once per underlying line. Renderer draws each pair into two 1-row child windows split by a divider (clips at the divider). `s` toggles layout live.
- [x] Scope: Changes with `Fold`s (expand without refetch); WholeFile scope. ✅ `computeFolds` collapses context runs longer than `2*margin + min_fold`, keeping a margin next to each change; a `fold` row shows the hidden count. Folds are keyed by their first line's pointer, so revealing one adds that id to an `expanded` set and rebuilds — the hidden lines are a model subslice, so expansion is free (no refetch). `f` toggles fold-vs-whole-file scope, enter expands the fold under the cursor; a PR switch clears the expanded set. Applies in both layouts.
- [x] Arena pool/ring for multi-file view. ✅ `src/tui/arena_ring.zig` — a fixed ring of N arenas; `next()` rotates + resets. The viewer uses a ring of 2 to double-buffer the row-buffer rebuild (the displayed buffer stays valid while the next builds), replacing the single reset-and-reuse arena.
- [x] Tests: intra-line segment cases; fold expansion; projection invariants. ✅ intraline (8: partition/emphasis/insertion/identical/disjoint/empty/similarity/indent), buffer emphasis + side-by-side pairing + fold/expand/whole-file/side-by-side-fold, renderer emphasis-band + side-by-side panes + fold-row, arena ring (3). Suite green 130/130.

_Follow-through:_ true **whole-file** scope shipped in M9. Fold re-collapse shipped in M15. M17 replaced index pairing with deterministic line-level SideBySide matching.

## M6 — Pending review: authoring & persistence  ·  M  ·  ✅ done
- [x] `PendingReviewStore` seam + in-memory fake + SQLite implementation (schema + migrations). ✅ `src/review/store.zig` (ptr+vtable seam mirroring `HttpClient`, `InMemoryStore` fake) + `src/persist/sqlite_store.zig` (vendored amalgamation, `vendors/sqlite`, compiled into the exe only so the pure module stays C-free — ADR-0006). One row per Draft keyed `(pr_id, local_id)`; `PRAGMA user_version` migrations.
- [x] Composer overlay; create `Draft` (top_level / inline / reply / suggestion), incl. reply-to-draft. ✅ `src/tui/composer.zig` (pure state machine); viewer keys `c` (top-level), `i` (inline on cursor line), `S` (suggestion), `r` (reply to the comment/draft under the cursor — records the parent for M10 ordering, co-locates via the parent's anchor). ^D submits, esc cancels.
- [x] `DraftState` + `CommentTarget` persistence; resume on launch; render drafts distinctly. ✅ all four DraftStates + parent + anchor (with authored-against commit, ADR-0005) round-trip through SQLite; `app.run` loads the PR's Drafts on entry and re-loads on each PR switch (PR-scoped review arena). Drafts weave into the buffer (anchored under their line, unanchored in a "Pending" section) and render in a distinct amber band (`✎`/`↳`/`±`).
- [x] Tests: store round-trip (fake + SQLite), draft graph construction. ✅ draft graph (add/topological-order/remove), fake + SQLite round-trip (fields/anchor/parent/state, replace, scoped remove, close-reopen durability), buffer draft weaving, headless composer + draft-row render, `commitDraft` round-trip. Suite green 155.

_Follow-through:_ `AnchorState.moved` via local diff-walk shipped in M14. Side-by-side draft weaving works (via `weaveInline`), including removed-only Anchors on the old side. Full editing and the external-editor handoff shipped in M16.

## M7 — Responsiveness (non-blocking loads)  ·  M  ·  ✅ done
- [x] Async picker open: `p` shows the picker overlay instantly in a loading state; the `listPullRequests` fetch runs off-thread and populates the rows when it returns. ✅ done via a sibling `picker_done` event with its own `picker_epoch` generation; `Picker.initLoading`/`populate` let the overlay exist with no items yet.
- [x] Boot the TUI immediately with a static "Loading PR #N…" view instead of blocking on `session.load` before `enterAltScreen`. ✅ the initial load now goes through the `spawnLoad` path; `run` holds `current: ?*Session` and dispatches loading-view vs. viewer per frame (`render.drawLoading`). `p` still opens the picker during the initial load.
- [x] Scope parallel Session fetches and keep them out of M7 until live measurement justifies them. ✅ This is a single-load latency optimization, not responsiveness: the whole load already runs off the UI thread. `std.http.Client` reuses one keep-alive connection sequentially, while true fan-out needs another connection/TLS handshake. The measurement/implementation gate is scheduled for M19.
- [x] Tests: async picker open (loading → populated over a fake) and boot loading-view render. ✅ M19 owns fan-out ordering/parity tests if its measurement gate selects parallel loading.

_Follow-up:_ the scoped Picker tick and single-glyph spinner shipped in M15 without changing the blocking `nextEvent` model.

## M8 — File view scope (single-file)  ·  S/M  ·  ✅ done
- [x] `only_file` scope in `BuildOptions`: project the Buffer to a single File's rows. ✅ `buffer.zig` `only_file: ?usize`; when set, only `diff.files[only_file]` is emitted (header, hunks, woven inline threads/drafts, outdated section) and the PR-level comment/pending sections plus other-file stranded drafts are suppressed (`draftInScope`). The Buffer supports whole-Diff scroll by default and a single-File isolate view.
- [x] Make the Sidebar a selector, not just a position indicator. ✅ `o` isolates the focused file (captures `fileIndexForRow(cursor)` into `isolate_file`); the sidebar highlight then tracks `isolate_file` directly. `o` again exits and lands the cursor back on that file's header (`fileHeaderRow`).
- [x] Jump-to-file motion: scroll the pane to a File's header within the all-files buffer. ✅ `[`/`]` jump the cursor to the prev/next `file_header` (`prevFileHeaderRow`/`nextFileHeaderRow` + `Nav.jumpTo`); in the isolate view they step which file is isolated instead. Both readings (jump vs. isolate) are offered.
- [x] Treat File Enrichment as Epoch-stamped work once focus has a real payload. ✅ M9 (blobs) and M13 (highlighting) implement the seam; M8 correctly keeps isolation as an in-memory projection.
- [x] Tests: `only_file` projection (one File's rows, nothing else) + isolate suppression of PR-level/other-file rows (`buffer.zig`), `Nav.jumpTo` (`nav.zig`), jump-to-file cursor math (`nextFileHeaderRow`/`prevFileHeaderRow`/`fileHeaderRow`, `app.zig`).

## M9 — True whole-file view (Bitbucket blobs)  ·  M  ·  ✅ done
Today's `WholeFile` scope shows every *fetched* diff line but not the unchanged regions **outside** the hunks — the diff endpoint only returns hunks + context. True whole-file needs the full file blob, which Bitbucket serves from a separate endpoint.
- [x] Bitbucket: fetch a file's blob at a commit. ✅ `Client.getFileBlob(repo, commit, path)` → `GET /repositories/{ws}/{repo}/src/{commit}/{path}`, raw text owned by the caller, same `classify`/`ApiError` mapping as `getDiff`. M17 shipped the opt-in live shape check; M9's hermetic contract is complete.
- [x] Populate blobs **lazily per file** on the Epoch-per-file seam anticipated by M8. ✅ `Session.blobs: []FileBlob` (side table, index-aligned with `diff.files`, empty at load — blobs can't live on the const `File` the parser yields). `app.ensureBlob` fetches the *focused* file's new-side blob on a worker thread when scope is whole-file, keyed by `(pr_id, file_idx)` so each file fetches at most once; the result posts a `blob_done` event and re-weaves. Stale results (superseded PR / filled slot) are discarded; in-flight fetches are awaited before teardown.
- [x] `buffer.zig`: true-whole-file splice. ✅ `BuildOptions.whole_file` + `blobs`; `spliceNewSide` fills the gaps before/between/after hunks with `.context` lines drawn from the blob, keyed off the authoritative hunk line numbers (ADR-0001); hunk lines are copied verbatim. No hunk headers/folds in this scope. `f` cycles Changes → fetched-whole → whole-file (per the chosen 3-state model); whole-file falls back to the fetched rendering when the blob isn't loaded or the file is removed.
- [x] Anchor safety: blob-sourced context lines get `Line.in_hunk = false` and `weaveInline` refuses to attach comments/drafts to them — only hunk lines anchor.
- [x] Tests: blob fetch + `ApiError` (fake http, `client.zig`); splice invariants (hunk lines preserved, gaps filled from the blob, `in_hunk` flags, fallback to per-hunk when no blob) + anchor-safety (`buffer.zig`); `Session.blobs` alloc (`session.zig`).

_Follow-through (M17):_ removed Files now use the old-side WholeFile splice, and the opt-in live checker validates both blob sides. WholeFile remains demand-loaded for the focused File, with one-successor remote prefetch after explicit forward File traversal.

## M10 — Pending review: submission & failures  ·  M  ·  ✅ done
- [x] `Submission`: topological order, temp-id → CommentId remap. ✅ `src/review/submission.zig` — a pure, clock-free state machine (`advance` returns the next action as data — post/wait/done/aborted — `report` feeds outcomes back). Reply parents remap to the parent's freshly-posted `CommentId` (or a `Parent.comment`'s existing id). The network is the new `CommentPoster` ptr+vtable seam (`Poster` in `src/bitbucket/poster.zig` implements it; `Client.createComment` POSTs).
- [x] Failure model: retry (network/429/5xx), abort-on-auth, mark-and-continue (validation). ✅ retryable → capped exponential backoff (`.wait` step; 429 honors an explicit `Retry-After` param); auth (401/403) → `aborted`, everything kept pending; validation (400/404/malformed) → item `failed`, its reply-descendants `skipped` (a missing parent id blocks them naturally). Retries exhaust into an item failure after `max_attempts`.
- [x] Duplicate guard (GET-and-dedupe on ambiguous failure). ✅ a transport failure is a distinct `ambiguous` outcome; the retry sets a `dedupe` flag and the worker `findExisting`s (GET-and-match on anchor + body) before re-POSTing.
- [x] Stale-anchor check: capture SourceCommit on load, re-check head before submit. ✅ the submit worker re-fetches the PR head and, if `headChanged` vs the loaded source commit, refuses the batch (`stale`) with a "reopen the PR" message. M16 owns the explicit UX decision about any submit-anyway path.
- [x] Per-item summary + selective retry of failed subtrees. ✅ each item's fate streams back (`submit_progress`, persisted as it lands — ADR-0007 crash-safety) and rolls up into a status-bar summary (`N posted · M failed · K skipped`); a clean batch deletes its published Drafts, a partial one keeps failures pending so `X` again is selective retry (posted Drafts skipped). M16 adds the richer per-item overlay.
- [x] Tests: submission ordering, remap, each failure class, dedupe. ✅ 15 engine tests (ordering, remap, abort, skip-descendants, backoff schedule + Retry-After, dedupe-on-ambiguous, retry exhaustion, selective retry, `headChanged`, driver-through-seam) + `createComment` URL/body/id/error tests + `Poster` posted/rejected/ambiguous mapping + dedupe hit/miss. Suite green.

_Follow-through (M16):_ async worker/event glue integration coverage and live `Retry-After` handling shipped in M16. Submission intentionally remains single-batch-at-a-time. Bitbucket exposes no idempotency key, so the duplicate guard remains best-effort (Anchor + exact body).

## M10b — Multi-line anchors, suggestion prefill & post-submit reconcile  ·  M  ·  ✅ done
- [x] Multi-line anchors: thread `start_from`/`start_to` through the `Anchor` model, the client (send null-omitted + parse back), the `Poster` dedupe, and the SQLite store (v2 migration). ✅ Field names/roles verified by live probes on PR 7 (`{start_to, to}` new-side, `{start_from, from}` old-side; start_* = range top).
- [x] Visual line selection: `Nav.mark` + `v` toggle and shift+arrow start/extend (one sticky model; plain motions extend, Esc clears); selection band tinted in the pane. ✅ shift+arrow is terminal-dependent so `v` is the robust primary — both drive the same state.
- [x] Selection → anchor mapping (`spanFromLines`, pure/tested): new-side range for additions+context, old-side for deletions, single line stays single-sided; refuse mixed sides / hunk gaps / file borders / a suggestion over removed lines. ✅ `i`/`S` act on the selection when active, else the cursor line.
- [x] Suggestion prefill: seed the composer with the anchored source lines so the reviewer edits real code in the fence (`Composer.seed`). ✅ plain comments stay empty.
- [x] Post-submit reconciliation: re-fetch the PR after a batch that posted anything, so published Comments reappear (ADR-0001); hide a posted/submitting Draft's row (the fetched Comment represents it) while keeping its pending descendants (ADR-0007 render-path dedup). ✅
- [x] Submit modal: float a "Submitting review — n/total" overlay over the viewer during a batch, then the loading frame covers the re-fetch. ✅ shared `centeredModal` helper extracted; picker/composer/submit all route through it.

_Follow-through (M16):_ the `$EDITOR` handoff, live old-side range probes, Bitbucket multi-line Suggestion UI documentation, and vaxis selection-input coverage shipped in M16.

## M11 — Keymap & motions  ·  S/M  ·  ✅ done
- [x] Full vim motion set + numeric Count register (`5j`, `zz`, …); arrows side by side. ✅ Added `ctrl-f`/`ctrl-b` (full page), `zz`/`zt`/`zb` (center / cursor-to-top / cursor-to-bottom scroll positioning), and `H`/`M`/`L` (cursor to viewport top/middle/bottom) as pure `Nav` methods; the existing `hjkl`/arrows/`ctrl-d`/`ctrl-u`/`gg`/`G`/Count/shift-select carry over. Skipped search/paragraph/operator-pending (no meaning in a diff viewer). `PageUp`/`PageDown` stay half-page (unchanged); `ctrl-f`/`ctrl-b` are the full-page keys.
- [x] Configurable `Keymap` seam. ✅ Vim-aligned: one `(chord)→Action` table (`src/tui/keymap.zig`) where motions and commands are both bindings, so dispatch and the help overlay read one source of truth. The Count and the multi-key **Leader** (`g`/`z`) stay in the engine (`Nav` + `Resolver`), not the table — matching how vim keeps that grammar above its mapping table. The 15-arm `key.matches` viewer chain became one `switch (Action)`; config-file overrides shipped in M12.
- [x] Keybinding-help Overlay (reads Keymap). ✅ `?` floats a centered "Keybindings" modal (`render.drawHelp`) built straight from `Keymap.default` — Motions in the left column, commands in the right, adjacent alternate bindings coalesced (`j ↓`), so it can't drift from the live table. Any key dismisses it (captures input while open); a `? help` hint sits in the status bar for discoverability.
- [x] **Multi-line comment/draft/suggestion body rendering.** ✅ Kept the one-Row-per-screen-line invariant (so `Nav`/scroll are untouched): a multi-line body emits one `CommentRow`/`DraftRow` per visual line, all sharing the owner pointer, `is_first` marking the header row (option A2). `r`/reply resolves from any line for free (every row carries the owner). Bodies render **verbatim**, fences and all (§Q5-A) — the `±` marker + suggestion band still signal a suggestion. Full body, **no cap** — the pane already scrolls. M15 owns Markdown styling and optional folding. Continuation rows hang-indent two columns; a single trailing newline is trimmed so it emits no blank row.

  _Follow-up (M15):_ Markdown rendering and bounded ReviewCard disclosure shipped in M15.

## M12 — Themes & config  ·  S  ·  ✅ done
- [x] Config file. ✅ Strict, allocation-light TOML subset at `$XDG_CONFIG_HOME/bbr/config.toml` (fallback `$HOME/.config/bbr/config.toml`); a missing file uses defaults, while malformed/unknown entries produce collected path + line/column diagnostics before the TUI starts.
- [x] Built-in Themes. ✅ Default `system` follows terminal colors; fixed plain light/dark, all four Catppuccin flavors, and light/dark Gruvbox and Solarized variants resolve inside the Theme module.
- [x] **Keymap overrides from config.** ✅ `[keymap]` maps one-to-eight chord sequences to Actions (or `none`), canonicalizes modifier aliases, preserves Count, rejects prefix conflicts, and materializes one Keymap shared by dispatch and the help Overlay.

## M13 — Syntax highlighting  ·  L  ·  ✅ done
- [x] `Highlighter` seam + `PlainHighlighter`. ✅ C-free ptr/vtable seam; ordered line-relative `Span`s and zero-copy `LineDecoration` live in the core module.
- [x] tree-sitter Zig bindings; decide built-in Grammar delivery. ✅ C runtime and copied, pinned Grammar sources compile into the executable; no submodules or build-time downloads (ADR-0009). Grammar selection remains private to the adapter so M17 can add `UserGrammar` installation without changing the public seam.
- [x] Grammars: tsx/jsx, css, go, bash, json, yaml + highlight queries. ✅ JavaScript/TypeScript/TSX, CSS, Go, Bash, JSON, and YAML are vendored with commits/checksums and fixture tests; unsupported Files stay plain.
- [x] Compose syntax foreground over diff background per cell; wire into `Theme`. ✅ Buffer constructs `LineDecoration`s from side-specific Spans + intra-line emphasis; Presentation maps Capture foregrounds while retaining diff/emphasis/cursor backgrounds.

_Delivery notes:_ focused Files enrich lazily off-thread in one old/new pipeline; partial side failures remain usable and report context in the status bar. `[highlight].max_file_bytes` defaults to 2 MiB per side (`0` = unlimited). M17 shipped BuiltInGrammar query predicates and the complete `UserGrammar` lifecycle.

## M14 — Local / offline review  ·  M/L  ·  ✅ done
- [x] Explicit `bbr local [base-ref] [source-ref]` entry with no credential requirement: SourceRef defaults to the current Worktree branch; BaseRef defaults to Git's locally recorded remote default and otherwise requires an argument.
- [x] Extend `GitClient` with diffing subset: worktree list, ref resolution, `diff` between refs, blob at ref.
- [x] `DiffSource` abstraction; local `git diff <base>..<branch>` → same Diff parser.
- [x] Local `CommentTarget` in SQLite (no submission path); Presentation enforces one target per PendingReview.
- [x] Durable ReviewRepository identity: stable store-assigned id with normalized Remote and common-Git-directory aliases; share no-remote linked Worktrees, but keep unverifiable separate no-remote clones distinct. Refuse alias conflicts rather than merging automatically. TempIds are reserved transactionally across processes.
- [x] Local anchor lifecycle via diff-walking (`git diff <anchor_commit> <ref>`); committed refs only. Resolve all persisted root Draft anchors to current/moved/outdated/unavailable while staging the candidate Session, before atomic publication; cache compatible transition Diffs and keep outdated/unavailable anchors visible from immutable snapshots.
- [x] Shared configurable `R` refresh Action: atomically reload the same PullRequest or re-resolve the same LocalReview's Refs. Remote-only Actions stay discoverable but grey in local help and report a status message when invoked.
- [x] Tests: shell worktree/ref/diff/blob acquisition, DiffSource parity, repository aliases and concurrent TempIds, local authoring/snapshots/action gating, and local anchor mapping/projection (current/moved/outdated/unavailable).

## M15 — Presentation & navigation polish  ·  M  ·  ✅ done
Finish the visible interaction details deferred by M3–M14 before expanding the product surface.
- [x] File-content cache configuration UX: `[files.cache]` exposes `enabled` and `max_bytes`, defaults to a 256 MiB inactive-content budget, treats zero as unlimited, excludes the focused File, and cleanly rejects the pre-release superseded key. User documentation distinguishes retention from `[highlight].max_file_bytes`; M17 rejected persistent disk caching because measured one-successor prefetch removes the demonstrated delay without storing reviewed source code.
- [x] Resolved threads: show a persistent collapsed disclosure indicator with the reply count, expanding the whole Thread on demand. Updated the Thread glossary and replaced global `show_resolved` visibility with Session-scoped disclosure state.
- [x] Make context Folds and per-file Outdated sections independently collapsible and re-collapsible. Expansion survives Buffer rebuilds and clears on Session replacement.
- [x] Layout polish: Frame-owned borders and joined section rules around Panes and restrained single-line framing for Overlays, styled via the active `Theme`.
- [x] Sidebar: right-align per-File Comment/Draft tallies and truncate long File names with a grapheme-safe ellipsis.
- [x] Keep the active File visible when navigating the Diff by scrolling the Sidebar and centering the active entry where possible.
- [x] Replace the flat Sidebar File list with a compacted, collapsible repository-path File Tree, preserving active-File state, tallies, and keyboard navigation.
- [x] Add fuzzy finding over Files changed by the current PullRequest, with selection moving focus to the chosen File.
- [x] Tune PullRequest Picker fuzzy matching to prefer title matches while retaining id matching.
- [x] Use `i` for inline, `I` for File-level, and `C` for Review-level Comment creation; the scope is explicit in the Composer.
- [x] Add default-on, configurable mouse support for Pane focus, vertical scrolling, File focus, Picker selection, and disclosure toggles with keyboard parity. Selection and less portable gestures remain keyboard-only.
- [x] Yank source text with `y`, including Count and Selection behavior, through libvaxis OSC 52. The adapter reports clipboard success or failure.
- [x] Render Comment/Draft Markdown through bounded ReviewCards with visible links, fence-aware Suggestions, and configurable in-place disclosure for long bodies.
- [x] Add scoped Picker tick events and a single-glyph loading spinner without idle polling or weakening the blocking event loop.
- [x] Keep Picker startup all-open, rank titles before ids, and expose the active query/filter with clear dismissal behavior.

M15 verification: integrated acceptance matrix complete; `zig build test --summary all` passed 552/552 tests. Direct terminal and tmux smoke evidence is recorded in `.scratch/m15-presentation-navigation-polish/issues/23-verify-the-integrated-m15-acceptance-matrix.md`; SSH PTY was unavailable because no local `sshd` was running.

## M16 — Review-item mutation & submission hardening  ·  M/L  ·  ✅ done
Complete the repair and mutation workflows around the client-side Pending Review. The detailed
acceptance criteria already live in `.scratch/review-item-mutation/issues/`.
- [x] Implement `.scratch/review-item-mutation/issues/01-edit-reanchor-delete-drafts.md`: edit Draft bodies without changing identity, re-anchor root Drafts, cascade deletion through Draft descendants, enforce active/recovered SubmissionRun immutability, and persist before publishing Presentation state.
- [x] Implement `.scratch/review-item-mutation/issues/02-edit-delete-owned-bitbucket-comments.md`: verify Bitbucket Cloud's authorship and mutation contract, expose edit/delete only for author-owned Comments, and reconcile after success.
- [x] Add an `$EDITOR` handoff for substantial or prefilled multi-line bodies: write a secure temporary file, suspend/restore the terminal safely, read the result through `Composer.seed`, and preserve cancel/error semantics. Keep the inline Composer for short edits.
- [x] Replace the status-bar-only Submission result with a per-item overlay showing posted/failed/skipped state, classified reason, reply dependency, and the selective-retry subtree.
- [x] Surface Bitbucket's `Retry-After` response header through `HttpClient`/`Poster`, and tune retry/backoff limits from observed rate-limit behavior while retaining the pure engine override tests.
- [x] Decide and document SourceCommit-change UX. Default to reload/re-anchor; add an explicit submit-anyway path only if its anchor and confirmation semantics can be made unambiguous.
- [x] Add deterministic integration coverage for the async Submission worker/event glue and vaxis selection input, including recovery and stale-epoch rejection.
- [x] Live-probe old-side multi-line Comment ranges and document the observed Bitbucket UI behavior for multi-line Suggestions; keep unsupported behavior out of the UI.

## M17 — Diff, blob & highlighting completeness  ·  M/L  ·  ✅ done
Close fidelity gaps in the shared remote/local rendering pipeline.
- [x] Detect binary Files from diff stubs and non-UTF-8 blobs, suppress text enrichment, and render a clear size/status placeholder. Treat terminal image protocols as a separately gated stretch, not baseline behavior.
- [x] Fetch the old-side blob for removed Files and splice a true whole-file deletion view. Add an opt-in live shape check for both old- and new-side Bitbucket blob endpoints; fixtures remain the hermetic test tier.
- [x] Replace index-based removed/added pairing in side-by-side change blocks with tested line-level matching so insertions do not misalign the rest of a block.
- [x] Add a user-toggleable DiffPane word-wrapping mode for long diff lines, defaulting to the current clipped presentation when disabled. Wrapped visual rows must preserve diff styling, side-by-side boundaries, cursor/selection navigation, and comment anchoring.
- [x] Decide whether Bitbucket `diffstat` adds metadata the parsed Diff cannot supply. Implement paginated `getDiffStat` only for a concrete consumer; otherwise record the M1 deferral as obsolete.
- [x] Evaluate focused-only whole-file fetching against sequential all-file review. Keep demand loading as the baseline, and add bounded prefetch only if measurements show it improves navigation without defeating the File cache budget.
- [x] Evaluate and implement the tree-sitter query predicates needed by the built-in queries, with fixtures proving captures are neither silently dropped nor incorrectly applied.
- [x] Deliver the `UserGrammar` workflow anticipated by ADR-0009: installation/update/removal, trust and ABI checks, query validation, ordered GrammarMatch configuration, and cache lifecycle without changing the `Highlighter` seam.
- [x] Decide whether a persistent disk cache earns its storage/invalidation complexity; document a no-go decision or introduce it behind the existing in-memory File cache policy.

M17 verification: all 27 tickets are resolved or done. `zig build test --summary all` passed 649/649 tests. Native macOS and Linux jobs passed on `x86_64` and `aarch64`, including RE2, dynamic UserGrammar loading, the CLI lifecycle, and the complete hermetic suite.

## M18 — Local-review expansion  ·  L  ·  needs M14
Address the workflows intentionally excluded from the committed-ref MVP.
- [ ] Review dirty index/worktree changes through the common Diff pipeline. Define a stable snapshot identity and fuzzy content-based Anchor projection before allowing locally authored Drafts on mutable lines.
- [ ] Add an explicit ReviewRepository relink/merge workflow for no-Remote clones and alias conflicts, with preview, conflict refusal, transactional migration, and rollback-safe tests.
- [ ] Design an explicit copy workflow from a LocalReview's Drafts to an AdjacentPullRequest's PendingReview. Never retarget or silently mix `CommentTarget`s; preview every Anchor translation and leave the source Review intact.
- [ ] Evaluate live synchronization between concurrent bbr processes. Keep explicit refresh as the documented baseline unless a watcher/notification design preserves atomic Session replacement.

## M19 — Operational hardening & product gates  ·  S/M  ·  ✅ done
Turn the remaining environment-dependent questions into measured decisions.
- [x] Require four stable native CI jobs on Zig 0.16.0. Keep live Bitbucket checks opt-in and Credential-gated.
- [x] Add a reproducible CalVer source identity and `bbr --version`.
- [x] Remove the exposed API token, rotate it, and document environment and macOS Keychain injection.
- [x] Keep `StdHttpClient` after direct connectivity passed. Reject unsafe proxy fallback and retain `HttpClient` as the replacement boundary.
- [x] Select two-request Candidate Session acquisition after both live cases passed the 30% latency gate without failures or 429 responses.
- [x] Add Reviewer Verdict Actions for Approved, Changes Requested, and No Verdict. Keep merge and decline out of M19.

M19 verification: the fan-out gate passed with 36% and 38% median reductions, two maximum
connections, no failures, and no 429 responses. Required CI remains Credential-free, and release
validation publishes no artifact. `zig build check-acquisition -- <repo> <id>...` measures the fan-out gate.
`.github/workflows/ci.yml` runs the required CI. `.github/workflows/release.yml` and
`tests/validate_release.sh` validate a release.

## M20 — Side-aware version inspection  ·  M  ·  ✅ done
Make old-versus-new File version choice explicit after M15 establishes the Presentation contract
and M17 closes the remaining old-side and side-by-side fidelity gaps.
- [x] Resolve `.scratch/side-version-navigation/issues/01-choose-old-new-side-inspection-and-yank.md`: decide how a reviewer switches between old and new versions for isolated viewing and clipboard operations, including Action grammar, visible side indication, Selection/Count behavior, unavailable sides, state lifetime, and keyboard/mouse parity.

M20 verification: PR #3 merged. `zig build test --summary all` passed 759/759 tests. Native
macOS and Linux jobs passed on `x86_64` and `aarch64`.

## M21 — Buffer & Review search  ·  M/L  ·  ✅ done
Find source and authored body text without leaving the review. Search the current DiffPane Buffer
first, then search complete changed Files and authored bodies across the current Review.
- [x] Add `/` search for the current Buffer. Open an inline query prompt, update matches as the reviewer types, highlight every occurrence, show the active/total match count, and use `n`/`N` to move forward/backward with wraparound. `esc` cancels without moving; accepting an empty query retains the previous query. Match semantic source and authored body text, not gutters, borders, or other generated presentation chrome.
- [x] Define and test predictable query semantics: Buffer Search uses literal smart-case matching; Review Search uses fuzzy ranking while preserving exact occurrence locations. Matching operates on Unicode text without allowing invalid/non-text File content to break the search.
- [x] Add a Review Search Overlay that searches both complete versions of every changed File and every authored Comment, Reply, and Draft body. Show one selectable result per Search Occurrence with its source or ReviewBody context; keep a larger preview of the selected occurrence with all query hits highlighted, comparable to a live-grep picker.
- [x] Stream Review Search results as File content becomes available without blocking input. Scope acquisition and result publication to the Session Epoch, cancel stale work on review replacement, bound concurrent File Enrichment, honor the File cache budget, and expose per-File loading/failure state without discarding usable results.
- [x] Selecting an occurrence closes the Overlay, focuses its File and selected side, switches to WholeFile scope when the line is outside a visible hunk, and positions the cursor on the exact occurrence. Returning to the Overlay preserves the query and selection while the Session remains current.
- [x] Support remote PullRequests and LocalReviews through their existing File Enrichment seams. Search both old and new File versions; when a version is absent, binary, invalid UTF-8, or unavailable, show that explicitly without discarding usable results.
- [x] Add pure matcher/ranker tests plus Presentation integration coverage for incremental input, match highlighting, `n`/`N`, streamed result ordering, preview selection, navigation into out-of-hunk content, partial failures, and stale-Epoch rejection.
- [x] Resolve [Buffer Search input stalls](.scratch/m21-buffer-review-search/issues/15-eliminate-remaining-buffer-search-input-stalls.md). Move Buffer construction and search projection to workers. Use indexed lookup for occurrence selection and navigation restoration. Record final latency evidence.

M21 verification: PR #4 merged. `zig build test --summary all` passed 829/829 tests during
implementation. Native macOS and Linux CI passed on `x86_64` and `aarch64` for the merged PR.

M21 input-latency verification: ticket 15 is resolved with every checklist item complete.
`zig build test --summary all` passed 949/949 tests after the implementation changes.
Workers now construct complete Presentation Frames before publication.
The [final latency evidence](.scratch/m21-buffer-review-search/final-latency-evidence.md)
records p95 opening `/` at 40.7 µs and completion admission at 12.2 µs on 4,096 changed Lines.
On 131,072 changed Lines, Query edits measure 28.0 µs p95 and resize dispatch measures 5.1 µs p95.
Complete admission still releases earlier allocations on the terminal thread.
The 1,024-File, 1,024-Draft fixture measures complete resize admission at 13.26 ms p95.
These measurements cover stage costs, not end-to-end input latency.

## M22 — Durable File read state  ·  M  ·  needs M15/M17
Make review progress visible in the File Tree and preserve it locally without allowing a changed
File to inherit an obsolete read decision.
- [x] Derive a deterministic File Review Fingerprint from the review-visible change: old/new path, change kind, side availability, and canonical old/new diff content (including the binary/removed-file representation completed by M17). The fingerprint must remain stable across an unchanged Session reload but change whenever what the reviewer must inspect changes; do not use the PullRequest SourceCommit alone, which would invalidate unrelated Files.
- [x] Add a reviewer-local File Read Receipt keyed by `ReviewIdentity` and canonical File path (new path when present, otherwise old path), carrying the File Review Fingerprint that was accepted. Persist receipts in SQLite through a narrow `FileReadStore` seam with an in-memory fake; add a forward `PRAGMA user_version` migration without coupling the state to PendingReview Draft rows.
- [x] Render every File without a matching receipt in bold in the File Tree. A File with a matching receipt renders at regular weight. Directory rows remain structural, but may summarize descendant progress without replacing the per-File distinction.
- [x] Add a configurable `toggle_file_read` Action, initially bound to `m`, for the focused File in either the Sidebar or DiffPane. Persist before publishing the regular-weight state; a failed write leaves the File bold and reports the error. Toggling a read File back to unread deletes its receipt so reviewers can correct accidental completion.
- [x] During Candidate Session preparation and explicit refresh, load receipts and compare them with the new File Review Fingerprints before atomic publication. A missing, mismatched, or unverifiable fingerprint is unread and therefore bold. Preparation only reads receipts and never deletes one. The next mark of a File replaces its stale receipt. A receipt-load failure must not block the Review—publish conservatively with Files unread and a visible warning.
- [x] Preserve matching read state across quit/reopen, PullRequest switching, Session replacement, and LocalReview Ref refresh. Keep receipts isolated by full ReviewIdentity so equal paths or PullRequestIds in different Reviews never share progress.
- [x] Add fingerprint fixtures and fake/SQLite round-trip tests, plus Presentation coverage for initial bold styling, successful and failed toggles, unchanged reload retention, selective invalidation when only one File changes, rename/removal/binary cases, storage failure fallback, and ReviewIdentity isolation.

## M23 — Comment thread and Markdown presentation fixes  ·  S  ·  needs M15
- [x] Indent each Reply one level deeper than its parent, including when the parent is a Reply. Add Presentation coverage for nested Replies.
- [x] Improve ReviewBody Markdown projection. Hide formatting characters, render italic text in turquoise, bold text in orange, and inline code in green. Add parser and Presentation coverage.
- [x] Convert Bitbucket-supported emoji shortcodes such as `:white_check_mark:` to their corresponding emoji characters. Preserve unknown shortcodes as authored text. Add parser and Presentation coverage.
- [x] Investigate Bitbucket's list formatting and match its supported ordered, unordered, and nested list behavior in ReviewBody. Add fixtures for the observed wire and presentation behavior.
- [x] Yank the raw authored Markdown from a Comment or Draft. Do not copy the projected ReviewBody text. Add clipboard integration coverage.

## M24 - Remote-first Repository and PullRequest Browser  ·  L  ·  needs M4/M15
Make `bbr` without arguments open a remote-first Browser for the configured Workspace. Keep direct
PullRequest locators as fast entry points. Keep `bbr local` explicit and outside the Browser.

The approved UX is one hierarchical Browser, comparable to a file manager. It shows Repositories
and their open PullRequests in one navigable structure instead of adding unrelated full-screen
choosers. Repository rows show Repository facts. PullRequest rows show review facts. This avoids
putting an author or approval state on a Repository, where those values have no clear meaning.

- [x] Specify the Browser projection and Interaction Contexts before implementation: Repository hierarchy, expanded Repository, focused PullRequest, loading, empty, partial-failure, and stale-result states. Define keyboard and mouse parity through Actions and add Browser terms to the Presentation glossary.
- [x] Add paginated Bitbucket acquisition for every Repository the Credential can access in the configured Workspace. Do not hide Repositories with no open PullRequests; allow a filter for them if the full list is noisy.
- [x] Add paginated open-PullRequest acquisition per expanded Repository. Load on demand, retain usable Repository results when one request fails, and bound request concurrency to respect rate limits.
- [x] Cache Repository and PullRequest summaries for fast Browser startup. Scope cached data to the Workspace, show it immediately, refresh it in the background, and remove entries that the refreshed result no longer permits or contains.
- [x] Define summary models that contain only Browser data. A Repository row shows name, slug, and Repository update time. Show its open-PullRequest count only after that Repository's PullRequests load; show an unknown state before then. A PullRequest row shows id, title, author, updated time, source and destination branches, approval count, and changes-requested count.
- [x] Sort Repositories by Repository update time and PullRequests by PullRequest update time by default. Provide stable name and id sorts without changing the selected item.
- [x] Selecting a PullRequest prepares and publishes the existing review Session. Returning to the Browser must not discard its expanded Repository, selection, scroll position, or loaded summaries.
- [x] Detect first, then open the Browser. Plain `bbr` enters the TUI at once and shows the Detecting Frame, where `q` quits. Exactly one AdjacentPullRequest opens its review Session. Two or more open the Browser with the Repository expanded and the highest PullRequestId focused. None, or a detached HEAD, opens the Browser with the Repository expanded and focused. A failed detection opens the plain Browser with no note. `bbr <repo-slug>` runs the same Startup Detection in the named Repository. The URL and the Repository plus PullRequestId paths stay unchanged.
- [x] Keep `bbr detect [<repo-slug>]`. It runs the same Startup Detection without the TUI and prints the outcome: the PullRequest that opens, or the Browser Start with its expanded Repository.
- [x] Scope Repository and PullRequest loads with request identities and reject stale completions. Keep the terminal responsive while pages load and while a review Session is prepared.
- [ ] Add deterministic Bitbucket pagination and Presentation tests for loading, expansion, selection, partial failures, stale completions, empty Workspaces, and return-state restoration. Add a live, credential-gated shape check for participant verdicts and Repository permissions. The hermetic tests and `bbr check-browser` shipped. The live run is ticket 07 of M24 and is still open.

Do not remove LocalReview as part of this milestone. After the Browser has real usage, record an ADR
that either keeps `bbr local` as an explicit secondary workflow or removes it with a migration plan
for persisted local Drafts. Cancel M18 if that ADR removes LocalReview.

## M25 - Browser navigation, finding, recents, and settings  ·  M/L  ·  needs M24
Make the Browser and review Session feel like levels of one application, not separate launch modes.

- [ ] Rework the Browser into a Repository view and a PullRequest view, with `/` filters and a PullRequest filter Overlay. See `.scratch/m25-browser-navigation-finding-recents-settings/issues/01-rework-the-browser-into-repository-and-pullrequest-views.md`.
- [ ] Define hierarchical back and quit Actions. From a review Session, back returns to its Repository's PullRequest list. From that list, back returns to the Repository list. A separate global quit Action exits bbr from any Interaction Context.
- [ ] Add direct Actions for the Repository list, the current Repository's PullRequest list, and the current review Session. Preserve each level's selection and scroll state when switching levels.
- [ ] Replace the current PullRequest Picker with a Browser-aware Picker available from the Repository list, a PullRequest list, and a review Session. Repository-scoped finding remains the required baseline.
- [ ] Measure cross-Repository PullRequest finding against live Workspace size, pagination cost, and rate limits. Add it only if bbr can search complete results without unbounded fan-out or misleading partial matches; otherwise keep Repository-scoped finding and show the scope in the Picker.
- [ ] Persist a bounded recent-history list of opened Repositories and PullRequests. Show recent items before remote acquisition completes, verify access before opening them, and remove entries that no longer resolve.
- [ ] Add a Settings Overlay only for settings that users need while bbr runs, such as Theme, Layout, Scope, mouse support, Browser sort, and Browser filter. Keep Credential management outside the TUI and show the config path and whether a restart is required.
- [ ] Extend the help Overlay so each Interaction Context shows its available Actions, including back, direct navigation, finding, settings, and global quit.
- [ ] Add Presentation integration coverage for every navigation path, state restoration, recent-item failures, Picker scope, settings persistence, and ActionAvailability.

## M26 - Credential login and logout  ·  S/M  ·  done  ·  needs M19
Replace shell setup as the normal remote-review login flow. Keep Credential management outside the
TUI and keep `bbr local` free of Credential reads.

The accepted storage format is TOML at `$XDG_DATA_HOME/bbr/auth.toml`, with
`$HOME/.local/share/bbr/auth.toml` as the fallback. The user confirmed TOML on 2026-10-14.
Keep the implemented named Profiles. The portable file baseline uses mode `0600`.
A native credential-store adapter is not part of this milestone.

Contract: [M26 Credential login and logout](.scratch/m26-credential-login-logout/SPEC.md).
The [decision map](.scratch/m26-credential-login-logout/map.md) records the accepted policies.
The Credential source decision overrides the original checklist requirement to reject partial environment sets.

- [x] Add `bbr auth login`, `bbr auth status`, and `bbr auth logout` under one `auth` command.
- [x] Read email, token, and Workspace interactively. Hide the token and restore terminal echo. Require `--stdin` for piped tokens, with `--email` and `--workspace`.
- [x] Prove the Authenticated Account and Workspace access before saving. Report classified failures without Credential data and preserve the prior Credential on failure.
- [x] Store named TOML Profiles atomically with mode `0600`. Create and repair only the auth directory to mode `0700`. Follow symlinks and reject unsafe targets.
- [x] Resolve environment overrides per field over the selected Profile. Treat empty values as missing. Complete environment Credentials bypass the file. Partial sets use file values for missing fields.
- [x] Make status validate live and report per-field sources, configured email, Workspace, and proven account UUID without the token.
- [x] Make logout remove the selected Profile or delete only `auth.toml` with `--all`. Succeed when absent and explain no token revocation or environment removal.
- [x] Keep Credential data out of diagnostics, logs, SQLite, config files, and snapshots. Redact upstream token and Authorization values where error text is reported.
- [x] Update README, the Bitbucket glossary, startup diagnostics, completions, and M19 token-rotation guidance. Cite token expiry and minimum API scopes.
- [x] Add hermetic checks for hidden input, strict stdin, TOML storage, environment overlays, permissions, unsafe targets, redaction, logout, and LocalReview isolation.

M26 completion evidence, 2026-10-16: ticket 13 records 1,113 passing tests and all three Python CLI harnesses.
PR #12 follow-up verification on native macOS `aarch64`, Zig 0.16.0:

- `zig fmt --check build.zig src tests` passed.
- `zig build` passed.
- `zig build test --summary all` passed all 22 steps and 1,116 tests, including all three Python CLI harnesses.
- `python3 tools/check_agent_docs.py` passed.

The follow-up adds checks for file symlink updates, strict stdin, and status failure classification.
The checks use no live Bitbucket Credential. Live checks remain optional and Credential-gated.

Research checked 2026-08-23: [OpenCode CLI auth](https://opencode.ai/docs/cli/#auth),
[OpenCode auth storage](https://github.com/anomalyco/opencode/blob/dev/packages/opencode/src/auth/index.ts),
[GitHub CLI login](https://cli.github.com/manual/gh_auth_login),
[GitHub CLI logout](https://cli.github.com/manual/gh_auth_logout), and
[Bitbucket Cloud authentication](https://developer.atlassian.com/cloud/bitbucket/rest/intro/#authentication).

## M27 - BuiltInGrammar expansion  ·  L  ·  needs M17
Highlight common languages without a UserGrammar. Add Zig, C, C++, C#, PHP, Python, Rust, Odin, Swift,
Kotlin, Java, Groovy, TOML, Dockerfile, Make, Ruby, HTML, XML, Markdown, and SQL as BuiltInGrammars
with the same hermetic delivery as the M13 Grammars (ADR-0009).

- [x] Vendor each Grammar from the upstream repository that nvim-treesitter pins, at a pinned commit under `vendors/tree-sitter/<name>`. Record the repository, commit, and checksums in `manifest.zig.zon`. Commit generated `parser.c` sources; a Grammar that needs generation is generated once during vendoring, never during the build.
- [x] Vendor the highlight and injection queries from nvim-treesitter at one pinned commit. Resolve `; inherits:` lines, and rewrite or remove Neovim-only predicates. A test fails on every unsupported predicate.
- [x] Add language injection to `TreeSitterHighlighter` for BuiltInGrammars: Markdown inline content and fenced code, HTML `<script>` and `<style>`, and PHP with embedded HTML. Injected Spans must stay ordered and line-relative, and the `Highlighter` seam must not change.
- [x] Check that every Grammar ABI is compatible with the vendored tree-sitter runtime.
- [x] Add GrammarMatch rules for each new Grammar, including exact filenames such as `Dockerfile`, `Makefile`, and `Gemfile`. Confirm that an active UserGrammar still takes precedence.
- [x] Map the new Captures to existing Theme Captures. Add no new Theme color unless a Capture has no reasonable existing match.
- [x] Add a Capture fixture test for each Grammar, injection fixtures, and GrammarMatch tests.
- [x] Record the binary size before and after. No Grammar is dropped for size.

_Deferred:_ the UserGrammar sandbox research (threat model, Wasm runtime, confined helper process, ADR) is deferred without a milestone. M17's native-code warning stays.

## M28 - Full-Review File cache evaluation  ·  M/L  ·  needs M17/M21  ·  ✅ done
Decide whether large Reviews need a full-Review File cache in memory or on disk. M17 keeps a
Session-only, byte-budgeted LRU for inactive File Enrichment. M21 can reacquire evicted content
while Review Search scans the complete Review. Keep that policy unless measured workflows justify
the memory, storage, and invalidation cost of a replacement.

- [x] Select several large real PullRequests with different File counts, total old/new content sizes, change shapes, and text/binary mixes. Record only metadata and measurements. Do not store source content in benchmark output.
- [x] Add an opt-in benchmark that measures the existing LRU during sequential review, non-sequential File navigation, first Review Search, query edits, Overlay reopen, Session replacement, and process restart. Record first-result and complete-result latency, refetch count, request count, failures, `429` responses, peak memory, retained memory, and cache hit rate.
- [ ] Compare the existing LRU with a full-Review in-memory cache. Measure representative and worst observed memory use. Define a hard bound and the behavior when one Review exceeds it. Not needed, because ADR-0016 records "no change" and decision 1 of the M28 brief skips the comparison. The footprint run measured the full-Review need of the largest PullRequest at 33.7 MiB.
- [ ] Compare both memory policies with a disk cache. Define source-code retention, file permissions, cleanup, size limits, ReviewIdentity and commit invalidation, atomic writes, corruption recovery, format migration, and behavior when the cache is unavailable. Not needed, because ADR-0016 records "no change" and decision 1 of the M28 brief skips the comparison.
- [x] Choose the smallest policy that removes measured user delay without unsafe or unbounded retention. The valid decision is a full-Review memory cache, an opt-in disk cache, a revised LRU, or no change. The decision is no change.
- [x] Record the decision and evidence in an ADR. If the decision changes the cache, implement the policy behind `[files.cache]` and add deterministic eviction, invalidation, corruption, failure, and Session Epoch tests. ADR-0016 records no change, so no policy work follows.

M28 verification: the operator replaced the full baseline with one S1 footprint run on 2026-11-02. A full Review of the largest PullRequest needs 13% of the 256 MiB budget, so the LRU never evicts a File of that Review. `.scratch/m28-full-review-file-cache-evaluation/` holds the evidence. `.scratch/peak-rss-of-a-large-review/` asks why the peak RSS was 816 MiB. M28 does not depend on the answer.

## M29 - Comment Overview  ·  M  ·  needs M15/M21
Add one place to inspect and navigate every authored item in the current Review with its scope
context. Keep M21 navigation to the existing DiffPane ReviewCard until this milestone ships.

- [x] Define the Comment Overview projection and interaction before implementation. Add the accepted term to the Presentation glossary.
- [x] List every Comment, Reply, and Draft. Include resolved, outdated, unavailable, and collapsed items without changing their saved disclosure state.
- [ ] Show nearby source Lines for an inline item, File context for a File-level item, and ReviewHeader context for a Review-level item. Do not invent source context for a Review-level item. Deferred by decision 8 of the [M29 brief](.scratch/m29-comment-overview/brief.md). A row shows only the scope, the author, and a one-line excerpt.
- [x] Navigate from an overview item to its ReviewCard in the DiffPane. Preserve the overview query, selection, and scroll position when the reviewer returns.
- [x] After the overview ships, route a Review Search result for a Review-level item through the overview when that route gives clearer context than the all-Files Buffer.
- [x] Add Presentation coverage for each CommentScope, nested Replies, Drafts, disclosures, stale Session work, navigation, and return-state restoration.

## M30 - Viewer scrollbars  ·  M  ·  needs M15
Show the visible range in both viewer Panes. Use a thin thumb without a full-height track,
as in Review Search. The [M30 brief](.scratch/m30-viewer-scrollbars/brief.md) records why M30
grew from S/M to M.

- [x] Add a scrollbar to the Sidebar File Tree. Size and place the thumb from the visible rows, total rows, and scroll offset. Hide it when every row fits.
- [x] Add a scrollbar to the DiffPane. Track its visual rows across layouts, wrapped lines, Folds, and isolated Files. Hide it when every row fits.
- [x] Add headless Presentation tests for thumb size and position at the top, middle, and bottom, plus resize and content changes.
- [x] Show Scroll Marks beside the DiffPane scroll bar for Buffer Search hits, Drafts, unresolved Threads, resolved Threads, and File headers.
- [x] Take a track press and a Scroll Drag on the File Tree, DiffPane, and Review Search Results list scroll bars. Keep the wheel as before.
- [x] Run the live outside check on PullRequest A ([ticket 07](.scratch/m30-viewer-scrollbars/issues/07-run-the-live-m30-outside-check.md)).
- [x] Decide on a separate mark column after the hands-on test ([ticket 08](.scratch/m30-viewer-scrollbars/issues/08-decide-on-a-separate-mark-column.md)).
- [x] Show the Scroll Marks in a separate mark column left of the DiffPane scroll bar ([ticket 15](.scratch/m30-viewer-scrollbars/issues/15-show-the-scroll-marks-in-a-separate-mark-column.md)).

## M31 - Product reference navigation and preview investigation  ·  S/M  ·  needs M23
Decide how reviewers can follow or preview product references in a ReviewBody, such as
`pull request #1541` or a Jira key. M23 keeps these references as authored text.

- [ ] Identify the reference forms Bitbucket Cloud supports in Comments. Record the Repository and integration context each form needs.
- [ ] Investigate destination resolution and preview data for PullRequest, issue, and Jira references. Identify available APIs and the behavior when context, access, or preview data is unavailable.
- [ ] Compare navigation to the destination with an in-place preview. Define the Actions, return behavior, loading state, and failure behavior for the selected approach.
- [ ] Review concrete examples with a human and record the decision before planning implementation.

## M32 - ReviewBody image rendering investigation  ·  S/M  ·  needs M23  ·  ✅ done
Decide whether bbr can show images from ReviewBody image references in the terminal.
M23 shows an image label, alternative text, and the authored destination.

- [x] Investigate terminal image protocols and text fallbacks across the supported terminals. Check compatibility with the existing terminal adapter.
- [x] Investigate image acquisition for absolute URLs, relative references, and Bitbucket attachments. Define the context each source needs and the behavior when acquisition fails.
- [x] Compare inline images with a separate image preview. Review sizing, aspect ratio, scrolling, Reply indentation, and ReviewCard disclosure with a human.
- [x] Evaluate acquisition latency, image decoding, memory limits, and cache lifetime. Record the selected behavior and evidence before planning implementation.

## M33 - BuiltInGrammar libraries on demand  ·  L  ·  needs M27
Make the bbr executable small again. M27 grew the ReleaseSafe executable from 13 MB to 57.5 MB,
and the parser tables of the BuiltInGrammars cause almost all of that growth. Each BuiltInGrammar
parser moves into a GrammarLibrary, a shared library that the build compresses and embeds in the
executable. On first use, bbr unpacks it into a per-user store, checks it against a SHA-256 pinned
in the executable, and loads it. bbr downloads nothing. The queries, GrammarMatch rules, and
Injection rules stay in the executable. The [M33 SPEC](.scratch/m33-builtin-grammar-libraries/SPEC.md)
holds the design, and the [M33 brief](.scratch/m33-builtin-grammar-libraries/brief.md) holds its history.

- [x] Grill the brief, then write the SPEC and the ADR that replaces the compiled-in parser delivery of ADR-0009 and ADR-0017.
- [x] Build each BuiltInGrammar parser as a GrammarLibrary, compress it, and embed it with its SHA-256 pin in the executable that the same build makes.
- [x] Unpack, verify, store, and load a GrammarLibrary on first use, off the input and paint path. Show plain text until the Spans arrive, then highlight the admitted File again in place.
- [x] Keep Injection for every BuiltInGrammar. An injected GrammarLibrary that is not ready leaves the host Spans and shows the injected region as plain text.
- [x] Add `bbr grammar status`. The existing UserGrammar verbs stay as they are.
- [x] Add hermetic tests for unpack, digest mismatch, the package folder, and concurrent first use. Measure the executable size, the first-use latency, and the steady-state Highlighting cost before and after.

### Closed historical deferrals

The following notes remain in M0–M14 as implementation history but require no post-M14 work:
M1 blob capture → M9; M2 background runtime/Epoch → M4; M3/M6 moved Anchors → M14;
M4/M7 async Picker loading → M7; M5 true whole-file scope → M9; M8 per-File Epoch work →
M9/M13 File Enrichment; M11 config loading → M12; M13 grammar delivery → ADR-0009.

---


## M34 - ReviewBody images  ·  M  ·  needs M32
[ADR-0015](docs/adr/0015-reviewbody-images-load-inline-with-a-clickable-link.md) holds the decision and the rules.
bbr shows each ReviewBody image inline in its ReviewCard, with the authored link as a clickable OSC 8 hyperlink.
The [M34 SPEC](.scratch/m34-reviewbody-images/SPEC.md) orders the work in six slices, and its tickets hold the acceptance criteria.

- [ ] Load each Bitbucket-hosted image under the Credential path rule and the redirect rule, with a loopback server test for the redirect transport. Add `[images] allow_external`, default off.
- [ ] Refuse a plain-proxy fallback for every Credential request. A fake proxy test that refuses `CONNECT` proves that the proxy never receives the origin `Authorization` header. The [Credential transport ticket](.scratch/credential-transport-hardening/issues/01-port-the-http-credential-fixes-to-main.md) made this fix for the API requests, so M34 reuses its guard.
- [ ] Reuse the transport guards of `StdHttpClient.send`, but add a redirect policy hook that decides each hop under the redirect rule, and a streaming body limit that stops a read at 10 MiB. `send` follows same-origin redirects itself and reads the whole body, so the image path cannot call it as it is.
- [ ] Send PNG as `f=100` bytes. Decode JPEG and GIF to RGBA, with fuzz tests and broken-file tests for each decoder.
- [ ] Show SVG with a rasterizer that loads no external reference, runs no script, and reads no system file. The user asked for it on 2026-12-23, and the rasterizer choice is open in the SPEC.
- [ ] Animate a GIF with kitty `a=f` and `a=a` where the terminal supports it. Check it with a fixture run in Ghostty, tmux with placeholders, and herdr. Else show the first frame.
- [ ] Place images directly in kitty-protocol terminals and herdr. In tmux, write Unicode placeholders only when `allow-passthrough` is on.
- [ ] Show the M23 text, a clickable link, and the state for every image, `open in browser` for a sign-in redirect. Hide a `{: ... }` attribute list after an image.
- [ ] Enforce the limits, the cache lifetime, and the free rules with tests.

## M35 - Diff image files  ·  M/L  ·  needs M34
Show the image of each image File that a PullRequest adds, changes, or deletes, instead of the binary File text.
The [M35 SPEC](.scratch/m35-diff-image-files/SPEC.md) holds the request, the proposed shape, and the open questions.
M35 reuses the M34 image path and the rules of ADR-0015.

- [ ] Decide the open questions in the SPEC: side by side or stacked at 80 columns, size diff or pixel diff, large files, and Git LFS pointers.
- [ ] Show PNG and JPEG images in the diff. A changed File shows the old and the new image side by side. An added File shows only the new image. A deleted File shows only the old image.
- [ ] Read the image bytes from git objects in a LocalReview and from the existing Bitbucket File source, with no new Credential use.
- [ ] Add WebP with a decoder, for example libwebp, in its own ticket.
- [ ] Add SVG with the rasterizer that M34 lands, in its own ticket.

## Sequencing at a glance

```
M0 ─ M1 ─ M2 ─┬─ M3 ─ M6 ─ M10    (authoring → submission)
              ├─ M4              (PR discovery)
              ├─ M5              (diff polish)
              ├─ M4 ─ M7         (responsiveness / non-blocking loads)
              ├─ M8 ─ M9         (file view scope → true whole-file via blobs)
              ├─ M11             (keymap)
              ├─ M12             (themes/config)
              ├─ M13             (highlighting)
              ├─ M15             (presentation & navigation polish)
              ├─ M6 ─ M10b ─ M16 (review-item mutation & submission hardening)
              ├─ M9 ─ M13 ─ M17  (diff, blob & highlighting completeness)
              ├─ M3 ─ M6 ─ M14 ─ M18 (local-review expansion)
              ├─ M14 ─ M19       (operational hardening & product gates)
              ├─ M15 ─ M17 ─ M20 ─ M21 (side-aware inspection → review search)
              ├─ M15 ─ M17 ─ M22 (durable File read state)
              ├─ M15 ─ M23 ─ M31 (comment presentation → product reference investigation)
              ├─ M15 ─ M23 ─ M32 (ReviewBody image rendering investigation)
              ├─ M4 ─ M15 ─ M24 ─ M25 (remote-first Browser and navigation)
              ├─ M19 ─ M26       (Credential login and logout)
              ├─ M13 ─ M17 ─ M27 (BuiltInGrammar expansion)
              ├─ M17 ─ M21 ─ M28 (full-Review File cache evaluation)
              ├─ M15 ─ M21 ─ M29 (Comment Overview)
              ├─ M15 ─ M30       (viewer scrollbars)
              ├─ M17 ─ M27 ─ M33 (BuiltInGrammar libraries on demand)
              └─ M23 ─ M32 ─ M34 (ReviewBody images) ─ M35 (diff image files)
```

**MVP line:** M0–M3 gives a usable read-only reviewer; M4 makes it ergonomic; M6+M10 make it
write-capable (the headline). M5/M7/M8/M9/M11/M12/M13 are parallelizable polish once M2 lands; M14 is the
largest standalone feature and depends only on read + authoring, not submission. M15–M35 gather
all still-actionable follow-ups recorded by the completed milestones, design open questions,
ADRs, domain docs, and the local issue tracker.
