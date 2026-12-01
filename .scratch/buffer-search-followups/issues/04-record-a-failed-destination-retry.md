# Record a failed destination retry

Status: resolved
Blocked by: none

Source: the merge of `main` at `b6b31d6a` into the branch `m29-comment-overview`, commit `06e62ca9`.
That `main` commit merged the work of [the query edit clear order ticket](../../query-edit-clear-order/issues/01-clear-before-the-maintenance-steps-of-a-query-edit.md).
The fault was found during the merge of `main` into `m29-comment-overview`. The merge did not fix it.

## Problem

The user opens a destination. Later, a completion queues the build of that destination.
When that queue fails, the user sees `out_of_memory`.
But the diagnostics have no record of the failure.
So a report of the failure has no cause and no source location.
No later check queues the destination again. So the destination never opens.

These paths have the fault on `main`:

1. The user opens a Review Search hit. Its `.review_destination` build is stale at its completion.
   `retryContentBuild` calls `openReviewSearchOccurrence`, and the queue in `queueReviewSearchDestination` fails.
   The message has the origin `.buffer`.
2. The user opens a Review Search hit in an evicted File. The File Enrichment build of that File lands.
   `acceptViewBuild` calls `openReviewSearchOccurrence`, and the queue fails.
   The message has the origin `.file_enrichment`.
3. The user presses the Enter key on a Draft in the Submission Overlay. Its `.card_destination` build is stale at its completion.
   `retryContentBuild` calls `queueCardDestination`, and the queue fails.
   The message has the origin `.buffer`. The Submission Overlay shows again.
4. The first `.card_destination` build finds no row for the card.
   `acceptViewBuild` queues a second build with `destination_attempt` 1, and the queue fails.
   The message has the origin `.buffer`. The Submission Overlay shows again.

The branch `m29-comment-overview` adds the kind `.overview_destination` with the same gap.
Its `retryContentBuild` calls `queueOverviewDestination`.
That function shows `out_of_memory` after a failed queue and writes no record.
That branch must follow the fix when it merges `main`.

## What is known about the cause

The evidence comes from a read of `src/tui/presentation.zig` on `main` and on `m29-comment-overview`.
No test reproduces the fault yet.

