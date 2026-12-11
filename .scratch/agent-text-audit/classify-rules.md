# Agent text audit: rules, standards, and agent docs

Scope: `CODING_STANDARDS.md`, `docs/rules/*.md` (46 of 63 sections spot-checked), `AGENTS.md`, `docs/agents/*.md`, `docs/code-navigation.md`, `src/tui/IMPLEMENTATION.md`, `src/bitbucket/IMPLEMENTATION.md`.
Method: grep of every named symbol, the failure message of each check in `tools/`, the `build.zig` messages, and `tests/cli_env.py`. `python3 tools/check_agent_docs.py` and `python3 tools/check_doc_symbols.py` pass today. Every undotted backticked name in these files exists in the code, except `review_selected` (intentionally absent) and the placeholder `XWithDiagnostics`.

Classes: RESTATES, ENFORCED, ENFORCEABLE (effort S/M/L), JUDGMENT, STALE.

## 1. CODING_STANDARDS.md

| file | section | claim | class | evidence / proposed check |
|---|---|---|---|---|
| CS | preamble | file holds rules no check enforces | RESTATES | AGENTS.md line 31 and rule-areas.md line 5 say the same. Cut to 1 line. |
| CS | preamble | each standard names why no check covers it | RESTATES | Format rule, also in rule-areas.md line 39. |
| CS | preamble | when a check can cover it, add check, delete standard | JUDGMENT | Keep. Concise. |
| CS | Boundary message never shows Reported | boundary mapping errors names error.Reported prong | ENFORCEABLE S | "No check" is only "not yet written". 30+ production `@errorName(err)` sites, mostly `std.debug.print` in `src/main.zig` with no Reported prong. Check: new `tools/check_error_names.py` ratchet, count production `@errorName(` per file vs a baseline, FIX "route through a message function that names error.Reported". Better M: one `errorText(err)` helper that maps Reported, and ban `@errorName(` elsewhere. |
| CS | Record outside a handler | record outside catch/errdefer not followed by plain error return | ENFORCEABLE M | Extend `recorded_returns` in `tools/check_diagnostics.py` from handler bodies to any block: a `.failure(`/`.record(`/`reportFailure(` statement followed in the same block by `return error.X` (X != Reported). Same per-file ratchet. The record detection already exists. |
| CS | Task argument holds no slot behind pointer | pointer to type holding pointer to Handle is unchecked | JUDGMENT | Reason is true: `@compileError` walk stops at pointers on purpose (PagedLists). Concise. |
| CS | Task argument | a task gets only its own slot and binds with withLeaf | RESTATES | Same sentence in diagnostics.md "A task gets its slot by pointer" line 143. Delete here. |
| CS | Fan-out moves slot to own parent | adopt into own parent, not another slot | JUDGMENT | All 10 production `.adopt(` calls use `self.diagnostic`/`req.diagnostic`/`bb.diagnostic`. A cheap S lint (receiver of `.adopt(` ends in `.diagnostic` or is `handle()`) would catch a stray slot, but value is low. |
| CS | Catch names error.Canceled | catch over Canceled set names error.Canceled | ENFORCEABLE S (partial) | Reason "line check cannot see an error set" is true in general, but the common violators are known calls. Check: production `catch` directly after `.sleep(` or `.await(` must be `catch \|x\| switch` whose prong text has `error.Canceled`. 8 production sites today (`src/tui/app.zig:261,1099`, `src/tui/file_enrichment.zig:49,64,276,322`, `src/bitbucket/client.zig:1037`, benchmark). Misses `try` through other functions. |
| CS | Catch names error.Canceled | std/Io.zig says ignoring Canceled is usually wrong | JUDGMENT | Non-obvious reason. Keep 1 sentence. |
| CS | Buffer builds in benchmarks set cell metrics | benchmark Buffer build sets cell_metrics | STALE + ENFORCEABLE S | Violated today: `src/benchmark/span_projection.zig:12`, `src/benchmark/buffer_projection.zig:12`, `src/benchmark/side_by_side_matching.zig:10` call `buildWithComments`/`build` with no `cell_metrics`, so they get `.bytes` (`src/tui/buffer.zig:254`). Check S: in `tools/check_benchmark_metrics.py`, each `build(` or `buildWithComments(` call under `src/benchmark*` must carry `.cell_metrics` in its options literal (`build(` always fails). Stronger M: drop the `= .bytes` default in `BuildOptions` so the compiler requires it, and fix test callers. |
| CS | Benchmark cell metrics | no file keeps its own copy of the vaxis adapter | ENFORCEABLE S | Ban `vaxis.gwidth` in `src/benchmark*`. Production `src/tui/app.zig:513-520,1600` and `view_paint.zig:101` call `vaxis.gwidth` directly, so a src/tui-wide ban needs a baseline. |
| CS | Fixed scroll bars in a layout tree | tree always declares scroll bars | ENFORCEABLE M | Typed API: make the scroll part a required (non-optional) field of the layout node that a Pane uses, or a comptime walk over each tree in `layouts.zig` asserting a `Scroll` node per scrollable Slot. Text says `layouts.Scroll` is already non-optional in existing trees. |
| CS | Fixed scroll bars | reason: bar that comes and goes moves a ring | JUDGMENT | Keep. |
| CS | Choose the origin of an action error | override only for work of another path | JUDGMENT | Keep. |
| CS | Choose the origin | name the reason in a comment at each override | STALE + ENFORCEABLE S | Violated today: `src/tui/presentation.zig:6865` (`discoverRecovery`), `:9117` and `:9135` (`queueMaintenanceFileEnrichment`) have no comment on the line before. Check: `tools/check_action_errors.py` requires a `//` line directly before each `withErrorOrigin(` in the Presentation body. Needs a comment-preserving read; `source_lines.zig_files` strips comments, so add a `comments=True` mode (S). |
| CS | Choose the origin | own ErrorOrigin instead of override, as `.draft` | JUDGMENT | Keep. |
| CS | Choose the origin | "No check" paragraph | RESTATES | Repeats what tui-state.md enforcement says the checker does. Cut to "no check knows the right path". |
| CS | Reserve storage in every rebuild | known-size list reserves first | JUDGMENT | Also stated in tui-state.md line 19. Duplicate; keep one copy (here, as the unchecked part). |
| CS | Index entries need a reader | index holds no entry without a named reader | JUDGMENT | Duplicates tui-state.md line 30-31. Keep only here. |
| CS | No change to a published Session | no `@constCast` or field reassignment on a Session | ENFORCEABLE S (partial) | Ratchet: production `@constCast(` whose operand text names `session`, `.diff`, `.threads`, or `mention_names` fails (tests already use `@constCast(session.diff.files)` only in test blocks, e.g. presentation.zig:21693). Field reassignment `session.diff =`/`.threads =` outside `session.zig` init: same check. Alias writes stay JUDGMENT. |
| CS | No change to a published Session | "No check" reason | RESTATES | Same text appears twice in tui-state.md "Published Session content" enforcement (line 144). Keep one copy. |
| CS | No scan of every row for one File | no while loop, helper call, or scan without fileIndexForRow | ENFORCEABLE M | `check_row_scans.py` sees only `fileIndexForRow` in a `for`. Extend to `while` loops over `rows.len` and to `for (...rows)` loops that compare a `.file`/`file_index` field. The cited `hasBodyOwner` (`src/tui/buffer.zig:1508`) is a scan of search candidates, not of rows: example is misleading (STALE-ish). |
| CS | Fixed help sections follow key handlers | handler change updates help.fixed_sections | ENFORCEABLE M | Test: for each `FixedSection` entry in `help.fixed_sections`, dispatch its key to its Overlay and expect a handled outcome. Catches a stale help line, not a new unlisted key. |
| CS | Presentation imports no vaxis and no Theme | presentation.zig imports neither | ENFORCEABLE S | "No check" reason argues against a transitive check only. A direct-import check catches the common violation: fail when `src/tui/presentation.zig` has `@import("vaxis")` or `@import("theme.zig")`. True today (imports at lines 4-24 have neither). 10 lines in a new or existing tools/ check. |
| CS | No full projection on a frequent path | no new production `projectRanges` caller | ENFORCEABLE S | Allowlist like `NEAREST` in `check_search_index.py`: production callers of `projectRanges(` today are `buildFallible`, `prepareBufferControlForFile`, `projectReviewRanges` (presentation.zig 25864, 27911, 28043) and `benchmarkBufferSearch`. New caller fails until it adds an entry with a reason. |
| CS | Destination fields belong to builds that open an occurrence | non-opening kind reads no destination field | ENFORCEABLE L | Typed API: move `destination_*` into the payload of the opening `Kind` arms (ticket 15). Section is a placeholder until then. |
| CS | Choose the rule for a new NEAREST entry | nearest only for user move or list selection | RESTATES | The `check_search_index.py` FIX message says exactly this. Delete; the check already demands a reason. |
| CS | No row number in state that outlives its Frame | no usize row field in long-lived state | STALE | Names "the old `VersionRestoration.visual_row`", but `VersionRestoration.visual_row: usize` still exists (`src/tui/presentation.zig:5888`) and is held in `Presentation.version_restoration` (6819) across builds. Either the standard is violated today or the example is wrong. |
| CS | No row number | Nav field type over lines follows rule too | ENFORCEABLE S | `check_navigation_fields.py` reads one line; switch it to `joined(...)` text from `source_lines` like other checks. Then delete the sentence. |
| CS | No row number | usize row field check | ENFORCEABLE M | Ratchet on `usize` fields whose name ends in `row` or `_row` outside Frame owners (`frame.Projection`, `Published`, `ReviewProjection`). Would flag `visual_row` above. |
| CS | A source scan starts without an allocation | start allocates nothing, stages no cache build | ENFORCEABLE S | Line check over bodies of `maybeQueueReviewSourceScan` and `ScanReviewSource.create`: fail on `allocator`, `.alloc(`, `.create(` (other than `ScanReviewSource.create`), `.dupe(`, `page_allocator`, `stageCacheBuild`, `queueCacheBuild`. True today (presentation.zig:9142-9160). |
| CS | Source scan | "No check" paragraph naming two tests | RESTATES | Repeats tui-state.md line 265. Keep one copy. |
| CS | Maintenance work keeps the shown message | definition, record once, show at event end | JUDGMENT | Core rule. ~400 B. Keep. |
| CS | Maintenance work | bullet list of sites and their MaintenanceStep | RESTATES | Doc comments on each `MaintenanceStep` tag (presentation.zig:4132-4147) name the same sites. Delete list, point to the enum. |
| CS | Maintenance work | "a new such site calls failMaintenance in its catch" | STALE | No production `catch` calls `failMaintenance`; every site goes through `settleMaintenance` (8874, 9203, 10664, 13075) or `showMaintenanceError` (10382, 10857). Reword to "passes its error union to `settleMaintenance`". |
| CS | Maintenance work | focus check stages/queues again, pumps acquisition | JUDGMENT | Behavior spec, ~1 KB. Duplicates tui-state.md lines 82-90 in part. Merge. |
| CS | Maintenance work | new site calling showError passes every check | ENFORCEABLE M | Check: functions that `ensureFocusedEnrichment` and `pumpReviewSearchAcquisition` call, listed in a table, may not call `showError(`/`showErrorFor(`. Or typed: maintenance helpers return `anyerror!void` consumed only by `settleMaintenance`. |
| CS | A dropped user input shows its failure | dropped retry records once, shows out_of_memory | JUDGMENT | Core rule. Keep ~300 B. |
| CS | Dropped input | list of callers of failDroppedInput | RESTATES | `grep failDroppedInput(` returns exactly the listed functions (replaceReviewSearchQuery, acceptBufferSearchScanned, failBufferSearchScan, acceptBufferDisclosure, retryContentBuild, retryViewBuild, dropEnrichments, republishPostedParent, acceptAcceptedDisclosure, retryAcceptedDisclosure, retryStaleBufferDisclosure, selectVersion). ~900 B. Delete. |
| CS | Dropped input | destinations record through reviewSearchAllocationFailed / failCardDestination | JUDGMENT | Non-obvious exception. Keep 2 sentences; drop the test-name sentence (test names say it). |
| CS | Make Line row identities through LineOwner.of | no literal `.{ .hunk_line = line }` | ENFORCEABLE S | Only production hit is `LineOwner.of` itself (`src/tui/frame.zig:149`). Check: production `.hunk_line =` outside `LineOwner.of` fails. |
| CS | LineOwner | no new `*const bbr.diff.Line` field outlives Frame | JUDGMENT | Reason given is valid. |
| CS | Only a source scan passes the queued cache update | queue order and far-over-budget limit | RESTATES | Same facts in tui-state.md "Coalesced Buffer builds" lines 310-321. Keep the unchecked sentence only ("another request that passes it can starve the update"). |
| CS | Surface that shows File content protects it | painter-read content holds the File | JUDGMENT | Keep. Concise. |
| CS | Every scan hold site asks needsScanHold | each hold site decides via needsScanHold | ENFORCEABLE S | Allowlist check like `NEAREST`: production callers of `enrichment.hold(` (presentation.zig 8896, 9058, 9171, 9458, 10456) each need an entry with a reason. Body text also duplicates tui-state.md lines 349-350 (RESTATES). |

