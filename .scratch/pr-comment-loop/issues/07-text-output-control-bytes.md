# Show control bytes as escapes in every text output of bbr api

Status: needs-triage
Blocked by: none

## Problem

Many text outputs of `bbr api` print text from Bitbucket without a change. A Task, a Comment body, or a PullRequest title can contain a control byte, such as ESC. The terminal then runs it as a control sequence. For example, `\x1b[2J` clears the screen. So a reviewer can hide text from the agent or the human who reads the output.

Ticket 06 fixed this for the text output of `list-tasks`. `joinLines` in `src/api/output.zig` shows each C0 control byte and DEL as `\xNN`. `src/api` has no shared filter for the other text outputs.

These paths print raw text from Bitbucket to stdout:

- `get-task`: `runGet` in `src/api/tasks.zig` prints the Task content below `content:`.
- `update-task`: `runUpdate` in `src/api/tasks.zig` prints the Task content after the header.
- `list-comments`: `printCommentBlock` in `src/api/comments.zig` prints the author and each body line.
- `get-comment`: `runGet` in `src/api/comments.zig` prints the author, the path, and the body.
- `get-pull-request-snapshot`: `printBody` and `printTaskBlock` in `src/api/snapshots.zig` print each Task line. The snapshot also prints Comments through `printCommentBlock`.
- `list-pull-requests`, `list-workspace-pull-requests`, and `list-commit-pull-requests`: `printSummaries` and `runListWorkspace` in `src/api/pullrequests.zig` print the title and the branch names.
- `get-pull-request`, `create-pull-request`, `update-pull-request`, and `decline-pull-request`: `printPullRequest` in `src/api/pullrequests.zig` prints the title, the description, the author, the branches, and the Reviewer names.
- `get-branch`: `printBranch` in `src/api/branches.zig` prints the commit message and the author.
- `list-commits`: `run` in `src/api/commits.zig` prints the first line of the author and the message.
- `get-user`, `list-workspace-members`, `search-workspace-members`, and `list-default-reviewers` print display names and nicknames.

One path prints a Bitbucket message to stderr:

- `writeError` in `src/api/cli.zig` prints the error message of a rejected request.

## Proposal

- Add one shared filter to `src/api/output.zig`. It shows each C0 control byte and DEL as `\xNN`, as `joinLines` does.
- A block output keeps its line breaks. So the filter must keep LF in a block and escape it in a one-line field. Decide how a TAB in a block shows.
- Use the filter in each path of the list above. `joinLines` then uses it too.
- Keep the `--json` output unchanged. JSON already escapes control bytes.
- Keep the raw file bytes of `get-file` and the diff verbs unchanged. Their output is the file content.

## Open questions

- Should the filter also escape the C1 bytes 0x80 to 0x9F when they are not part of valid UTF-8? Some terminals read 0x9B as a control sequence start.
- Should a value that is valid UTF-8 but contains U+0080 to U+009F also show as an escape?
- Should a type such as a `TerminalText` wrapper make a raw write fail to compile? Then a new verb cannot skip the filter.

## Acceptance criteria

- [ ] One test for each path in the list checks that an ESC in the value shows as `\x1b`.
- [ ] Each test fails before the change.
- [ ] A test checks that `--json` keeps the raw value.
- [ ] `zig build test` passes.
