# Record every bare out_of_memory site and delete the baseline

Status: ready-for-agent
Blocked by: none

## Problem

`tools/check_diagnostics.py` counts the `out_of_memory` sites without a record in each function. `tools/oom_message_baseline.txt` allows 63 such sites in 39 functions. A count cannot tell a moved site from a replaced site. So a change can record one site and add a new bare site in the same function. The count stays the same, and the check passes. That is a false pass.

## Proposal

Fix the sites in batches of functions, until the baseline is empty. Add one recording helper for each kind of failure. Then ban a bare site. Each batch lowers the baseline. When the baseline is empty, delete the baseline file, the `--write-oom-baseline` writer, and its tests. The check then fails on every bare site, so the swap is no longer possible.

## Acceptance criteria

- [ ] Each of the 63 sites records its cause once, through a helper, before it shows `out_of_memory`. A worker-boundary site is the exception.
- [ ] A worker-boundary site shows a failure that a worker boundary already recorded, for example in `acceptFileEnrichment`. It gets no second record (ADR-0014). The check accepts it through a marker that the implementing agent chooses.
- [ ] `tools/oom_message_baseline.txt` and the `--write-oom-baseline` writer are deleted.
- [ ] The check fails on any bare site that is not a worker-boundary site. A test shows it.
- [ ] `docs/rules/diagnostics.md` no longer names the baseline or the swap limit.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-04 as `ready-for-agent`. The problem, the end state, and the checks are clear.

- Work in batches of about 10 functions. Each batch is one pull request and lowers the baseline.
- Start with the largest rows. `openInlineComposer` has 8 sites. `openReviewSearch` and `yank` have 4 each.
- Before the first batch, choose the worker-boundary marker and the helpers. Record both in this ticket.
- Each batch adds a test for each new record path that a test can reach. The test checks the operation and the phase.
- The last batch deletes the baseline, the writer, and the swap limit text.

## Decisions

These decisions apply to every batch.

### Helpers

Each kind of failure has one helper. Each helper records the cause once and then shows `out_of_memory`.

- `failAction(operation, phase, err, @src())` is for an Action that fails at once. No later check does the Action again, so the failure replaces the shown message. The caller names the operation and the phase of the failed step.
- `failDroppedInput(err, @src())` is for a dropped user input at a completion. It calls `failAction(.completion, .admission, …)`.
- `failMaintenance(step, operation, err, @src())` is for maintenance work. It keeps the shown message.
- `reviewSearchAllocationFailed(err, @src())` stays as the helper of the Review Search destination. It calls `failAction(.review_search, .prepare, …)`.

Some sites show another message for the same cause, such as `normalizeActionError(err)`. Such a site calls `reportFailure(operation, phase, err, @src())` before the message.

Use the phase `.prepare` for an allocation that prepares the Action. Use `.admission` for a command or a build that the Action queues. A command queue failure keeps the existing record `.completion` with `.admission`. The operation `.file_tree` is for a File Tree rebuild.

### Worker-boundary marker

The marker is a Presentation helper `showWorkerFailure(err: ActionError)`. It only calls `showError`. Its doc comment names the worker boundary that wrote the record, such as `recordFailures`.

The check does not count a `showWorkerFailure(.out_of_memory)` call as a site. It accepts the call only in a function whose name starts with `accept`. Only such a completion handler receives a worker result. It rejects the call in all other functions.

A helper name is a thing that the check can find and limit. A comment marker has no tie to the code, and an agent copies it to the next site. Batch 4 adds the helper, the check rule, and a test of the rule.

The user decided on 2026-12-06 to use this marker.

### One reveal for each input

The user decided on 2026-12-06 that one key press or one Sidebar click writes exactly one record. So `focusFile` does not call `revealActiveFile`. The Action that calls `focusFile` reveals the active File when it ends. The File Finder runs no Action, so it calls `revealActiveFile` itself. `focusFile` returns true when it put the cursor on the File, and only then does the File Finder reveal.

The user decided on 2026-12-06 that a Sidebar File click runs the reveal once. The `applyAction` of the click reveals the File. `applyMouse` reveals only after a mouse target that changes the active File outside an Action. `mouseTargetRunsAction` names the targets that run an Action.

