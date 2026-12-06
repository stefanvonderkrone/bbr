# Record every bare out_of_memory site and delete the baseline

Status: resolved
Blocked by: none

## Problem

`tools/check_diagnostics.py` counts the `out_of_memory` sites without a record in each function. `tools/oom_message_baseline.txt` allows 63 such sites in 39 functions. A count cannot tell a moved site from a replaced site. So a change can record one site and add a new bare site in the same function. The count stays the same, and the check passes. That is a false pass.

## Proposal

Fix the sites in batches of functions, until the baseline is empty. Add one recording helper for each kind of failure. Then ban a bare site. Each batch lowers the baseline. When the baseline is empty, delete the baseline file, the `--write-oom-baseline` writer, and its tests. The check then fails on every bare site, so the swap is no longer possible.

## Acceptance criteria

- [x] Each of the 63 sites records its cause once, through a helper, before it shows `out_of_memory`. A worker-boundary site is the exception.
- [x] A worker-boundary site shows a failure that a worker boundary already recorded, for example in `acceptFileEnrichment`. It gets no second record (ADR-0014). The check accepts it through a marker that the implementing agent chooses.
- [x] `tools/oom_message_baseline.txt` and the `--write-oom-baseline` writer are deleted.
- [x] The check fails on any bare site that is not a worker-boundary site. A test shows it.
- [x] `docs/rules/diagnostics.md` no longer names the baseline or the swap limit.
- [x] `zig build test` passes.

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

The marker is a Presentation helper `showWorkerFailure(recorded: RecordedFailure, failure: WorkerFailure)`. It only shows the message. Its doc comment names the worker boundary that wrote the record, `recordFailures`. `WorkerFailure` names where the message shows. An `.action` shows through `showError`. A `.replacement` shows through `failReplacement`, because a failed Session load shows a `ReplacementError`. Batch 4 added the `.replacement` case for `acceptLoadedSession`.

The check does not count an `out_of_memory` inside a `showWorkerFailure` call as a site. Batch 4 accepted the call only in a completion handler, by its name and its payload type. Batch 5 replaced that rule with the token below.

A helper name is a thing that the check can find and limit. A comment marker has no tie to the code, and an agent copies it to the next site. Batch 4 adds the helper, the check rule, and a test of the rule.

The user decided on 2026-12-06 to use this marker.

### Batch 5: submitBufferSearch and the RecordedFailure token

The user decided on 2026-12-06 to rename `acceptBufferSearch` to `submitBufferSearch`. It is a key Action and not a completion handler. The test helpers `acceptTestBufferSearch` and `acceptTestBufferSearchBeforeEnrichment` became `submitTestBufferSearch` and `submitTestBufferSearchBeforeEnrichment`. So each `accept` function now handles a completion.

The user decided on 2026-12-06 to replace the name and payload rule with a token.

- `RecordedFailure` in `src/tui/presentation.zig` is the proof that the worker boundary recorded a failure. A completion carries it in its `worker_record` field. Nothing else in `src/` uses that field name, so the batch 5 check could read a write of it. Its one field `seal` has a type that only the struct names.
- `recordFailures` in `src/tui/presentation_runtime.zig` records the evidence and returns the input. When it records the `evidence`, it puts a token in the `worker_record` field of the completion. Today `SessionLoaded` and `FileEnrichmentCompleted` have that field. Its private `sealRecordedFailure` is the only maker of a token.
- `recordFailures` now returns the input. Batch 6 removed this discard rule. In production code, the check rejected a discarded result, except for an External Edit completion, which carries no token. A `test` block can discard it.
- `showWorkerFailure` takes a `RecordedFailure`, so the compiler rejects a call without the token.
- `recordFailures` makes the token in the prong that records the evidence, so a token always stands for a record.
- A completion without a token did not pass the worker boundary, as in a test that dispatches it. Its handler records the failure itself through `failAction` or `reportFailure`. This includes the enrichment failure that shuts down the review.
- Batch 6 removed the rules in this bullet. Zig has no private fields. So `tools/check_diagnostics.py` allowed the name `RecordedFailure` in three places only. These are its declaration and the return type of `sealRecordedFailure`. The third place is the type of the parameter of `showWorkerFailure` or of a `worker_record` field. That field has no default other than `null`. It allows a write of `.seal` only once, in `sealRecordedFailure`. It allows one call of the sealer, in `recordFailures`. A `record` call that runs each time its block runs must come before it in that block. It rejects a write of a `worker_record` field with another value than `null` or a new seal. Zig coerces `undefined` to the token. So the check exempted a marker call only for a token that the function bound from a completion. The binding had to be in the scope of the call. A safe build also asserts the seal value. It reads every file under `src/`, test blocks included. The limit is in `docs/rules/diagnostics.md`. The check cannot see a zeroed or `undefined` value of a struct that holds a token field. It also allows a token from one completion to show the failure of another completion.
- The name and payload rule of batch 4 and its tests are gone. The rule that a bare `out_of_memory` site fails stays.
- Inside a completion handler, an allocation failure of Presentation still needs `failAction` or `reportFailure`. The token cannot tell it from a worker failure.

