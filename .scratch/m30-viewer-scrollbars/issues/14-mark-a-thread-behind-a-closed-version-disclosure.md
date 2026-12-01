# 14: Mark a Thread behind a closed version disclosure

Status: needs-triage
Blocked by: none
Spec: [M30 spec](../SPEC.md)
Source: [ticket 13, triage note](13-mark-an-outdated-thread-in-a-collapsed-group.md)

## Problem

In the unified WholeFile scope, `emitVersionDisclosure` in `src/tui/buffer.zig` hides the Threads and Drafts of the other File version.
It puts them behind a closed `opposite_version` disclosure row.
`rowMarks` in `src/tui/scroll_marks.zig` gives that row no Scroll Mark.
So the track hides those Threads and Drafts.

## What to decide

- Whether a closed `opposite_version` disclosure gets a Scroll Mark.
- If it does, which kind. Ticket 13 proposes one mark of the highest kind for a closed Outdated section. The same rule can apply here.

## Acceptance criteria

- [ ] Triage states the product question and a recommended answer.

## Comments
