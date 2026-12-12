# Show control bytes as escapes in every text output of bbr api

Status: ready-for-agent
Blocked by: none

## Problem

Many text outputs of `bbr api` print text from Bitbucket without a change. A Task, a Comment body, or a PullRequest title can contain a control byte, such as ESC. The terminal then runs it as a control sequence. For example, `\x1b[2J` clears the screen. So a reviewer can hide text from the agent or the human who reads the output.

Ticket 06 fixed this for the text output of `list-tasks`. `joinLines` in `src/api/output.zig` shows each C0 control byte and DEL as `\xNN`. It shows each C1 control as `\u00NN`. `src/api` has no shared filter for the other text outputs.

On 2026-12-09 a search for `printLine` in `src/api` found these paths. Triage must search again, because a new verb can add a path. These paths print raw text from Bitbucket to stdout:

- `get-task`: `runGet` in `src/api/tasks.zig` prints the Task content below `content:`.
- `update-task`: `runUpdate` in `src/api/tasks.zig` prints the Task content after the header.
- `list-comments`: `printCommentBlock` in `src/api/comments.zig` prints the author and each body line.
- `get-comment`: `runGet` in `src/api/comments.zig` prints the author, the path, and the body.
- `get-pull-request-snapshot`: `printBody` and `printTaskBlock` in `src/api/snapshots.zig` print each Task line. The snapshot also prints Comments through `printCommentBlock`. The `--since` report prints the author of each deleted Comment.
- `list-pull-requests`, `list-workspace-pull-requests`, and `list-commit-pull-requests`: `printSummaries` and `runListWorkspace` in `src/api/pullrequests.zig` print the title and the branch names.
- `get-pull-request`, `create-pull-request`, `update-pull-request`, and `decline-pull-request`: `printPullRequest` in `src/api/pullrequests.zig` prints the title, the description, the author, the branches, and the Reviewer names.
- `get-branch`: `printBranch` in `src/api/branches.zig` prints the name, the URL, the commit message, the author, and the merge strategies.
- `list-branches`: `src/api/branches.zig` prints each branch name.
- `list-repositories` and `get-repository`: `src/api/repositories.zig` prints the slug, the full name, and the name.
- `get-workspace`: `runGet` in `src/api/workspaces.zig` prints the slug and the name.
- `list-workspaces`: `runList` in `src/api/workspaces.zig` prints each slug.
- `check-blob`: `src/api/files.zig` prints the checked path.
- `list-commits`: `run` in `src/api/commits.zig` prints the first line of the author and the message.
- `get-user`, `list-workspace-members`, `search-workspace-members`, and `list-default-reviewers` print display names and nicknames.

One path prints a Bitbucket message to stderr:

- `writeError` in `src/api/cli.zig` prints the error message of a rejected request.

## Proposal

- Add one shared filter to `src/api/output.zig`. It shows each C0 control byte and DEL as `\xNN`, and each C1 control as `\u00NN`, as `joinLines` does.
- A block output keeps its line breaks. So the filter must keep LF in a block and escape it in a one-line field. Decide how a TAB in a block shows.
- Use the filter in each path of the list above. `joinLines` then uses it too.
- Keep the `--json` output unchanged. JSON already escapes control bytes.
- Keep the raw bytes of `get-blob`, `get-diff`, and `get-compare-diff` unchanged. Their output is the file content.

## Open questions

- `joinLines` assumes valid UTF-8, because `std.json` rejects invalid UTF-8. Does each path in the list read its text through `std.json`? A path that reads raw bytes needs a check for a lone byte from 0x80 to 0x9F.
- Should a type such as a `TerminalText` wrapper make a raw write fail to compile? Then a new verb cannot skip the filter.

## Acceptance criteria

- [ ] One test for each path in the list checks that an ESC in the value shows as `\x1b`.
- [ ] Each test fails before the change.
- [ ] A test checks that `--json` keeps the raw value.
- [ ] `zig build test` passes.

## Triage

The operator decided on 2026-12-11:

- A TAB stays as it is, in a block and in a one-line field. It cannot drive the terminal.
- A block, such as a Comment body or a PullRequest description, keeps LF and escapes a lone CR as `\x0d`. A CR before an LF stays.
- A one-line field, such as a title, a branch name, or a path, escapes both LF and CR.
- Bidi controls (U+202A to U+202E and U+2066 to U+2069) show as `\u202e` and so on.
- One shared formatter in `src/api/output.zig` serves every path. No wrapper type and no lint rule.

Triage answered the open questions:

- Every path in the list reads its text through `std.json`, so the text is valid UTF-8.
- `writeError` already maps C0 and DEL to a space in `ErrorDetail.record` in `src/bitbucket/client.zig`. Only C1 controls and bidi controls pass through. It uses the same formatter.

Each acceptance test also covers a lone CR in a block and a bidi control in a one-line field.
