# 11: A fast quit drops the Summary Cache save

Status: resolved
Blocked by: none
Spec: [M24 spec](../SPEC.md)

## Summary

The live M24 outside check, ticket 07 step C, found this on 2026-11-04 at commit `151352c`.

- The operator deleted `browser-cache.json`, ran `bbr` outside Git, and pressed `q` when the first rows showed.
- After two such runs, no `browser-cache.json` existed. The second run had no cached rows.
- With a wait of about 15 seconds before `q`, the file existed with mode `-rw-------`, and the next start showed cached rows at once.

So a reviewer who quits soon after the first rows never gets a Summary Cache.

## Suspected cause

Not proved.
`saveSummaryCache` in `src/tui/presentation.zig` returns when `shutdown_requested` is set.
It also saves only after the Repository list is complete.
Shutdown drops queued commands, which include a queued `save_summary_cache`.
The first rows can show before the complete Repository list arrives, because the list has many pages.

## What to do

1. Reproduce offline: show the first page of the Repository list, then request shutdown before the last page.
2. Decide what to save at shutdown: the complete list only, or also a partial list that keeps the Repositories that the old cache holds.
3. Let a save that is queued or due run before exit, with a short time limit.
4. Add a test that fails when a `q` after a complete Repository list leaves no Summary Cache file.

## Comments

### Triage after the merge of main

The suspected cause does not explain the report.
The Repository list arrives in one completion, because `loadRepositories` reads every page before it posts.
So the first rows outside Git show only after the complete list.
That completion queues `save_summary_cache`, and the run loop drains the commands after each event, before it reads the next key.
The save is then issued, and `readyToExit` waits for every issued command.

`requestShutdown` drops a save that is still queued, and `saveSummaryCache` skips a waiting save after shutdown.
Both paths need a save that is not issued when `q` arrives.
That happens only when a blocked command, such as a Buffer Search scan, sits at the head of the queue.

Recommendation: needs-info.
Repeat ticket 07 step C on the merged build with diagnostics on, and record whether a `save_summary_cache` command is issued.
Fix only when the run shows which path drops the save.

### Rerun on 2026-12-15

Three runs at commit `c870b0e9` pressed `q` at once after the first Browser rows. Each run saved the Summary Cache. The drop did not reproduce.

### Operator decision on 2026-12-15

The operator closed this ticket as not reproduced.
The save and shutdown code at commit `151352c` is the same as at commit `c870b0e9`.
One difference exists: at `151352c`, a failed Summary Cache write or encode left no record. Commit `ef748432` added the record.
Reopen this ticket when a fast quit drops the save again, and attach the diagnostic record.

### Resolved after the PR review on 2026-12-15

A review of the PR found two paths that drop a save at a quit. Both are real, and commit `e04eadda` fixes both:

1. `requestShutdown` freed a queued `save_summary_cache` command.
2. A save that waited for a running save was skipped after the quit. `acceptSummaryCacheSaved` cleared the wait, and `saveSummaryCache` returned on `shutdown_requested`. So the older snapshot stayed on disk.

Two tests fail without the fix: "M24 cache a quit keeps a queued save" and "M24 cache a quit flushes the save that waits for a running save".

These paths explain a lost or old save. They do not fully explain the run at `151352c` that left no file at all, because the first save there was already issued.
That run predates the failure record of commit `ef748432`, so a failed write is the other candidate.
Reopen this ticket with the diagnostic record if a fast quit leaves no file again.