## 2. docs/rules spot-check (46 sections)

Question per section: does the prose say more than the check's failure message plus the test names?

| file | section | claim | class | evidence / proposed check |
|---|---|---|---|---|
| diagnostics | CLI failure via cli_failure.fail | use cli_failure.fail; helper internals | ENFORCED | Message: "use bbr.cli_failure.fail to record the cause, print its message, ...". Helper internals (record first, stderr failure) restate `cli_failure.zig`. Cut to rule + enforcement pointer. |
| diagnostics | Record count ignores fallback/early return | negative fallback and early return don't count | RESTATES | Describes `recorded_returns` internals. Fold into "A failure has one record" or delete. |
| diagnostics | Task wrapper receiver | receiver must be diagnostics module, 4 forms | RESTATES | The 4 forms are the `WRAPPER` regex in `check_task_spawns.py`; FIX message names the wrappers. Keep only the shadowing note. |
| diagnostics | Merged record keeps boundary error | boundary_error and cause both kept | RESTATES | Test name says it. 1 line suffices. |
| diagnostics | Optional Git config lookup slot | own slot, fallback discards | JUDGMENT | Concise. |
| diagnostics | Evidence uses Context and Cause | no strings/pointers; Sink writes | ENFORCED | `assertSafe` compile errors + check message "use a diagnostic Handle ... not std.log". Prose adds Sink ownership only. |
| diagnostics | CLI error exit via exitFailure | exit through exitFailure | ENFORCED | Message "use exitFailure with the real cause and @src() before an error exit" equals prose. Delete body, keep heading + pointer. |
| diagnostics | SQLite result via native | result passes SqliteStore.native | ENFORCED | Message equals prose. |
| diagnostics | Recording function takes required Handle | no XWithDiagnostics | ENFORCED | Message "Give {base} a required diagnostics.Handle parameter, so no caller can drop it". Equals prose. |
| diagnostics | Catch captures and records | sanctioned drop form | ENFORCED | Ratchet fix message lists the same remedy. Zig example adds little. |
| diagnostics | A failure has one record | record once; use diagnostic.fail | ENFORCED | Ratchet fix message equals rule. Enforcement paragraph (~800 B) lists check internals: RESTATES. |
| diagnostics | Boundary records every error except Reported | boundary list; Reported dropped | JUDGMENT | Boundary list is useful. Third paragraph repeats CODING_STANDARDS maintenance/dropped-input sections: RESTATES. |
| diagnostics | Boundary | "SqliteStore.native returns an error union, so ... does not compile" | STALE | Return-type claim is the kind rule-areas.md line 32 calls no mechanism. Counted in `tools/compile_claim_baseline.txt` (diagnostics 1). Reword to name the behavior test. |
| diagnostics | out_of_memory message has a record | record before showing out_of_memory | ENFORCED | OOM_FIX message names all three helpers. Paragraphs 2-3 (site, wrapper, record, coverage definitions, ~1.8 KB) and Enforcement (~1.9 KB) describe the scanner: RESTATES. Keep the list of known blind spots (fix+new pair, non-wrapper call, same-name function) in 3 lines. |
| diagnostics | Failed Buffer build record from worker boundary | recordFailures writes the one record | JUDGMENT | Non-obvious ownership. Keep. Enforcement gap (drain not tested) is useful. |
| diagnostics | Client notes leaf evidence | clients return typed error, note evidence | JUDGMENT | Non-obvious. Keep. |
| diagnostics | Task gets slot by pointer | strip and compile error | JUDGMENT | Strip mechanics restate `diagnostics.zig` but explain why no check is needed. OK. |
| diagnostics | Bitbucket error notes fresh evidence | which phase to note | JUDGMENT | `.prepare`/`.validate` choice is not in message. Keep. |
| diagnostics | Error comparison uses switch | why `==` with anyerror is unsafe | ENFORCED | FIX message lacks the reason; keep the 1-sentence reason, drop the rest. |
| build | Core module without libc | macOS links libc implicitly | JUDGMENT | Non-obvious. Keep. |
| build | Release asset set | publish rules | RESTATES | Restates `tools/publish_release.py` and test names. |
| build | Latest release choice | --latest choice rules | RESTATES | Same. |
| build | Benchmark cell metrics | why `.bytes` misleads | ENFORCED | Message names replacement; prose adds the grapheme-cost reason. Keep reason. |
| build | Benchmark compilation in tests | addBenchmark adds compile step only | RESTATES | Restates `check_benchmark_builds.py` and its message. |
| build | Test file suffixes | suffix decides runner | RESTATES | `build.zig:506` failure message lists every suffix and `test_support_files`. Delete body. |
| build | Checker source lines | checkers read via zig_files | ENFORCED | `CheckersTest` fails; keep 1 line. |
| build | Code names in rule docs | backticked dotted names exist | ENFORCED | Enforcement (~1.1 KB) is a list of checker limits: RESTATES `check_doc_symbols.py`. ENFORCEABLE S: extend to undotted names (all but 2 resolve today). |
| build | Compile claims | mechanism must be named | ENFORCED | Meta rule; duplicates rule-areas.md line 32-33. Keep one copy. |
| build | Test names in Enforcement | quoted text is a test name | ENFORCED | Long limitation list (~900 B) restates checker. |
| build | CLI check environment | test-cli clears env | ENFORCED | `tests/cli_env.py:10` message says it. Prose adds "passes locally only when it passes in CI": JUDGMENT, 1 sentence. |
| cli | XDG reads | only xdg.zig reads XDG vars | ENFORCED | Message "reads X. Use xdg.Y from src/xdg.zig, which ignores an empty or relative base" equals prose. Delete body. |
| cli | Streaming writers | writerStreaming only | ENFORCED | Message carries the absolute-offset reason. Prose RESTATES. |
| cli | One stdout writer | only stdout.zig writes stdout | ENFORCED | Message covers. StdoutClosed handling in main is JUDGMENT; keep. |
| cli | One row per bbr api verb | verb rows, derived parts, skill commands | JUDGMENT | Paragraph 2 (~800 B) restates the test's parser: RESTATES. |
| cli | One row per verb | "each handler checks options before reading a file" | ENFORCEABLE M | Unchecked coding rule in an area doc; belongs in CODING_STANDARDS. Check: extend "every command in the bbr skill parses" test to run each verb with a bad option and a missing `--body-file`, expect the option error, not FileNotFound. |
| cli | Concurrency default in help | help states parser default | ENFORCED | Concise. |
| cli | Default Reviewers on write | read before POST/PUT | JUDGMENT | Concise. |
| paint | Selected Version marker columns | marker layout | RESTATES | Test names state the same. |
| paint | One Theme per ThemeId | comptime | ENFORCED | Concise. |
| paint | View trees and painter | only view_paint paints borders | ENFORCED | FIX message names `view_paint.paint` and `join`. |
| paint | Overlay borders | "view.Border has no corner field (compile error)" | STALE | Missing-field claim is not a mechanism by rule-areas.md line 32; counted in baseline (tui-paint 1). `Border` (`view.zig:77`) has only `stroke`. Reword. |
| paint | Compositions / Slot placement | one arm / one placement | ENFORCED | Concise. |
| paint | Status style / layout | statusStyle, statusHeight | JUDGMENT | Design spec. OK. |
| paint | ReviewCard Anchor Indicator, joins, Ancestry Band | glyph rules | JUDGMENT | Design spec tied to `M23 ancestry` tests. Keep. |
| state | Background work keeps unrelated action error | origin model | JUDGMENT | Body ~3.5 KB is the design; much duplicates CODING_STANDARDS maintenance sections. |
| state | Background work | Enforcement paragraph (~6 KB) | RESTATES | ~30 test names each followed by "fails when ..." that paraphrases the name; checker limits restate `check_action_errors.py`. Cut to checker name + "the `M21 kernel` and `Review recovery` tests in presentation.zig" + 3 blind spots. Largest single saving. |
| state | Buffer rebuild storage | reserve once, toOwnedSlice, KeyLists | JUDGMENT | Line 19 duplicates CS "Reserve storage". |
| state | List Overlay arm pointers / close before replacement / New List Overlay | comptime / exhaustive switch | ENFORCED | `closesOnReplacement` is exhaustive (`list_overlay.zig:553`). Concise. |
| state | Published Session content | Session immutable | ENFORCED | Enforcement names CODING_STANDARDS twice for the same gap (line 144). Remove one. |
| state | Questions about one File | use FileRow | ENFORCED | FIX message names `statusPlaceholders`, `fileHeaderRow`, `file_rows`. Prose adds ticket 26 cost: JUDGMENT, 1 line. |
| state | Help Overlay sections | helpSection exhaustive | ENFORCED | `keymap.zig:116` switch has no `else`. |
| state | Search occurrence index mapping | same vs nearest | ENFORCED | FIX message states both rules. |
| state | Navigation across Frames | NavigationAnchor not Nav | ENFORCED | FIX message says it. Also duplicated in `src/tui/IMPLEMENTATION.md` "Navigation Anchor". |
| state | Row identity across Buffer builds | LineOwner | STALE | "LineOwner type of RowOwner.line (compile error for a Line pointer)" is a type-only claim; baseline counts tui-state 2 (with DisclosureBuild "has no review_selected field (compile error)", line 242). |
| state | Coalesced Buffer builds | one queued build per kind; far-over-budget math | JUDGMENT | Budget math is non-obvious. Keep here, drop CS copy. |
| state | Review Search source scan failures | retry twice, then give up | JUDGMENT | ~2.6 KB body; enforcement test list ~1.8 KB is RESTATES. |
| state | Review Search scan hold | needsScanHold decides | JUDGMENT | See CS row: ENFORCEABLE allowlist. |

