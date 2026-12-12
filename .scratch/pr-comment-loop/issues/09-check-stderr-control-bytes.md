# Filter Bitbucket text in the stderr output of bbr check and bbr detect

Status: needs-triage
Blocked by: none

## Problem

Ticket 07 filters every text output of `bbr api`. `src/main.zig` still prints text from Bitbucket raw to stderr:

- `checkRun` (`bbr check`) prints the PullRequest state, title, Author, and Branch names. It also prints the Author, the path, and the first line of the body of the first Comment.
- `detectRun` prints the title and the Branch names of each open PullRequest.

So a control sequence in a title or a Comment can drive the terminal of the person who runs these commands.

## Proposal

Print each of these values through `bbr.terminal_text`, as `bbr api` does. Use `writeLine` for a one-line field and `writeFirstLine` for the first line of a body.

## Open questions

- These commands are live checks for developers. Do they need the same protection as `bbr api`?
- Must other `src/main.zig` output, such as Ref names from Git, also go through the filter?

## Acceptance criteria

- [ ] A test checks that an `ESC [ 2 J` in each value goes.
- [ ] Each test fails before the change.
- [ ] `zig build test` passes.
