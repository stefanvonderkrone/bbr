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
- [x] A test checks that the text output shows each other C0 control byte and DEL as `\xNN`, and each C1 control as `\u00NN`. The test fails without the escape.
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
- `list-tasks text output deletes control sequences and control bytes`, first named `list-tasks text output shows control bytes as escapes`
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

On 2026-12-09 the review of the PullRequest found a defect. `joinLines` copied every line to stdout. So an ESC on a later line reached the terminal, as in `normal\n\x1b[2Jhidden`. `firstLine` dropped that line. But on `main` an ESC on the first line also reached the terminal.

- Now `joinLines` shows each C0 control byte and DEL as `\x` and two lowercase hex digits. Examples are `\x1b`, `\x09`, and `\x7f`. CR and LF still become spaces.
- A TAB is a C0 control byte too. So it shows as `\x09`.
- The escape shows the byte value. U+FFFD would hide which byte it was.
- A backslash is not escaped. So a literal `\x1b` in the content looks the same as an escaped ESC. `--json` shows the difference. Normal text with a backslash, such as a Windows path, stays readable.
- A C1 control from U+0080 to U+009F shows as `\u00` and two lowercase hex digits, such as `\u009b`. Some terminals read U+009B as a control sequence start. U+0085 starts a new line, so it can forge a Task line.
- `std.json` rejects invalid UTF-8. So a C1 control reaches `joinLines` only as the pair 0xC2 0x80 to 0xC2 0x9F.
- All other UTF-8 text does not change, such as U+00A0 and U+20AC.
- `--json` does not change.
- The test `list-tasks text output shows control bytes as escapes` fails without the escape. It expects `\x1b` and gets the ESC byte. Without the C1 escape, it expects `\u009b` and gets the raw U+009B.
- Ticket 07 covers the other text outputs that print raw content.

On 2026-12-12 ticket 07 replaced the escapes above. The text output is now aligned with hunk. `joinLines` now deletes escape sequences and control bytes. It does not show them as `\xNN` or `\u00NN`. A TAB stays. A lone CR goes, so it no longer splits a line. Ticket 07 has the rules.