## 3. AGENTS.md

| file | section | claim | class | evidence / proposed check |
|---|---|---|---|---|
| AGENTS | Work | issues are Markdown under .scratch | JUDGMENT | Keep. |
| AGENTS | Work | external PRs not a triage surface | JUDGMENT | Keep. |
| AGENTS | Work | ticket states list | RESTATES | `TRIAGE` in `tools/check_agent_docs.py:12` and triage-labels.md. Keep the pointer, drop the list. |
| AGENTS | Work | read tools.md before denied MCP | JUDGMENT | Keep. |
| AGENTS | Domain | read GLOSSARY-MAP, code-navigation, ADRs | JUDGMENT | Keep. |
| AGENTS | Verify | `zig build test` runs unit, line checks, CLI | RESTATES | `build.zig`; code-navigation.md line 20 says it too. |
| AGENTS | Verify | zig fmt command | JUDGMENT | Keep (command is not discoverable otherwise). |
| AGENTS | Verify | run check_agent_docs after doc change | ENFORCEABLE S | Add the check to `zig build test` (CI already runs it per build-and-checks.md line 72); then delete the line. |
| AGENTS | Rules | one pointer per area with trigger | JUDGMENT | Keep. Size capped by `AGENTS_MD_CAP` (ENFORCED). |

