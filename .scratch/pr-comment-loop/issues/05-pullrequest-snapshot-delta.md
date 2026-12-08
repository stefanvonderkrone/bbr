# Report the changes since a saved PullRequest snapshot

Status: claimed
Claimed by: worktree pullrequest-snapshot-delta
Blocked by: 02, 04

## Problem

Agents ask again and again: "Is there new feedback since my last check?" Today an agent fetches everything again. It then compares the result with earlier output by hand, or it writes a script for the comparison. It must also keep new findings apart from the Replies that the team already wrote. This problem is the top finding of a retro.

## Proposal

Add `--since PATH` to `get-pull-request-snapshot`, the snapshot verb of ticket 04. `PATH` is a JSON snapshot that `--out` saved. The verb then reports only the changes for each PullRequest:

- new root Comments (new findings)
- new Replies, each shown with its root Comment for context
- edited Comments, with the old and the new body
- Threads that someone resolved or reopened
- Comments that someone deleted, or whose ScopeState changed
- new Tasks, deleted Tasks, and Tasks whose state or content changed
- changed Reviewer Verdicts
- a changed SourceCommit

When a PullRequest has no changes, the report says so in one line. When the saved snapshot or the new snapshot is incomplete, the report names the parts that it cannot compare.

These rules apply:

- With `--since` and no PullRequest pairs, the verb reads the pairs from the saved snapshot.
- A PullRequest that is not in the saved snapshot shows all its content as new.
- `--since` and `--out` can go in the same call. The verb then saves the new snapshot after the report.
- When the new snapshot is incomplete, `--out` does not replace the file that `--since` names. So a failed fetch cannot overwrite a complete snapshot.
- A missing or unreadable saved snapshot, or one with an unknown format version, fails before a request.
- A saved snapshot whose Workspace differs from the selected Workspace fails with `WorkspaceMismatch` before a request. The same `REPO/ID` can name a different PullRequest in a different Workspace. Ticket 02 adds the error and its message. This ticket reuses them.

## Acceptance criteria

- [ ] A test with `FakeHttpClient` and a saved snapshot checks each kind of change in the list above, for each PullRequest.
- [ ] A test checks that a PullRequest with no changes gives one line.
- [ ] A test checks that an incomplete part on either side is named as not compared, and not shown as unchanged.
- [ ] A test checks that `--since` with no pairs reads the pairs from the saved snapshot.
- [ ] A test checks that `--since PATH --out PATH` reports against the old file and then writes the new snapshot.
- [ ] A test checks that an incomplete new snapshot does not replace the file that `--since` names.
- [ ] A test checks that a missing file and an unknown format version each fail before a request.
- [ ] A test checks that a snapshot whose Workspace differs from the selected Workspace fails with `WorkspaceMismatch` before a request.
- [ ] A test checks the report with `--json`.
- [ ] The tests are in the `src/api/` file of the snapshot verb.
- [ ] The help and `skills/bbr/VERBS.md` describe `--since`.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `ready-for-agent`. The scope is clear after ticket 04, and the open choices have defaults.

- The ticket stays blocked by 04, because it needs the snapshot verb and its JSON format.
- The ticket is also blocked by 02, because it reuses the `WorkspaceMismatch` error of ticket 02.
- The flag is `--since`. Ticket 04 names the verb `get-pull-request-snapshot`.
- `--since` and `--out` in one call let an agent check and save in one command. The same `PATH` can be the input and the output, because the verb reads the old file first.
- Changes: the ticket now adds the rules for the pairs. It also adds rules for a new PullRequest, for `--out`, and for the format version. Each test criterion now states its check. An incomplete new snapshot no longer overwrites the saved file. Deleted Tasks and Task content changes are now in the report. The ticket now uses the glossary terms Thread, Reply, ScopeState, and SourceCommit.