### Batch 6: no line checks for the token

The user decided on 2026-12-06 to stop the line-check rules for the token. The type, the seal assertion in a safe build, and the Zig tests guard it.

- `tools/check_diagnostics.py` no longer has the name, seal, sealer, binding, field write, or discard rules, and their tests are gone. These replace the batch 5 bullets above about these rules. Each of those bullets says that batch 6 removed it.
- The check keeps the rule that a bare `out_of_memory` site fails. It reads the sites inside a `showWorkerFailure` call as recorded, because the call needs a `RecordedFailure` by its type.
- `RecordedFailure`, its seal enum, the private `sealRecordedFailure`, and the seal assertion in `showWorkerFailure` stay. The boundary tests and the tests without a token stay.
- The field keeps the name `worker_record`. Batch 5 chose it for the check, but it also says better than `recorded` what the field holds.
- Zig has no private fields, so code can still build a token by hand. Review catches that. `docs/rules/diagnostics.md` states this limit.

### One reveal for each input

The user decided on 2026-12-06 that one key press or one Sidebar click writes exactly one record. So `focusFile` does not call `revealActiveFile`. The Action that calls `focusFile` reveals the active File when it ends. The File Finder runs no Action, so it calls `revealActiveFile` itself. `focusFile` returns true when it put the cursor on the File, and only then does the File Finder reveal.

The user decided on 2026-12-06 that a Sidebar File click runs the reveal once. The `applyAction` of the click reveals the File. `applyMouse` reveals only after a mouse target that changes the active File outside an Action. `mouseTargetRunsAction` names the targets that run an Action.

### Accepted behavior change

The user accepted on 2026-12-06 that `prev_file` onto the header of the active File no longer expands a collapsed ancestor. The active File does not change, so no Action reveals it. The File Tree cursor still follows the active File.

## Progress

- [x] Batch 1: `openInlineComposer`, `openReviewSearch`, `yank`, `queueClipboard`, `replaceBufferSearchQuery`, `insertBufferSearch`, `startCommentEdit`, `confirmCommentDelete`, `sidebarLeft`, `revealActiveFile`, and `toggleDisclosure`. The baseline went from 63 sites in 39 functions to 30 sites in 28 functions. Each `diagnostics` test that calls `sweepActionAllocations` fails each allocation of one Action in turn. It reads the operation and the phase.
- [x] Batch 2, user Actions: `applyAction`, `applyReanchorInput`, `activateMouseTarget`, `cancelBufferSearch`, `focusFile`, `insertReviewSearch`, `openBufferSearch`, `openBufferSearchOccurrence`, `openDraftEditComposer`, `openEditComposer`, `sidebarRight`, and `toggleIsolation`. The baseline went from 30 sites in 28 functions to 18 sites in 16 functions. `focusFile` no longer reveals the File. A test shows one record for a `next_file` key press. The Sidebar File click test covers only the view build queue in an isolated view. Batch 3 adds a test of the double reveal of a click.
- [x] Batch 3, saves and Submission: `saveComposer`, `saveComposerEdit`, `publishPreferences`, `queueRefresh`, `resize`, `advanceAfterPolicyCheck`, `recoverSubmission`, `resolveUnknownAsUnpublished`, `resumePostDraftLaunch`, and `completeRecoveredTerminal`. The baseline went from 18 sites in 16 functions to 7 sites in 6 functions. A Sidebar File click now reveals the File once, and a test compares it with the `focus_file` Action.
- [x] Batch 4, completions: `acceptBufferSearch` (now `submitBufferSearch`), `acceptFileEnrichment`, `acceptLoadedSession`, `acceptPreparedSession`, `acceptRecoveryCheck`, and `acceptReviewSearchScanned`. `acceptFileEnrichment` and `acceptLoadedSession` show their worker failure through `showWorkerFailure`. The other sites record through `failAction` or `reportFailure`. The baseline file, the writer, its tests, and the swap limit text are deleted. The check now fails on each bare site and on each `showWorkerFailure` call outside a completion handler. Batch 5 replaced this rule with the `RecordedFailure` token. Batch 4 also fixed the Submission bug in `advanceAfterPolicyCheck`.
- [x] Batch 5: `acceptBufferSearch` became `submitBufferSearch`. `showWorkerFailure` takes a `RecordedFailure` that only `recordFailures` makes. The check rejects a forged token and no longer limits the marker by name or payload type. Batch 6 removed the forged token rules.
- [x] Batch 6: the token line checks and their tests are gone. The type, the seal assertion, and the Zig tests guard the token.

## Comments

Batches 1 to 4 found these problems.