## 4. docs/agents/*.md

| file | section | claim | class | evidence / proposed check |
|---|---|---|---|---|
| issue-tracker | Conventions | dir, PRD, issue file layout | JUDGMENT | Keep. |
| issue-tracker | Conventions | Status line; bold labels accepted | ENFORCED | `FIELD` regex accepts `**`. |
| issue-tracker | fetch ticket | Glob needs `hidden: true` for .scratch | JUDGMENT | Tool quirk, non-obvious. Keep. |
| issue-tracker | Wayfinding | Type values, status open/claimed/resolved | ENFORCED | `TYPES`, `STATUSES` in check_agent_docs.py. |
| issue-tracker | Wayfinding | Blocked by line; unblocked when resolved | ENFORCED | "missing Blocked by field or section", missing blocker, cycle checks. |
| issue-tracker | Implementation | steps 1-9 | JUDGMENT | Workflow. ~1 KB, concise enough. |
| issue-tracker | Implementation | claimed ticket has `Claimed by:` | ENFORCEABLE S | check_agent_docs: status `claimed` requires `Claimed by`; resolved forbids it. |
| issue-tracker | Implementation | resolved ticket has `## Completion` | ENFORCEABLE S | Same check, with a baseline of historical tickets (they use `## Answer`/`## Progress`). |
| issue-tracker | Implementation | new status changes use resolved, not done | ENFORCEABLE M | Needs git diff of status lines; or baseline file of existing `done`/`completed` tickets. |
| issue-tracker | Implementation | blockers same dir, acyclic | ENFORCED | check_agent_docs cycle and missing-blocker errors. |
| issue-tracker | Spec completion | spec status vs tickets | ENFORCED | "all implementation tickets resolved, but spec is still open" and reverse. |
| issue-tracker | Validate | what the check validates | RESTATES | Restates check. Cut to the command. |
| triage-labels | table | five roles map 1:1 to status | RESTATES | Identity mapping; `TRIAGE` set. Meaning column is JUDGMENT. Cut "Canonical role" column. |
| triage-labels | aliases | done/completed historical | RESTATES | Also in issue-tracker.md lines 67-68. Keep one copy. |
| rule-areas | Sort | ordered area list | JUDGMENT | Keep. Partly duplicates AGENTS.md pointer conditions. |
| rule-areas | Sort | AGENTS.md cap 5,000 bytes | ENFORCED | `AGENTS_MD_CAP`, message tells where to put the rule. |
| rule-areas | Write | section format, Enforcement last | ENFORCEABLE S | check_agent_docs: each `##` in docs/rules must end with a paragraph starting `Enforcement:`. |
| rule-areas | Write | compile claim names mechanism | ENFORCED | Also stated in build-and-checks.md "Compile claims". Keep one copy. |
| rule-areas | Write | leave out test names of single-rule test file | JUDGMENT | Widely ignored in tui-state.md (see §2). |
| domain | Layout | glossary map, IMPLEMENTATION files, ADRs | JUDGMENT | Partly duplicates AGENTS.md Domain. |
| domain | Before exploring | if file absent, proceed silently | JUDGMENT | Keep. |
| domain | glossary vocabulary / ADR conflicts | use terms, surface conflicts | JUDGMENT | Generic skill text; could cut to 2 lines. |
| tools | all | denied MCP servers; ask operator | JUDGMENT | Keep. Concise. |
| tools | config | OpenCode reloads config; `/reload` | JUDGMENT | Not repo-specific; delete candidate. |