### Accepted behavior change

The user accepted on 2026-12-06 that `prev_file` onto the header of the active File no longer expands a collapsed ancestor. The active File does not change, so no Action reveals it. The File Tree cursor still follows the active File.

## Progress

- [x] Batch 1: `openInlineComposer`, `openReviewSearch`, `yank`, `queueClipboard`, `replaceBufferSearchQuery`, `insertBufferSearch`, `startCommentEdit`, `confirmCommentDelete`, `sidebarLeft`, `revealActiveFile`, and `toggleDisclosure`. The baseline went from 63 sites in 39 functions to 30 sites in 28 functions. Each `diagnostics` test that calls `sweepActionAllocations` fails each allocation of one Action in turn. It reads the operation and the phase.
- [x] Batch 2, user Actions: `applyAction`, `applyReanchorInput`, `activateMouseTarget`, `cancelBufferSearch`, `focusFile`, `insertReviewSearch`, `openBufferSearch`, `openBufferSearchOccurrence`, `openDraftEditComposer`, `openEditComposer`, `sidebarRight`, and `toggleIsolation`. The baseline went from 30 sites in 28 functions to 18 sites in 16 functions. `focusFile` no longer reveals the File. A test shows one record for a `next_file` key press. The Sidebar File click test covers only the view build queue in an isolated view. Batch 3 adds a test of the double reveal of a click.
- [x] Batch 3, saves and Submission: `saveComposer`, `saveComposerEdit`, `publishPreferences`, `queueRefresh`, `resize`, `advanceAfterPolicyCheck`, `recoverSubmission`, `resolveUnknownAsUnpublished`, `resumePostDraftLaunch`, and `completeRecoveredTerminal`. The baseline went from 18 sites in 16 functions to 7 sites in 6 functions. A Sidebar File click now reveals the File once, and a test compares it with the `focus_file` Action.
- [ ] Batch 4, completions: `acceptBufferSearch`, `acceptFileEnrichment`, `acceptLoadedSession`, `acceptPreparedSession`, `acceptRecoveryCheck`, and `acceptReviewSearchScanned`. Add the worker-boundary marker. Then delete the baseline, the writer, its tests, and the swap limit text in `docs/rules/diagnostics.md`.

## Comments

Batches 1 to 3 found these problems for later batches.

- The `next_file` and `prev_file` Actions ran `revealActiveFile` two times in one event. `focusFile` ran it, and then `applyAction` ran it again because the active File changed. When the first run failed, the second run failed too. So one key press wrote two records. Batch 2 fixed this.
- A Sidebar File click ran `revealActiveFile` two times. `applyAction` ran it when it ended, and the `defer` of `applyMouse` ran it again. Batch 3 fixed this.
- In `openInlineComposer`, the tests reach only the first allocation of the Composer arena. The later sites, such as the snapshot and the seed, use a chunk that the arena already holds. So a failing test allocator does not reach them.
- In `applyReanchorInput`, no test reaches the snapshot site. It allocates from the review arena, which serves it from a chunk that the arena already holds.
- Batch 3 has three sites that no test reaches. `saveComposerEdit` prepares the stored body from the Composer arena, and the run ids site of `completeRecoveredTerminal` allocates from a local arena. Both arenas serve the allocation from a chunk that they already hold. No test found an input sequence that reaches the POST of `advanceAfterPolicyCheck`.
- The `.post` branch of `advanceAfterPolicyCheck` does not set `current_temp_id` after a `.found` check. Then `acceptPostDraft` can drop the POST completion of the next Draft. Nobody traced this fully. Check it first when a test reaches that branch.
- Before batch 3, a failed POST in `advanceAfterPolicyCheck` left the Submission in `.awaiting_duplicate`, and no submit could resume it. It now pauses in `.post_retry_paused`, so a submit retries the POST. `completeRecoveredTerminal` now allocates the run ids before the Submission completes, so that failure changes no state.
- No test reaches the `DisclosureKeys.create` site in `toggleDisclosure`. `DisclosureKeys.create` uses `std.heap.page_allocator`, so a test allocator cannot fail it.


The pull request of the check accepted the swap limit until this ticket is done.
