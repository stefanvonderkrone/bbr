# 13: Mark an outdated Thread in a collapsed group

Status: resolved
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

## Decision

On 2026-12-03, the user selected option 2.
A closed Outdated section gives one Scroll Mark on its disclosure row.
The mark has the highest kind inside the section. The order is Draft, then unresolved Thread, then resolved Thread.
A press on the mark scrolls to the row. It does not open the section.
[Ticket 14](14-mark-a-thread-behind-a-closed-version-disclosure.md) stays `needs-triage`, and this ticket does not build it.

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
The options below do not change it. [Ticket 14](14-mark-a-thread-behind-a-closed-version-disclosure.md) owns that gap.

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

## Completion

The Buffer gives each Outdated disclosure one optional `OutdatedItemKind` in `Disclosure.outdated_kind`.
`rowMarks` reads the kind only while the section is closed.
The priority order is Draft, then unresolved Thread, then resolved Thread.
Both File sections and the Review fallback section use the existing Reply index to include hidden Draft Replies.
The `count` label still counts roots.
An expanded section gives card marks without a disclosure mark.
A track press shows the disclosure row without a Buffer change or a section expansion.
The SPEC, README, and Scroll Mark glossary entry describe the new behavior.
Ticket 14 stays unchanged.

### Red evidence

The first `test-scrollbars` run returned exit 1.
It passed 81 tests and failed three tests.

- `M30 scrollbar rowMarks marks a closed Outdated section but not a hidden Thread` expected two unresolved marks.
  The assertion found one.
- `M30 scrollbar rowMarks gives a closed Outdated section its highest hidden kind in File and Review scopes` expected one mark.
  The assertion found zero.
- `M30 scrollbar a press on an Outdated Scroll Mark shows its row and keeps the section closed` checked the cell.
  The assertion expected `unresolved_thread` and found `file_header`.

### Green evidence

`zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh test-scrollbars --summary all` returned exit 0.
All 85 scrollbar tests passed on native macOS.
The tests cover all hidden kinds, mixed priorities, root Drafts, and Draft Replies.
They check both File sections and the Review fallback section.
`M30 scrollbar rowMarks gives an expanded Outdated section card marks but no disclosure mark` checks both sections.
The press test checks the mark kind, the visible row, the unchanged Buffer rows, and the closed disclosure.

### Checks and review

Each command returned exit 0.

- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh`
- `zig fmt --check src build.zig tests`
- `python3 tools/check_agent_docs.py`
- `python3 tools/check_doc_symbols.py .`
- `python3 tools/check_diagnostics.py`
- `python3 tools/check_task_spawns.py`
- `git diff --check`

Self-review found no remaining issue in the changed code or docs.
The change adds no allocation or index entry.
The Buffer does not import `view.zig`.
The change does not alter mouse handling or the existing disclosure count.

Commit: tui: mark closed Outdated sections by hidden item kind

### Review fix

The code review found two defects.

1. A press on an Outdated mark did not always show the row.
   `pressScrollBar` centered the first row of the cell, so a crowded cell kept the row off screen.
   A press on the thumb did not scroll at all.
   Now `scroll_marks.outdatedSectionRow` names the disclosure row of a cell that shows the section mark.
   `pressScrollBar` then centers that row when the row is off screen. The section stays closed.
   `RowMark.outdated_section` marks the row mark of a closed Outdated section.
2. An expanded resolved outdated Thread gave a `●` mark.
   The root card now has `thread_resolved`, a mark state apart from the `resolved_thread` toggle state.
   `emitThreadContent` sets `thread_resolved` from the Thread, and `rowMarks` reads it. So the mark is `✓`.
   In an open Outdated section, the header stays as before. It has no resolved header text and no toggle.
   Outside an Outdated section, a resolved Thread collapses by default and its header toggles it.
   An open Outdated section shows each outdated Thread in full, so a toggle there would change the section.
   So the fix changes only the Scroll Mark.

Red evidence:

- The crowded cell press test failed at its first visible row check.
  Its name is `M30 scrollbar a press on an Outdated Scroll Mark in a crowded cell shows its row on and off the thumb`.
- The `outdatedSectionRow` test expected 35 and found null.
  Its name is `M30 scrollbar outdatedSectionRow gives the section row only where the cell shows the section mark`.
- The expanded section test expected 1 `resolved_thread` mark and found 0.
  Its name is `M30 scrollbar rowMarks gives an expanded Outdated section card marks of the real resolved state but no disclosure mark`.
- A first fix passed the resolved state as the header state. It added a toggle that did nothing.
  The same test then also checks that the header has no disclosure key and no "Resolved" text.
  That check failed red on the first fix.

Green evidence: `zt.sh test-scrollbars` passes 87 of 87 tests, and `zt.sh` returns exit 0.

[Ticket 10](10-jump-to-the-item-of-a-pressed-scroll-mark.md) gets a note about the overlap.

Commits:

- tui: show the Outdated row on a mark press and mark resolved rows
- tui: keep the Outdated header and mark a resolved Thread only
