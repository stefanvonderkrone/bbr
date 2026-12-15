# 14: Mark a Thread behind a closed version disclosure

Status: ready-for-human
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

### 2026-12-14 triage

Status: `ready-for-human`. Placement: a follow-up ticket, not M30.

Reason. The gap affects only the unified WholeFile scope, and the M30 SPEC does not promise a mark for it.
Ticket 13 needed a SPEC change and a user decision, and this ticket needs the same.
M30 is complete without it, so it does not hold the M30 merge.

Product question. Does a closed `opposite_version` disclosure give one Scroll Mark of the highest hidden kind?

Recommended answer. Yes, with the rule of ticket 13.
The priority order is Draft, then unresolved Thread, then resolved Thread.
A press shows the disclosure row and does not open it.