[A dropped user input shows its failure](../../../CODING_STANDARDS.md#a-dropped-user-input-shows-its-failure) says that such a retry calls `failDroppedInput`.
That function records the cause once and shows `out_of_memory`.
The standard names the `.draft_save` and `.draft_mutation` prongs of `retryContentBuild`.
It does not name the two destination prongs.

The destination paths show the message through helpers that write no record:

- `openReviewSearchOccurrence` calls `reviewSearchAllocationFailed` when `queueReviewSearchDestination` fails.
  `reviewSearchAllocationFailed` only calls `showError(.out_of_memory)`.
- `failCardDestination` clears `pending_card_destination`, calls `showError`, and shows the Submission Overlay again.
  It gets an `ActionError`, but no cause.

The two helpers have more callers than the destination retries.

`reviewSearchAllocationFailed` has these callers:

- `openReviewSearchOccurrence`, at its two queues of `queueReviewSearchDestination`.
  `activateMouseTarget` and `applyAction` call `openReviewSearchOccurrence` for a direct user open, such as the Enter key on a Review Search hit.
  `acceptViewBuild` and `retryContentBuild` call it at a completion. These are paths 1 and 2.
- `toggleDisclosure`, at its three copies of the saved Review Search disclosures.
  These are `error.OutOfMemory` prongs of a direct key press, and not a destination.

`failCardDestination` has these callers:

- `jumpToSubmissionCard` with `.out_of_memory`, when the direct queue of `queueCardDestination` fails.
  This is the Enter key in the Submission Overlay.
- `retryContentBuild` with `.out_of_memory`. This is path 3.
- `acceptViewBuild` with `.out_of_memory`, when the second queue with `destination_attempt` 1 fails. This is path 4.
- `acceptViewBuild` with `.out_of_memory`, when the copy of `job.disclosures` fails. This is an admission failure.
- `acceptViewBuild` with `.buffer_build_failed`, when the `.card_destination` build failed.
- `acceptViewBuild` with `.no_review_item`, when the second build also finds no row for the card.

Only the `error.OutOfMemory` prongs drop a cause.
The `.buffer_build_failed` call must write no record.
[A failed Buffer build has its record from the worker boundary](../../../docs/rules/diagnostics.md#a-failed-buffer-build-has-its-record-from-the-worker-boundary) says so, because `recordFailures` already wrote the one record.
The `.no_review_item` call must write no record, because no error caused it.

[A boundary records every error except error.Reported](../../../docs/rules/diagnostics.md#a-boundary-records-every-error-except-errorreported) also asks for a record on the direct `error.OutOfMemory` prongs.
These are the direct opens, the Enter key in the Submission Overlay, and the three prongs of `toggleDisclosure`.
This ticket does not decide the record count of the direct prongs. Triage decides it.

`tools/check_diagnostics.py` accepts each of these sites.
A switch prong that names `error.OutOfMemory` is the sanctioned drop of [A catch captures and records its cause](../../../docs/rules/diagnostics.md#a-catch-captures-and-records-its-cause).
The standard says so in its "No check" paragraph.

The same gap exists in two admissions of `acceptViewBuild`.
A failed copy of `job.disclosures` for a `.review_destination` build shows `out_of_memory` and writes no record.
A failed copy for a `.card_destination` build calls `failCardDestination` with `.out_of_memory`.
These are admission failures, not queue failures.
Triage decides whether this ticket covers them.

## Proposal

Each failed queue of a destination at a completion calls `failDroppedInput`.
It keeps the current state changes.
These are `destination_pending`, `pending_card_destination`, and the Submission Overlay.
A record goes only on an `error.OutOfMemory` prong.
The `.buffer_build_failed` and `.no_review_item` calls of `failCardDestination` stay without a record.

One way is to record only at the four completion prongs.
Another way is to give the helpers the cause on the `error.OutOfMemory` prongs only.
For example, `failCardDestination` can take an optional cause, and only the `.out_of_memory` callers pass one.
That way also adds a record to the direct prongs, `toggleDisclosure` included. It also adds a record to the admission copy failure of a `.card_destination` build.
So it needs the triage decisions on the direct prongs and on the admissions first.
A helper that records for each `ActionError` is wrong.
It writes a second record for a failed build and a record for `.no_review_item`.
Both ways meet the acceptance criteria.

The fix adds the destination prongs to the list of the standard.
It also says which paths of `openReviewSearchOccurrence` are a completion.

Option for a check, from the `correct` skill: `tools/check_diagnostics.py` can count each `error.OutOfMemory` prong in Presentation that writes no record.
A prong writes a record when it calls `reportFailure` or a helper from `recording_helpers`.
A rough script with the parse of that check counts 91 such prongs in `src/tui/presentation.zig` on `main`.
So the check needs a per-file baseline, as `tools/diagnostic_catch_baseline.txt` has.
It fails when the count of a file goes up.
A change that removes one such prong and adds another keeps the count, so the check misses it.
Its error names `failDroppedInput` and `failMaintenance` as the fix.
It does not see paths 1 and 2, because `retryContentBuild` reaches the prong through `openReviewSearchOccurrence`.
A narrower rule can cover each prong in a function that queues work again. It requires that each such prong calls `failDroppedInput`, `failMaintenance`, or `settleMaintenance`.
That rule has the same blind spot for paths 1 and 2.
Triage decides whether either check earns its place.

## Acceptance criteria

- [x] A red test, "M21 kernel failed Review Search destination retry records the dropped input once", fails on `main`.
  It runs with `.diagnostic_state = .on`.
  One case makes a `.review_destination` build stale and fails the queue of its retry.
  `disclosure_inputs_current = false` before the completion does both, because `DisclosureBuild.create` then fails with `error.OutOfMemory`.
  A `FailOnceAllocator` or a `FailingAllocator` that fails the queue also meets this criterion.
  Another case opens a hit in an evicted File and fails the queue after the File Enrichment build lands.
  The setup of "M21 kernel opening a Review Search hit in an evicted File clears an older message" reaches that path.
  Each case shows an older message before the completion.
  After the completion, the status shows `out_of_memory`.
  The commands hold exactly one `report_diagnostic` with the cause `error.OutOfMemory`.
  `destination_pending` is false, and the Review Search Overlay stays open.
- [x] A red test, "M21 kernel failed card destination retry records the dropped input once", fails on `main`.
  It runs with `.diagnostic_state = .on`.
  One case makes a `.card_destination` build stale and fails the queue of its retry, as above.
  Another case fails the queue of the second build with `destination_attempt` 1.
  No test reads `destination_attempt` today. When no test can reach that case, the ticket says why.
  After the completion, the status shows `out_of_memory`.
  The commands hold exactly one `report_diagnostic` with the cause `error.OutOfMemory`.
  `pending_card_destination` is null, and the Submission Overlay shows again.
- [x] A test, "M21 kernel a failed card destination build keeps one record", passes before and after the fix.
  It runs with `.diagnostic_state = .on`.
  One case fails a `.card_destination` build with a cause in its `evidence`.
  After the completion, the status shows `buffer_build_failed`.
  The commands hold no `report_diagnostic`.
  So the one record stays the record of `recordFailures` at the worker boundary.
  Another case lets the second build with `destination_attempt` 1 find no row for the card.
  After the completion, the status shows `no_review_item`, and the commands hold no `report_diagnostic`.
  When no test can reach that case, the ticket says why.
- [x] The tests do not pin the `operation` and the `phase` of the record.
  `failDroppedInput` writes `.completion` and `.admission`, but another correct fix can write other values.
- [x] [A dropped user input shows its failure](../../../CODING_STANDARDS.md#a-dropped-user-input-shows-its-failure) names the destination retries.
  It names the two red tests.
- [x] Triage records its decision on the direct `error.OutOfMemory` prongs in this ticket, the three prongs of `toggleDisclosure` included.
- [x] Triage records its decision on the two admissions of `acceptViewBuild` in this ticket.
- [x] Triage records its decision on the check option in this ticket.
- [x] `zig build test` exits with 0.

## Triage decisions

### The direct error.OutOfMemory prongs

Decision: the direct prongs write a record too. The three prongs of `toggleDisclosure` are included.

[A boundary records every error except error.Reported](../../../docs/rules/diagnostics.md#a-boundary-records-every-error-except-errorreported) already asks for these records.
The fix gives the cause to the shared helpers. So each `error.OutOfMemory` caller writes one record, and no caller needs its own rule.
A direct prong records no cause before the helper, so no prong writes a second record.
The record of `reviewSearchAllocationFailed` has the operation `.review_search`. The record of a `.dropped` failure of `failCardDestination` has the operation `.buffer_build`.
These helpers do not call `failDroppedInput`, because its operation `.completion` is wrong for a direct key.
No test reads the record of a direct prong. The red tests read the same helpers through the completion paths.

Two more `error.OutOfMemory` prongs of `toggleDisclosure` do not call `reviewSearchAllocationFailed`.
One prong shows `out_of_memory` when `queueAcceptedDisclosure` fails.
The other prong shows `out_of_memory` when `DisclosureKeys.create` fails, after it removes the queued command.
Both prongs still write no record.
They are not destination paths, so they are out of the scope of this ticket.
The baseline of the branch `oom-record-check` keeps them, as the row of `toggleDisclosure` in the table of [Completion](#completion) shows.

### The two admissions of acceptViewBuild

Decision: this ticket covers both admissions.

A failed copy of `job.disclosures` for a `.review_destination` build now calls `reviewSearchAllocationFailed` with the cause.
A failed copy for a `.card_destination` build calls `failCardDestination` with a `.dropped` failure, so it records through the same helper.
Each admission is one line in the same function as the queue paths.
No test reads the record of an admission, because the tests reach the queue failures only.

### The check option

Decision: this ticket adds no check.

The branch `oom-record-check` adds a check in `tools/check_diagnostics.py` with the baseline `tools/oom_message_baseline.txt`.
That check counts the `out_of_memory` sites without a record in each function, and it fails when a count goes up. It is the broad option of this ticket.
The narrower rule has the same blind spot for paths 1 and 2.
After this fix, the shared helpers record. So a new caller of a helper cannot show `out_of_memory` without a record.
A check of the helper callers finds nothing more.

### The card failure model

`failCardDestination` takes a `CardDestinationFailure`.
Only its `.dropped` failure carries a cause, and only that failure writes a record.
The `.buffer_build_failed` failure keeps the one record of `recordFailures` at the worker boundary.
The `.no_review_item` failure writes no record, because no error caused it.
So no caller can show `out_of_memory` for a card destination without a cause.

## Completion

Branch `fix-destination-retry-records`, from `main` at `75019080`.

- Commit `8c6ce87d` adds the two red tests and the guard test.
  Each case of the two red tests failed before the fix with "expected 1, found 0" in the record count. The status, the pending marker, and the Overlay checks passed.
  The guard test passed before the fix.
- Commit `223d851d` gives the cause to `reviewSearchAllocationFailed` and to the `.dropped` failure of `failCardDestination`.
  It also updates [A dropped user input shows its failure](../../../CODING_STANDARDS.md#a-dropped-user-input-shows-its-failure) and [A boundary records every error except error.Reported](../../../docs/rules/diagnostics.md#a-boundary-records-every-error-except-errorreported).
  After the fix, the two red tests and the guard test pass.

How the tests reach each path:

- Path 1 and path 3 set `disclosure_inputs_current = false` before the completion. The build is then stale, and `DisclosureBuild.create` fails in the retry.
- Path 2 and path 4 empty the command queue to a capacity of 0. Then the next allocation of a `FailingAllocator` fails. The queue of the destination is the first allocation of that completion.
- Path 4 uses an inline Draft on a line that the diff does not have. So the Draft sits in the collapsed outdated section, and the first card destination build finds no row.
- The `.no_review_item` case of the guard test sets `destination_row = null` on the second build after the worker ran. No fixture makes the second build find no row, because that build opens the disclosure that the first build reported.

Checks on the fix commit:

- `zig build test` exits with 0.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py`, `python3 tools/check_doc_symbols.py .`, `python3 tools/check_action_errors.py`, and `python3 tools/check_diagnostics.py` pass.

This fix changes the baseline `tools/oom_message_baseline.txt` of the branch `oom-record-check`.
The second of the two branches to merge must lower these rows.

| Function in `src/tui/presentation.zig` | Old count | New count |
| --- | --- | --- |
| `acceptViewBuild` | 3 | 0 |
| `jumpToSubmissionCard` | 1 | 0 |
| `openReviewSearchOccurrence` | 2 | 0 |
| `retryContentBuild` | 1 | 0 |
| `toggleDisclosure` | 5 | 2 |

The branch `m29-comment-overview` must give the cause to `queueOverviewDestination` in the same way when it merges `main`.
