# 05: Re-highlight an admitted File when its GrammarLibrary becomes ready

Status: resolved
Blocked by: 04
Spec: [M33 SPEC](../SPEC.md)

## What to build

A reviewer opens a File whose GrammarLibrary is not ready.
The File shows plain text at once.
When the GrammarLibrary becomes ready, the same File gets its Spans in place.
There is no refetch, no `pending` state, and no Refresh.
This is option A of [ticket 01](01-decide-how-a-ready-grammarlibrary-reaches-an-admitted-file.md).
Follow the SPEC section "File side state for re-highlight".

- Add `authored` and `awaiting` to `OwnedSide`, `rehighlighting` to `StoredFile`, and `ready_grammars` to `Storage`.
  `Storage.init` takes the ready set as a parameter. A `linked` build passes the full set.
- After each admission, Presentation queues the File when `enrichmentNeed` returns `rehighlight`. This covers a readiness event that arrives between the highlight and the admission.
- Replace `Storage.needsEnrichment` with `Storage.enrichmentNeed`, which returns `EnrichmentNeed`.
  Migrate every caller in `src/tui/presentation.zig` in the same change and delete `needsEnrichment`.
  The callers are the focus queue, the speculative queue, the Review Search acquisition and its `done` check, and the version select.
- Add the re-highlight request kind. Its task copies `authored` into a new `OwnedSide`, highlights it, and sanitizes it as `enrichSide` does.
- Send the re-highlight result through the Frame job:
  - `admissible` gets a re-highlight branch that finds a stale entry.
  - A Frame job with a stale re-highlight entry is dropped with no message, and Presentation requests a new Frame.
    `refuseEnrichments` is not called.
  - `Storage.stageRehighlight` swaps the side pointers, calls `destroy` on the old sides, updates `known_bytes`, bumps the revision, and calls `stageCacheEnforcement`.
    It does not use `retired`.
- Reset `rehighlighting` on each outcome: admitted, dropped, canceled, discarded by `discardQueuedSearchEnrichments` or `pauseQueuedSpeculativeEnrichment`, failed, and `OutOfMemory`.
- Add the `grammar_library` readiness event to `AppEvent`. The loader posts it through a callback that the TUI installs.
  - On `ready`, Presentation adds the Grammar to `ready_grammars`, runs the focus queue and the speculative queue, and clears the Review Search `acquired` mark of each File that now needs a re-highlight.
  - On `failed`, Presentation shows one status message per Grammar, as the SPEC section "Readiness event" says.
    For `store_noexec`, the message names the store folder. For `no_store`, it says that neither `XDG_CACHE_HOME` nor `HOME` is set.
    The message names the reason of each step that ran: the store, the Memory load, and the temp store, with the details of `Failure.foreign`.
    It makes no request of its own. The next highlight that needs the Grammar starts the next attempt.
- Code highlighting blocks in `src/tui/code_highlighting.zig` keep the `awaiting` set of their result.
  On `ready`, a ready block whose `awaiting` meets the ready set goes back to the state that queues its Highlighting.

## Check

- `zig build test` passes. Check the exit code.
- Tests use a fake Highlighter whose result sets `awaiting`. They need no GrammarLibrary:
  - A focused File admitted with `awaiting` gets new Spans after the readiness event. Its side never shows `pending`.
  - A Read Lease taken before the re-highlight still reads the old Spans and the old blob after it.
  - A Markdown host File gets the Spans of an injected Grammar after the event for that Grammar.
  - An eviction or a Refresh during a re-highlight drops the Frame job. No `.action_refused` appears, and the next Frame shows the current Storage.
  - Two readiness events for the same File queue one re-highlight, not two.
  - A canceled or failed re-highlight clears `rehighlighting`, and a later event queues the File again.
  - A File whose `awaiting` holds only Grammars that are not ready is not queued.
  - A Session made after the readiness event re-highlights a File whose result awaited that Grammar.
  - Open Review Search finishes only after the awaiting Files have their re-highlight.
  - A code block with an awaited Grammar gets Spans after the event.
  - Ten `failed` events for one Grammar with the same `Failure` show one status message. A new `Failure` shows a second one.
  - A `failed` event queues no re-highlight.
  - A readiness event that arrives before the admission of a File that awaits that Grammar still re-highlights the File after the admission.
