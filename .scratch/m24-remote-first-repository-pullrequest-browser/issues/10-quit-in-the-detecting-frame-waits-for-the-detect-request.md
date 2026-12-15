# 10: Quit in the Detecting Frame waits for the detect request

Status: ready-for-agent
Blocked by: none
Spec: [M24 spec](../SPEC.md)

## Summary

The live M24 outside check, ticket 07 step B4, failed on 2026-11-04 at commit `151352c`.
The spec requires that `q` in the Detecting Frame exits bbr at once.

- Sometimes bbr exits at once.
- Sometimes bbr shows "shutting down…" and exits only after a delay.

## Steps

1. In a WorkingCopy on a branch with an open PullRequest, run `bbr`.
2. Press `q` while "Detecting PR for <branch>…" shows.

## Suspected cause

Not proved.
The operator saw that the delay occurs when a fetch already runs.
`statusText` in `src/tui/app.zig` shows "shutting down…" while `projection.shutting_down` is set.
So shutdown probably waits for an issued command, such as the detect request or the Repository list, to complete.
A `q` before the first request starts exits at once.

## What to do

1. Reproduce offline with a fake HTTP client that holds the detect response.
2. Find which issued commands the shutdown waits for in the Detecting Frame.
3. Cancel or abandon each read-only request on `q`. Keep the wait only for work that must complete, such as a Submission.
4. Add a test that fails when `q` in the Detecting Frame waits for a held read-only request.

## Comments

### Triage after the merge of main

The cause is confirmed in the code.
`Presentation.readyToExit` in `src/tui/presentation.zig` returns false while `issued_commands` holds any command.
The run loop in `src/tui/app.zig` also waits until `futures` is empty.
So `q` waits for an issued `detect_adjacent_pull_requests`, `list_browser_repositories`, or `list_browser_pull_requests` until its HTTP request ends.
The test build lists these three targets in `readyToExit` on purpose, so the wait is the current design.

Recommendation: follow-up, not a fix in the M24 PR.
The fix must cancel the future of each read-only worker on shutdown and must still free the completion payload that a late worker posts.
That changes the worker completion contract, so it is not a small change.
The delay is bounded by the HTTP request and loses no data.

### Operator decision on 2026-12-15

The operator chose a follow-up. This ticket does not block the M24 PullRequest.
