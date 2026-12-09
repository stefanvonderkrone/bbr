# Show the full Task content in the text output of list-tasks

Status: resolved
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

- [x] A test with `FakeHttpClient` checks that a Task with several content lines prints as one line. One space joins each two lines.
- [x] The same test checks that `\r\n` counts as one line break. A CR alone also counts as one line break.
- [x] The same test checks that blank lines between two lines give one space, not more. Line breaks at the start or the end of the content give no space.
- [x] The same test checks that a Task with one content line prints as before.
- [x] A test checks that `--json` keeps the raw content with its newlines.
- [x] The multiline test fails on `main`.
- [x] The `list-tasks` help describes the text output.
- [x] `zig build test` passes.

## Triage

Triaged on 2026-12-08 as `ready-for-agent`. The user decided the output format. The scope is one verb.

- The text output joins the lines, because the web UI shows the Task on one line. A block format like the snapshot output would give a longer list.
- Each run of line breaks becomes one space. So a blank line, `\r\n`, and a CR alone give the same result. The web UI shows a blank line as a paragraph break. But one line per Task keeps the list easy to scan.
- The text does not trim spaces inside a line. A line break is the only change.

## Completion

`runList` in `src/api/tasks.zig` now prints each Task through `joinLines` in `src/api/output.zig`. `joinLines` splits the content at each CR and LF. It drops the empty parts and joins the other parts with one space. `firstLine` stays, because `list-commits` uses it. The `list-tasks` help now describes the text output and the `--json` output.

Tests in `src/api/cli.zig`:

- `list-tasks text output joins Task content lines with one space`
- `list-tasks JSON output keeps raw Task content line breaks`

The tests use the stdout capture of `src/api/cli.zig`. So `src/api/tasks.zig` needs no fourth copy of it. With `firstLine` in `runList`, the text test fails. It expects `a b` and gets `a` on the first Task.

Checks:

- `zig build test` passes.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py` passes.

## Comments

On 2026-12-08 the agent checked the other text outputs that show a Task:

- `get-task` prints every content line below `content:`. It hides no text.
- `update-task` prints the raw content after the header. A multiline Task then continues on the next lines without an indent. It hides no text, so this ticket does not change it. The user confirmed this on 2026-12-09. The full text shows what Bitbucket stored after a write.
- `get-pull-request-snapshot` prints every Task line as an indented block.
- The TUI does not show Tasks.
