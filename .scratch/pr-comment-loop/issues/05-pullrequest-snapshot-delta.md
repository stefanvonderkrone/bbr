# Report the changes since a saved PullRequest snapshot

Status: resolved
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
- a changed PullRequest state, such as OPEN to MERGED or DECLINED

When a PullRequest has no changes, the report says so in one line. When the saved snapshot or the new snapshot is incomplete, the report names the parts that it cannot compare.

These rules apply:

- With `--since` and no PullRequest pairs, the verb reads the pairs from the saved snapshot.
- A PullRequest that is not in the saved snapshot shows all its content as new.
- `--since` and `--out` can go in the same call. The verb then saves the new snapshot after the report.
- When the new snapshot is incomplete, `--out` does not replace the file that `--since` names. So a failed fetch cannot overwrite a complete snapshot.
- A missing or unreadable saved snapshot, or one with an unknown format version, fails before a request.
- A saved snapshot whose Workspace differs from the selected Workspace fails with `WorkspaceMismatch` before a request. The same `REPO/ID` can name a different PullRequest in a different Workspace. Ticket 02 adds the error and its message. This ticket reuses them.

## Acceptance criteria

- [x] A test with `FakeHttpClient` and a saved snapshot checks each kind of change in the list above, for each PullRequest.
- [x] A test checks that a PullRequest with no changes gives one line.
- [x] A test checks that an incomplete part on either side is named as not compared, and not shown as unchanged.
- [x] A test checks that `--since` with no pairs reads the pairs from the saved snapshot.
- [x] A test checks that `--since PATH --out PATH` reports against the old file and then writes the new snapshot.
- [x] A test checks that an incomplete new snapshot does not replace the file that `--since` names.
- [x] A test checks that a missing file and an unknown format version each fail before a request.
- [x] A test checks that a snapshot whose Workspace differs from the selected Workspace fails with `WorkspaceMismatch` before a request.
- [x] A test checks the report with `--json`.
- [x] The tests are in the `src/api/` file of the snapshot verb.
- [x] The help and `skills/bbr/VERBS.md` describe `--since`.
- [x] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `ready-for-agent`. The scope is clear after ticket 04, and the open choices have defaults.

- The ticket stays blocked by 04, because it needs the snapshot verb and its JSON format.
- The ticket is also blocked by 02, because it reuses the `WorkspaceMismatch` error of ticket 02.
- The flag is `--since`. Ticket 04 names the verb `get-pull-request-snapshot`.
- `--since` and `--out` in one call let an agent check and save in one command. The same `PATH` can be the input and the output, because the verb reads the old file first.
- Changes: the ticket now adds the rules for the pairs. It also adds rules for a new PullRequest, for `--out`, and for the format version. Each test criterion now states its check. An incomplete new snapshot no longer overwrites the saved file. Deleted Tasks and Task content changes are now in the report. The ticket now uses the glossary terms Thread, Reply, ScopeState, and SourceCommit.

## Completion

`get-pull-request-snapshot` in `src/api/snapshots.zig` takes `--since PATH`. Its row in `src/api/cli.zig` now uses the `adjacent` handler, so the verb can set the Workspace error context.

- The verb reads the saved file before a request. It parses the format version first, then it parses the file into the existing `Snapshot` type.
- A missing file fails with the file error. A format version other than 1 fails with `UnknownSnapshotFormat`. A file that does not parse fails with `InvalidSnapshot`.
- A saved Workspace that differs from the selected Workspace fails with `WorkspaceMismatch`. `adjacent.Context` now records where the other Workspace came from: `remote` or `saved_snapshot`. `writeError` prints a message for each source.
- The pure function `compare` builds one `PullRequestDelta` for each PullRequest. Each part is `compared`, `not_compared`, or `not_compared_current`. A `not_compared` part has an incomplete new side. It holds the error name of each incomplete side.
- Comments are matched by id across all Threads. A new root lists only the Replies that are not in the saved file. A deleted Comment gives no ScopeState change and no Thread state change.
- The details part also gives a changed PullRequest state. The text report prints it as `state OPEN -> MERGED`.
- A participant without an entry counts as `no_verdict`. So a new commenter gives no Verdict change.
- With `--since`, the report prints first. Then `--out` saves the new snapshot. So a reader that stops early leaves the `--since` file in place.
- An incomplete new snapshot does not replace the `--since` file. The verb then prints a warning. The verb compares the inodes of both files, so a hard link or a symlink counts as the same file.
- A part that is incomplete only in the saved file is `not_compared_current`. The report shows the whole current part once, so the agent misses no feedback. The text report marks it as `not compared: threads (saved ServerError), current content:`.
- That case exits with status 0. The footer then starts with `incomplete:` and counts the part as not compared.

Checks:

- `zig build test` passes with exit 0.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py` passes.

## Comments

On 2026-12-08 the review of the PullRequest found two defects. Both are fixed with tests.

- A saved Reply without its root was reported as new again when the root appeared later.
- A hard link to the `--since` file was not detected, so an incomplete snapshot replaced the saved file.

`std.Io.File.Stat` in Zig 0.16 has no device id. So the verb compares only the inodes of both files. Two files on two file systems can have the same inode. That false match only keeps the old file and prints a warning, which is safe. The size and the times must not decide, because a write or a `chmod` between the two stats changes them. Then the verb would replace the saved file.

On 2026-12-08 the user decided that the report also shows a changed PullRequest state. Examples are OPEN to MERGED and OPEN to DECLINED. The change comes from the details part. The text and the JSON report both show it.

On 2026-12-08 the user decided how the report shows a part that is incomplete only in the saved file. The user chose option b. The report shows the whole current part once. The text marks it as `not compared: NAME (saved ERROR), current content:`. The JSON key is `not_compared_current`. The exit status stays 0. A part that is incomplete in the new snapshot keeps its report.

The research note [What the Bitbucket Cloud PullRequest activity API returns](../research/bitbucket-pullrequest-activity.md) compares the activity API with the snapshot. The activity API cannot replace the snapshot. The public API documents no Task entry and no unapprove entry. It also documents no edit entry and no resolve entry. A live probe must confirm those two. So `--since` keeps the saved snapshot as its source of truth. For the saved-side gap, the user chose option b and not the activity log.

On 2026-12-08 the review of the PullRequest found that the report printed only the first line of each Task. Option b promises the whole current part, so a second line was lost. Also, a change in a later line looked like no change. Now the report prints every line of each Task, below its header line. A changed content prints the old lines with `-` and the new lines with `+`. Later on 2026-12-08 the user decided to fix the plain snapshot output too. Without `--since`, each Task now prints in the same block format.