- `tools/check_guard_mutations.py` gets an entry for the stale check in `admissible`. The entry fails when the check is removed.
- In an `embedded` build, set `XDG_CACHE_HOME` to an empty folder and open a C++ File in the TUI.
  See plain text turn into Spans. Use the `verify-bbr` control skill and record the terminal evidence.

## Comments

Measurements of the re-highlight, 2026-12-14, on the host of [measurements.md](../measurements.md) (Apple M5 Pro, 18 cores, macOS 27.2.1, Zig 0.16.0), commit `821d4860`.
The builds are ReleaseSafe with the defaults of PR #81: the baseline CPU and a stripped bbr executable.
The 1-minute load average was between 2.0 and 4.2 from other agents. The three sides alternated, so all sides saw the same noise.

Method:

- A temporary patch wrote awake-clock timestamps (`CLOCK_UPTIME_RAW`) to a file that an environment variable names. The patch is not committed.
  The probe points are: the `exec` of bbr, each painted frame and whether it shows the review, the start and the end of the Enrichment worker and of the re-highlight worker of the File, the admission of the first result and of the re-highlight, the preparation of the `cpp` package, and the loader steps.
  Probes time the paint of the frame itself. A tmux watcher polls only about every 20 ms.
- The TUI ran in a private tmux terminal of 140 by 44 with `env -i` and the `verify-bbr` fixture with `BBR_VERIFY_CPP=1`. `main.cpp` is the focused File at start.
- Small is the 3-line `main.cpp` of `verify-bbr`. Large is `vendors/re2/re2/parse.cc` (2,529 lines, 78,578 bytes), copied in as `main.cpp`.
- The sides are cold (an empty `XDG_CACHE_HOME` for each run), warm (a store that an earlier process filled), and `linked`. The cycle cold, warm, `linked` ran 7 times for each fixture, after one unreported run of each executable.
- Checks of every run, all passed: 42 of 42 runs painted the target frame. 28 of 28 embedded runs admitted exactly one re-highlight of `main.cpp`, and their loader finished with `cpp ready`.
  After each of the 14 cold runs, the store held `bbr-grammar-cpp-23c2748b50446a12.dylib` (5,768,488 bytes).
  The final screen lines of `main.cpp` of each embedded run were byte-equal, with their ANSI colors, to those of every `linked` run.

Time from `exec` (median, range, 7 samples each):

| Fixture | Side | First review frame (plain text) | Frame with Spans | Plain to Spans |
| --- | --- | --- | --- | --- |
| Small | Cold | 143.1 ms, 138.0 to 169.9 | 351.4 ms, 343.1 to 382.8 | 209.7 ms, 199.8 to 215.4 |
| Small | Warm | 140.3 ms, 139.2 to 149.4 | 271.0 ms, 268.7 to 284.3 | 130.1 ms, 129.2 to 136.3 |
| Small | `linked` | 140.9 ms, 136.4 to 145.1 | 229.7 ms, 223.2 to 232.7 | 87.6 ms, 86.3 to 90.1 |
| Large | Cold | 156.3 ms, 148.8 to 167.3 | 391.2 ms, 380.8 to 405.3 | 238.0 ms, 221.7 to 242.7 |
| Large | Warm | 154.7 ms, 149.7 to 172.0 | 318.9 ms, 312.5 to 335.5 | 164.4 ms, 162.8 to 167.3 |
| Large | `linked` | 160.2 ms, 145.9 to 165.1 | 283.0 ms, 265.9 to 286.8 | 119.2 ms, 118.1 to 126.6 |

- An embedded build waits longer for Spans than `linked`: 122 ms cold and 41 ms warm for the small File, 108 ms cold and 36 ms warm for the large File. The ranges of the sides do not overlap.
- The re-highlight adds almost no delay of its own. From `finish` to the start of the re-highlight takes 0.0 to 0.7 ms. From the end of the re-highlight to the frame takes 0.3 ms for the small File and 13.5 ms for the large File.
- The first review frame comes at about 140 to 160 ms in all three builds. This change does not affect it.

Worker cost and loader steps (median, range, 7 samples each):