## 5. docs/code-navigation.md

| file | section | claim | class | evidence / proposed check |
|---|---|---|---|---|
| code-nav | table | each row links an owner file | ENFORCED | check_agent_docs validates local Markdown links; all targets exist. |
| code-nav | table | ownership sentences (dispatch, resolve, etc.) | JUDGMENT | Useful map. Keep. |
| code-nav | Tests row | `zig build test` includes test-cli | RESTATES | Duplicates AGENTS.md Verify and build-and-checks.md suffixes. |
| code-nav | Seams | HttpClient, GitClient, PendingReviewStore, SubmissionLocks, Highlighter | JUDGMENT | Names verified to exist. "Another adapter requires a measured proxy need" is a decision; keep. |

## 6. src/tui/IMPLEMENTATION.md

| file | section | claim | class | evidence / proposed check |
|---|---|---|---|---|
| tui IMPL | entry points | owner per work area | JUDGMENT | Keep. |
| tui IMPL | entry points | tests enter build through main.zig imports | JUDGMENT | Verified `src/main.zig:1514` `_ = @import`. Keep. |
| tui IMPL | Navigation Anchor | whole section | RESTATES | Repeats tui-state.md "Navigation across Frames" and "Row identity across Buffer builds" nearly line for line. Replace with the existing last-line pointer. ~700 B. |
| tui IMPL | Acquisition concurrency | at most 2 requests; Comments wait for PR | JUDGMENT | Runtime facts; ENFORCEABLE M via a FakeHttpClient max-in-flight test if not already present. |
| tui IMPL | Acquisition | sequential getUser; labels kept | RESTATES | Same facts in bitbucket IMPLEMENTATION "Account mentions" lines 125-131. Keep one copy. |

