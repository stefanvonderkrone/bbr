# Start a disclosure toggle from the pending target

Status: resolved
Blocked by: none

## Source

The live M29 outside check found this fault on 2026-11-10.
The Enter key on a `[...] (enter to expand)` row sometimes did not expand the ReviewCard.
The M29 triage found the cause and the reproducing test. The fault is also on `main`.
On 2026-12-15, the operator decided to fix the fault on `main` in its own pull request, not in M29.

## Problem

The reviewer presses the Enter key on the hidden indicator of a ReviewCard.
The toggle queues a disclosure build. The build runs on a worker.
Before the build lands, the reviewer presses the Enter key on the hidden indicator of a second ReviewCard.
Then only the second ReviewCard expands. The first ReviewCard stays collapsed.

Two Enter keys on the same hidden indicator before the build lands also fail.
The second toggle does not cancel the first, so the ReviewCard expands.

## Cause

`toggleDisclosure` in `src/tui/presentation.zig` built its target from `published.disclosure_keys` and `published.expanded_disclosures`.
These keys are the published state. They do not contain the change of a build that has not landed.
So the target of the second toggle did not contain the first key.
`queueAcceptedDisclosure` then replaced the queued first build.
Or `acceptAcceptedDisclosure` dropped the running first build, because its `request_id` was no longer `search_generation`.

The toggle also read the saved Review Search disclosures from `published.review_search.saved_disclosures`.
A second toggle before the landing lost the change of the first toggle in that baseline too.

The same class of fault occurred once before.
Commit `47c0eb4c` fixed `openBufferSearch`, which read the published keys while a `.restore` build was pending.
That fix added a record for the `.restore` kind only, `BufferSearchState.restore`.

## Fix

`Published.pending_disclosure` keeps the target of the latest toggle build until the build lands.
`queueAcceptedDisclosure` writes the record for a `.general` build. Each toggle build passes through that function.
The record does not cover `.accepted`, `.restore`, or `.clear_input` builds.
These builds own a Buffer Search baseline, and `acceptAcceptedDisclosure` saves that baseline only for their kinds.
A toggle that started from such a target kept the search reveal after the search cleared.
`retryAcceptedDisclosure` and `toggleDisclosure` write it again after they set `review_saved_disclosures` on the job.
`acceptAcceptedDisclosure` drops the record when the build with that `request_id` lands, fails, or is stale.
`discardQueuedBufferSearchScans` drops the record when it discards the queued build.
`currentPendingDisclosure` returns the record only while its `request_id` is `search_generation`.
So a later request that replaces the build also ends the record.

`toggleDisclosure` builds its base keys from the pending target when a record is current.
Otherwise it uses `published.disclosure_keys`.
It decides between add and remove from these keys.
It takes the saved Review Search disclosures from the record before `published.review_search.saved_disclosures`.

The fix creates the saved Review Search keys before the queue.
So the `DisclosureKeys.create` prong no longer removes a queued command.
That prong now records through `reviewSearchAllocationFailed`.
The build of the pending target uses `std.heap.page_allocator`. Its failure records through `failAction` with `.buffer_build` and `.prepare`.

The fix keeps `BufferSearchState.restore`.
That record also holds the Buffer Search disclosures of a `.restore` build, and it stays after a failed restore.
A merge into `pending_disclosure` changes what `openBufferSearch` does after a failed restore.
That change needs its own test and decision.

## Other toggles

- `toggle_layout`, `cycle_scope`, `isolate`, `next_file`, `prev_file`, and `focusFile` already read `pending_view` before the published state.
- `toggle_directory` and `focus_file` in the Sidebar change `collapsed_directories` at once. No build is pending.
- `toggle_file_read` writes the File read state at once.
- `toggle_select` changes the navigation mark at once.
- `toggle_review_card` calls `toggleDisclosure`, so the fix covers it.

The fix does not change `openBufferSearchOccurrence` and `queueBufferDisclosure`.
These functions start from `buffer_search.saved_disclosures` or `published.disclosure_keys`.
A Buffer Search hit that needs a disclosure build can replace a pending toggle.
That case is a read of the code. No test reproduces it.
A fix must also change where `acceptAcceptedDisclosure` takes the Buffer Search baseline.
So the case needs its own ticket.

## Acceptance criteria

- [x] A test with the prefix "pending disclosure toggle" presses the Enter key on two hidden indicators before the first build lands. It fails on `main` and expects both ReviewCards expanded.
- [x] A test presses the Enter key twice on one hidden indicator before the build lands. It fails on `main` and expects the ReviewCard collapsed.
- [x] A test toggles two ReviewCards over saved Review Search disclosures. Buffer Search then restores the baseline. The test expects both ReviewCards expanded.
- [x] A test fails the first toggle build. A later toggle must not expand the first ReviewCard.
- [x] A test lets Buffer Search discard the queued toggle build. A later toggle must not expand the first ReviewCard.
- [x] `zig build test-disclosure-toggle` runs these tests.
- [x] A test toggles a fold while a Buffer Search reveal build is pending. After the search clears, the fold stays expanded and the revealed Thread collapses.
- [x] `tools/check_guard_mutations.py` has the entries `disclosure-toggle-pending-target`, `disclosure-toggle-pending-general-only`, `disclosure-toggle-pending-landed`, and `disclosure-toggle-pending-discarded`. Each one reports `caught`.
- [x] `zig build test` exits with 0.

## Completion

The commit "tui: test two disclosure toggles before the first build lands" adds the first two tests.
On `main` at `ae1e632e`, `zig build test` failed with these two tests and no other failure.
The output was "2371/2378 tests passed (5 skipped, 2 failed)".

The fix commit makes all tests pass.
Without the read of the saved Review Search disclosures from the record, the Review Search test failed.
Without the drop in `discardQueuedBufferSearchScans`, the discard test failed.
`check_guard_mutations.py --only <id> --jobs 1` reported `caught` for each of the four entries.

OCR round 1 found that the first version recorded every accepted build.
A toggle before a pending `.accepted` reveal landed then kept the reveal for good, because no Buffer Search baseline was saved.
The record now covers `.general` builds only. The Buffer Search reveal test failed without that limit.
OCR round 1 also found a leftover Review Search baseline after an Escape key in Buffer Search before the opening build lands.
That fault is also on `main`, so it is out of the scope of this ticket.

The verify-bbr drive reproduced the fault on the real TUI at `ae1e632e` in 2 of 2 tries.
One tmux send-keys call sent `Enter`, 12 `j`, and `Enter` from the hidden indicator of the first of two collapsed Drafts.
The first Draft stayed collapsed and the second expanded.
Two Enter keys on one hidden indicator expanded the Draft.
On the fix branch, both Drafts expanded in 2 of 2 tries, and two Enter keys on one hidden indicator left the Draft collapsed.