| Step | Small, cold | Large, cold | Large, warm | Large, `linked` |
| --- | --- | --- | --- | --- |
| First Enrichment of `main.cpp` | 9.9 ms, 9.7 to 13.3 | 11.4 ms, 10.1 to 13.8 | 11.7 ms, 9.9 to 14.4 | 106.9 ms, 105.7 to 112.7 |
| Re-highlight of `main.cpp` | 85.1 ms, 84.4 to 87.6 | 101.8 ms, 99.4 to 103.7 | 97.6 ms, 96.5 to 98.8 | none |
| Preparation of the `cpp` package, inside the line above | 85.0 ms, 84.2 to 87.4 | 84.8 ms, 82.3 to 86.5 | 80.5 ms, 79.6 to 81.9 | 79.6 ms, 78.2 to 82.4 |
| GrammarLibrary request to `finish` | 113.9 ms, 106.8 to 119.0 | 112.3 ms, 100.2 to 117.7 | 43.2 ms, 39.2 to 45.8 | none |
| Unpack: decode, write, rename, age rule | 33.2 ms, 33.0 to 36.1 | 33.2 ms, 33.0 to 34.4 | none | none |
| Pin check before `dlopen` | 2.5 ms | 2.6 ms | 2.5 ms | none |
| `dlopen`, symbol lookup, call | 75.1 ms, 70.0 to 83.1 | 75.9 ms, 63.2 to 81.6 | 40.7 ms, 36.6 to 43.3 | none |

- The re-highlight does no more work than `linked`. In `linked`, the first Enrichment prepares and highlights (106.9 ms). In `embedded`, the first Enrichment plus the re-highlight take 11.7 + 97.6 = 109.3 ms.
- The re-highlight of the large File is 26% of the cold wait from `exec` to Spans and 31% of the warm wait.
- Highlighting the 2,529 lines takes about 17 ms. This is an inference: re-highlight minus preparation.

What limits the wait:

- Cold: the GrammarLibrary load, about 113 ms, then the preparation of the package, about 85 ms. The load is the unpack (33 ms) and the first `dlopen` of a new file (75 ms).
  In a separate check, the first `ctypes.CDLL` of a new copy of the store file took 84.8 ms, and the next two took 0.25 and 0.26 ms. That macOS checks the code signature of a new file is an inference. I did not profile the kernel.
- Warm: `dlopen` takes about 38 ms, but an old store file opens in 0.3 ms. The cause is the modification time that the loader sets before the open (`openChecked(.touch)`, OCR round 1 of ticket 04).
  In a Python check, after a `touch` and a pause of 3 s, `dlopen` took 44.6 to 52.2 ms (4 samples). Without the `touch`, it took 0.32 to 0.58 ms (3 samples).
  A/B in the TUI, small File, 7 alternated runs per side: a temporary build that did not touch the store file took `dlopen` from 38.5 ms (35.5 to 40.6) to 0.3 ms, and the time to Spans from 280.1 ms (276.1 to 288.7) to 236.9 ms (230.9 to 252.9).
  So the touch costs about 37 to 43 ms of each warm start, nearly all of the warm difference from `linked`. See the operator question in the Completion notes.
- Both: the preparation of the `cpp` package, 80 to 85 ms. `linked` pays it too, inside its first Enrichment.

Not measured: other Grammars, Markdown Injections, code blocks, Review Search, Linux, a cold page cache, and the paint latency of tmux.
A guess for the 5.4 ms warm value of ticket 04: macOS does not check every touched file again. In the Python check, touches with no pause gave fast opens.

OCR round 1, 2026-12-14, on `be58af6b..821d4860`:

- Fixed, high: a re-highlighted code block whose old and new results together passed the budget freed its earlier result twice. `admit` now subtracts the earlier result before the budget loop. Guard `m33-rehighlight-code-budget`.
- Fixed: a code block that ran during the readiness event kept plain text. Guard `m33-rehighlight-code-schedule-retry`, after the round 3 change below.
- Fixed: an eviction dropped the `rehighlighting` mark, so the stale end of an old request ended a newer one, and one event gave two re-highlights. The eviction now keeps the mark. Guard `m33-rehighlight-eviction-keeps-request`.
- Fixed: a GrammarLibrary failure message hid the shutdown and Submission status. Guard `m33-failure-message-below-shutdown`.