- The `next_file` and `prev_file` Actions ran `revealActiveFile` two times in one event. `focusFile` ran it, and then `applyAction` ran it again because the active File changed. When the first run failed, the second run failed too. So one key press wrote two records. Batch 2 fixed this.
- A Sidebar File click ran `revealActiveFile` two times. `applyAction` ran it when it ended, and the `defer` of `applyMouse` ran it again. Batch 3 fixed this.
- In `openInlineComposer`, the tests reach only the first allocation of the Composer arena. The later sites, such as the snapshot and the seed, use a chunk that the arena already holds. So a failing test allocator does not reach them.
- In `applyReanchorInput`, no test reaches the snapshot site. It allocates from the review arena, which serves it from a chunk that the arena already holds.
- Batch 3 has three sites that no test reaches. `saveComposerEdit` prepares the stored body from the Composer arena, and the run ids site of `completeRecoveredTerminal` allocates from a local arena. Both arenas serve the allocation from a chunk that they already hold. Batch 4 reached the POST of `advanceAfterPolicyCheck` and found the bug below.
- The `.post` branch of `advanceAfterPolicyCheck` did not persist the decided Draft and did not set `current_temp_id`. Batch 4 traced and fixed it. The trace follows.
  - An ambiguous POST makes `Submission.advance` return `.check`. `materializeDuplicateCheck` sets `policy_check`, because the source did not change.
  - A `.found` result makes `reportCheck` record the Draft as posted and move `idx` to the next Draft. A `.missing` result on the last attempt, a rejection, and an exhausted check do the same with another outcome.
  - A check that decides nothing sets `must_wait`, so `advance` returns `.wait` for the same Draft. So a `.post` after a policy check is always the POST of the next Draft.
  - The old `.post` branch queued that POST with no checkpoint. So the store kept the decided Draft as current, and `current_temp_id` kept its id.
  - `acceptPostDraft` drops a completion whose `temp_id` is not `current_temp_id`. So the POST completion of the next Draft was dropped, and the Submission waited forever.
  - The fix persists the decided outcome with the next Draft as current through `retryPersistence`, as after a POST completion. Then it queues the next POST. A failure pauses in `persistence_paused`, and a submit resumes it.
  - The test "Review recovery a found Duplicate guard persists its Draft before the next POST completes the Submission" failed before the fix. It read the old current Draft in the store.
  - The `.done` branch of the same function read the last result of the machine, not the result of `temp_id`. A skipped Reply after the decided Draft made it return with no checkpoint, so the Submission hung. A local Draft after it left a null result. Both branches now use `decidedOutcome`. The test "Review recovery a policy check that ends the Submission with a skipped Reply completes it" failed before the fix.
  - The test "Review recovery a policy check whose checkpoint fails pauses and a submit resumes the next POST" covers the pause and the resume.
  - A persistence failure in `advanceAfterPolicyCheck` now syncs the Submission tree and publishes a written checkpoint, as `processPostDraft` does. The tests "Review recovery a policy check whose checkpoint fails pauses and a submit resumes the next POST" and "Review recovery a policy check whose completion fails publishes the checkpointed Draft" failed before these fixes.
- Batch 4 has two sites that no test reaches. The POST of `acceptRecoveryCheck` runs only for a Submission that a recovery check did not recover. The location clone of `acceptPreparedSession` allocates from the review arena of the candidate. That arena serves it from a chunk that it already holds. The check still fails on either site without its record.
- Before batch 3, a failed POST in `advanceAfterPolicyCheck` left the Submission in `.awaiting_duplicate`, and no submit could resume it. Batch 3 paused it in `.post_retry_paused`. Batch 4 moved the POST into `retryPersistence`, so it now pauses in `.persistence_paused`, and a submit resumes it. `completeRecoveredTerminal` now allocates the run ids before the Submission completes, so that failure changes no state.
- No test reaches the `DisclosureKeys.create` site in `toggleDisclosure`. `DisclosureKeys.create` uses `std.heap.page_allocator`, so a test allocator cannot fail it.

The pull request of the check accepted the swap limit until this ticket was done.

## Completion

Each `out_of_memory` site in `src/tui/` records its cause once through a helper, or it shows a worker failure through `showWorkerFailure`. `tools/check_diagnostics.py` fails on each other site, so a fix cannot hide a new site. The baseline, its writer, and the swap limit text are gone.

Checks:

- `zig build test` exits with 0.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py` passes.
- `python3 tools/check_diagnostics.py` passes. `tests/check_diagnostics_test.py` shows that it rejects a bare site and a fixed site beside a new site. Batch 5 also rejected each kind of forged `RecordedFailure`, and batch 6 removed those rules.

Review: Open Code Review ran on each batch until it had zero findings.

Commits: batch 1 is `9b030801` and merged as `a0074f37`. Batches 2 to 4 are on the branch `oom-burn-down`, from `2c039294` to `198fc313`. Batch 5 starts at `b8806198`. Its code commits are `b8806198`, `9b2476ee`, `c79585a4`, `7911c461`, `1a2ec978`, `9019f2c7`, `1fba3dc6`, `5bbbcb4b`, `dcbb738b`, and `7ff74321`. The batch 6 code commit is `ad41ecc5`. Commit `1b1c713a` also deletes the baseline, so `tools/check_diagnostics.py` fails at that commit alone. The next commit `87c245fc` passes.