## 7. src/bitbucket/IMPLEMENTATION.md

| file | section | claim | class | evidence / proposed check |
|---|---|---|---|---|
| bb IMPL | PullRequest states and q | state ignored with q; live evidence | JUDGMENT | External API fact. Keep. |
| bb IMPL | states and q | pullRequestListUrl puts states into q | RESTATES | Code at `client.zig:2630`. 1 line is fine. |
| bb IMPL | Partial responses | fields speedup and commit-PR need | JUDGMENT | Keep; timing lists could shrink to one number each. |
| bb IMPL | Partial responses | partialFields derives fields from page type | RESTATES | `client.zig:1792`. |
| bb IMPL | Page size | table of max pagelen | JUDGMENT | Evidence column is the value. Numbers match `max_pagelen` (`client.zig:2594`). |
| bb IMPL | Numbered pages | pager behavior | RESTATES | Lines 73-85 restate `listPagesConcurrent`/`FollowedPages`. Live comparison list is JUDGMENT. |
| bb IMPL | Outdated Comments | list omits inline.outdated; src..dst rule | JUDGMENT | Keep. |
| bb IMPL | Mixed-side ranges, Account mentions, Emoji metadata | API quirks | JUDGMENT | Keep. |

## Summary

Byte estimate per class (of about 143 KB in scope):

