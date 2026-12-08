# Show the full Task content in the text output of list-tasks

Status: claimed
Claimed by: worktree list-tasks-full-content
Blocked by: none

## Problem

The text output of `list-tasks` prints one line for each Task. `runList` in `src/api/tasks.zig` prints only the first line of the Task content:

```
#<task-id> [<state>] <first content line>
```

A live probe on 2026-12-08 showed that Bitbucket keeps a newline in the Task `content.raw`. `get-task` printed both lines of the same Task. The Bitbucket web UI shows that Task on one line. Markdown shows a single newline as a space. So `list-tasks` hides text that the web UI shows. An agent that reads the list misses the second line.

## Proposal

- The text output of `list-tasks` joins all content lines of a Task into one line, as the web UI shows them. One space joins two lines.
- The `--json` output does not change. It keeps the raw content with its newlines.
- `get-pull-request-snapshot` of ticket 05 already prints every Task line as an indented block. This ticket does not change it.

## Acceptance criteria

- [ ] A test with `FakeHttpClient` checks that a Task with several content lines prints as one line. One space joins each two lines.
- [ ] The same test checks that `\r\n` counts as one line break. A CR alone also counts as one line break.
- [ ] The same test checks that blank lines between two lines give one space, not more. Line breaks at the start or the end of the content give no space.
- [ ] The same test checks that a Task with one content line prints as before.
- [ ] A test checks that `--json` keeps the raw content with its newlines.
- [ ] The multiline test fails on `main`.
- [ ] The `list-tasks` help describes the text output.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-08 as `ready-for-agent`. The user decided the output format. The scope is one verb.

- The text output joins the lines, because the web UI shows the Task on one line. A block format like the snapshot output would give a longer list.
- Each run of line breaks becomes one space. So a blank line, `\r\n`, and a CR alone give the same result. The web UI shows a blank line as a paragraph break. But one line per Task keeps the list easy to scan.
- The text does not trim spaces inside a line. A line break is the only change.