OCR round 2, 2026-12-14, on `be58af6b..21614b71`:

- Fixed: a version switch queued a due re-highlight as its own work, so an out-of-memory error of that queue failed the switch. `versionNeedsEnrichment` now returns false for `rehighlight`, and the focus check queues it. No test, because only an out-of-memory error of one queue shows it.
- Fixed: a code block whose re-highlight admission ran out of memory stayed `failed` with its earlier result.

OCR round 3, 2026-12-14, on `be58af6b..e9c29a9b`:

- Fixed, medium: after the round 2 fix, only the event of another Grammar retried that block. Now each schedule pass of the code Highlighting sends a block whose result awaits a ready Grammar back to `pending`, and every attempt that gives no new result leaves a block with an earlier result `ready` (`BlockState.endAttempt`). Guards `m33-rehighlight-code-end-attempt` and `m33-rehighlight-code-schedule-retry`. The SPEC says so.
- Fixed: the failure message hid Submission results and the recovery prompt. It now comes after them. Guard `m33-failure-message-below-results`.

## Completion notes

2026-12-14, branch `m33-builtin-grammar-libraries`, commits `be58af6b` to `f49fa858` and the commit of these notes.

### Data shapes

- `src/highlight/grammar_libraries.zig`: `FailureStep`, `Detail` (200 bytes, cut on a UTF-8 boundary), `Failure.detail`, and `Failure.eql`. `readySet()`, and `MessageFolders` with `writeFailureMessage`. The `.failed` arm of the internal `Step` carries the reason and the `Detail`.
- `src/tui/file_enrichment.zig`: `OwnedSide.authored` and `OwnedSide.awaiting`, `StoredFile.rehighlighting`, `Storage.ready_grammars`, `Storage.init(allocator, diff_files, ready)`, `EnrichmentNeed` and `Storage.enrichmentNeed` (`needsEnrichment` is deleted), `RehighlightSource`, `ReplacedSides`, `Result.rehighlight`, `error.Stale` in `checkAdmission`, `startRehighlight`, `endRehighlight`, and `stageRehighlight`.
- `src/tui/presentation.zig`: the input `.grammar_library = GrammarLibraryEvent{ grammar, outcome }`, `Boot.ready_grammars` (default full, for `linked`), `EnrichFile.rehighlight`, `Admission = enum { admit, refuse, stale }`, and `executeRehighlight`. Presentation keeps the last shown `Failure` of each Grammar and the filtered message text.
- `src/tui/app.zig`: `GrammarMailbox` (the newest Outcome per Grammar), the payload-free `AppEvent.grammar_libraries` wakeup, `nextEvent` (drains the mailbox each time it takes an event), and `connectGrammarLibraries` (listener first, then the ready set). `RunCtx.grammar_libraries`.
- `src/tui/code_highlighting.zig`: `Result.awaiting`, `Storage.rehighlight(ready)`, and `BlockState.endAttempt`.

### Change

- A File admitted with `awaiting` that meets the ready set gets one re-highlight request. The request retains the stored sides, the worker highlights the retained authored bytes with a `passive` request, and the result goes through the Frame job. There is no fetch and no `pending` state.
- A stale result drops with no message, and Presentation asks for a new Frame. Every end of a request clears `rehighlighting`.
- A readiness event keeps a mouse press, because it is not an input of the reviewer. Guard `m33-readiness-keeps-press`.
- The SPEC got the operator answers of 2026-12-14: the listener order of "Loader states" (answer 3), the `dlerror` text and the errno name in the status message and not in the log (answer 1), and the mailbox. The group-writable folder rule stays (answer 2). No code changed for it.
- `verify-bbr` takes `BBR_VERIFY_BUILD_ARGS`, `BBR_VERIFY_CPP=1`, and `BBR_VERIFY_WATCH=<n>`. Its default behavior does not change.

### Tests and fail-before proof