| class | bytes | main sources |
|---|---|---|
| RESTATES | ~40 KB | tui-state.md enforcement test lists (~10 KB), diagnostics.md OOM and record internals (~5 KB), build-and-checks checker limit lists (~4 KB), CS site and caller lists (~2.5 KB), duplicated sections across CS, tui-state, and tui IMPLEMENTATION (~5 KB) |
| ENFORCED | ~14 KB | rule bodies that equal a check message: XDG, stdout, exitFailure, SQLite native, WithDiagnostics, catch, test suffixes, tracker metadata |
| ENFORCEABLE | ~7 KB | 20 CS claims and 6 doc claims |
| JUDGMENT | ~80 KB | design specs in tui-paint and tui-state, Bitbucket API quirks, workflow docs |
| STALE | ~1.5 KB | 8 claims below |

STALE findings:
1. CS "Buffer builds in benchmarks set cell metrics": 3 benchmarks omit `cell_metrics` today.
2. CS "Choose the origin": 3 `withErrorOrigin` overrides have no reason comment.
3. CS "No row number": `VersionRestoration.visual_row: usize` is not "old"; it exists and outlives the Frame.
4. CS "Maintenance work": "calls failMaintenance in its catch" does not match code; all sites use `settleMaintenance`.
5. CS "No scan of every row": `hasBodyOwner` scans candidates, not rows.
6. Four compile claims without a mechanism (diagnostics SqliteStore.native, tui-paint Border, tui-state DisclosureBuild fields and LineOwner). The baseline tolerates them, but rule-areas.md says such claims are wrong.

