# 13: Mark an outdated Thread in a collapsed group

Status: ready-for-human
Blocked by: none
Spec: [M30 spec](../SPEC.md)
Source: [ticket 07, finding 3](07-run-the-live-m30-outside-check.md#findings)

## Problem

An outdated unresolved Thread in a collapsed Outdated group has no `●` Scroll Mark.
`rowMarks` gives no mark to a closed Outdated section.
On PullRequest A, only the one current Thread has a `●` mark, so the track hides the other unresolved Threads.

## What to decide

- Whether a hidden Thread gets a mark, and on which row. The row of the collapsed Outdated group is the likely choice.
- What a press on that mark does. It can move to the group row, or it can open the group and move to the Thread.
- Whether a resolved Thread inside a collapsed group needs the same treatment.
- A closed `opposite_version` disclosure has the same gap. It is out of scope here and needs its own ticket.

## Comments

### 2026-11-16 filed

The operator filed this ticket from finding 3 of the live M30 outside check.

### 2026-12-01 triage

Status: `ready-for-human`, because the fix changes the M30 SPEC.

Cause. The behavior is the M30 SPEC, not a defect.
The [SPEC](../SPEC.md) says "A hidden Thread and a closed "Outdated" section give no mark".
`scroll_marks.rowMarks` in `src/tui/scroll_marks.zig` gives a row mark only for four row kinds.
They are a File header, a `resolved_thread` disclosure, a root ReviewCard header, and a Draft header.
A closed Outdated section is one `disclosure` row with `DisclosureKind.outdated`.
`src/tui/buffer.zig` gives that row only a total `count` of the outdated Threads and Drafts.
It emits no card rows while the section is closed.
So the closed section hides its unresolved Threads, its resolved Threads, and its Drafts from the track.
The Draft case is a second gap that the finding did not name.

Note. A closed `opposite_version` disclosure has the same gap.
In the unified WholeFile scope, `emitVersionDisclosure` in `src/tui/buffer.zig` puts the Threads and Drafts of the other File version behind it.
`rowMarks` gives no mark to that disclosure row, so those Threads and Drafts stay unmarked.
The options below do not change it.

Product question. Does a closed Outdated section give a Scroll Mark, and of which kind?

Options:

1. No mark. Keep the SPEC.
2. One mark on the Outdated disclosure row, of the highest priority kind in the section. The order is Draft, then unresolved Thread, then resolved Thread. This matches the collapsed resolved Thread, which gives one mark on its disclosure row.
3. One mark only for an unresolved Thread in the section.

Recommended answer. Option 2.
The track shows that a closed Outdated section holds a Draft or a Thread. It shows the highest kind only.
The mark rule stays "the visible row that holds the item".
A press on the mark keeps the M30 press design. It moves the scroll to the cell, and it does not open the section. [Ticket 10](10-jump-to-the-item-of-a-pressed-scroll-mark.md) owns a press that opens the item.

Proposal for the agent after the answer:

- Give the outdated `Disclosure` in `src/tui/buffer.zig` the counts of Drafts, unresolved Threads, and resolved Threads, next to `count`.
- In `rowMarks`, give a closed `.outdated` disclosure row one mark of the highest kind with a count above 0.
- Change the SPEC sentence, the mark table, the Row marks section, and the Test plan bullet.
- Change the test "M30 scrollbar rowMarks gives a hidden Thread and a closed Outdated section no mark" in `src/tui/scroll_marks.zig`.
  Add a `rowMarks` test with a closed section that holds one unresolved Thread and one Draft.