- 28 tests named "M33 rehighlight", in `src/tui/rehighlight_test.zig` and `src/tui/app.zig`, run in the new step `test-rehighlight`. They use a fake Highlighter whose result sets `awaiting`.
- Before the logic, 12 of the first 15 failed, for example `MissingCommand` for "a focused File gets new Spans in place and never shows pending" and `expected 1, found 0` for "an event before the admission still re-highlights after the admission".
  Three had no fail-before run: "a File that awaits only Grammars that are not ready is not queued" (the guard `m33-rehighlight-ready-meet` covers it), "a failed readiness event queues no re-highlight", and "a readiness event without a File to highlight queues nothing".
- The race tests: a readiness event before the admission, while the File is focused and shown, and after the File is evicted, refreshed, or has no published Review. A re-highlight in flight during an eviction or a Refresh drops with no `.action_refused`.
- "never changes the Composer text, the cursor, or the scroll": the Composer text, the cursor, the scroll, and the visible text of the File stay byte-equal. Only the Spans change. It failed before with `expected 1, found 0` Spans.
- The mailbox, failure message, and ready-set tests failed before with the behavior reverted, for example `expected 1, found 0` for the full event queue and a missing message for ten failed events with one Failure.
- Each OCR fix has a test that failed first: a segfault in `Result.retainedBytes` for the code budget, `MissingCodeJob` for the code block retries, 2 re-highlights where 1 was expected for the eviction, and the wrong status text for the status order.
- Loader: 5 tests failed before the detail threading, for example `memory: expected "EACCES", found ""`.

### Guard entries

Each entry reported `caught` with `python3 tools/check_guard_mutations.py --only <id> --jobs 1` at `f49fa858`. Step `test-rehighlight` unless noted.

| Entry | Mutation |
| --- | --- |
| `m33-rehighlight-stale` | Remove the side check of `checkAdmission`, which `admissible` calls |
| `m33-rehighlight-once` | Remove the `rehighlighting` check of `enrichmentNeed` |
| `m33-rehighlight-ready-meet` | Meet `awaiting` with the full set |
| `m33-rehighlight-after-admission` | Remove the queue after an admission |
| `m33-rehighlight-eviction-keeps-request` | Drop the mark in `stageCacheVictims` |
| `m33-readiness-keeps-press` | Let a readiness event clear the mouse press |
| `m33-rehighlight-code-budget` | Count the earlier result of a code block in the budget |
| `m33-rehighlight-code-end-attempt` | Set `failed` on an attempt with an earlier result |
| `m33-rehighlight-code-schedule-retry` | Remove the retry of the schedule pass |
| `m33-mailbox-drain-every-event` | Drain only on the wakeup event |
| `m33-mailbox-newest-wins` | Keep the oldest Outcome |
| `m33-ready-set-dispatch` | Do not dispatch the ready set after the install |
| `m33-failure-once` | Show every failure |
| `m33-failure-message-filter` | Write the raw text |
| `m33-failure-message-below-shutdown` | Put the message above the shutdown status |
| `m33-failure-message-below-results` | Put the message above the Submission results |
| `m33-ready-set` | Invert the ready check of `readySet` (`test-grammar-library-loader`) |

`m33-pin-before-open-file` and `m33-pin-before-open-memory` still report `caught`.
The listener-before-ready-set order has no guard, because no deterministic test can see the window between the two calls.

### Verification

- `zig build test` through the slot script exited 0 at `f49fa858`.
- `zig build test-grammar-libraries` exited 0 at `daa9117b`. Later commits do not touch the loader or the delivery check.
- `zig fmt --check src build.zig tests` and `python3 tools/check_agent_docs.py` pass. The leak check is clean.
- Live check in an `embedded` build with an empty `XDG_CACHE_HOME` (`verify-bbr` run `20261214-085540-f40a5e`, kept locally and ignored by Git): `start-002.ansi` shows `main.cpp` in one foreground color, and `start-003.ansi` shows the same rows with Spans. The text is byte-equal between the two, no frame shows `loading` or `pending`, and no key was sent. The store then held `bbr-grammar-cpp-<sha16>.dylib` with mode 0600 in folders with mode 0700.

### Operator questions

1. The touch of the store file before `dlopen` (ticket 04, OCR round 1) costs about 37 to 43 ms on each warm start on macOS, because a file with a new modification time opens slowly. A fix that keeps the age-rule safety: touch only a file whose modification time is older than one day, because the age rule deletes after 30 days. The default is to leave it for ticket 06 or a follow-up. Say if you want it in M33 now.