Ranked ENFORCEABLE conversions (value / effort):
1. Benchmark `cell_metrics` required (S, lint in `check_benchmark_metrics.py`; or M, drop the default). Fixes 3 live violations.
2. `withErrorOrigin` reason comment (S, plus a comment-keeping mode in `source_lines.py`). Fixes 3 live violations.
3. Presentation direct-import ban on vaxis and theme.zig (S, ~10 lines). Deletes a whole CS section.
4. `enrichment.hold(` caller allowlist with reasons (S, copy of `NEAREST`). Deletes CS "Every scan hold site".
5. `projectRanges(` caller allowlist (S). Deletes CS "No full projection".
6. Source scan start body ban on allocation and staging tokens (S). Deletes most of CS "source scan" section.
7. `.hunk_line =` outside `LineOwner.of` (S).
8. `@errorName(` ratchet for the Reported prong (S ratchet, M helper).
9. `sleep`/`await` catch must name `error.Canceled` (S).
10. Production `@constCast` on Session fields (S ratchet).
11. `check_navigation_fields.py` on joined text (S), then a `*_row: usize` ratchet (M) that would flag `VersionRestoration.visual_row`.
12. Tracker: `claimed` needs `Claimed by`; area sections end with `Enforcement:` (S each).
13. Record-outside-handler extension of `recorded_returns` (M).

Biggest pure deletion: the tui-state.md "Background work" Enforcement paragraph (~6 KB) and the CS caller and site lists (~2.5 KB), which grep or enum doc comments reproduce.
