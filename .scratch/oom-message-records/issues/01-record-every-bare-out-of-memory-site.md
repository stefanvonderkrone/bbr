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

## Comments

The pull request of the check accepted the swap limit until this ticket is done.
