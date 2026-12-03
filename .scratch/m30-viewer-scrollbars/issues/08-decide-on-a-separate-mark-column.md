# 08: Decide on a separate mark column

Status: resolved
Blocked by: 07
Spec: [M30 spec](../SPEC.md)

## What to decide

The user tests the Scroll Marks in the track by hand.
The user then decides whether bbr also needs a separate mark column next to the DiffPane scroll bar.
Decision 5 of the [M30 brief](../brief.md) asks for this checkpoint.

## Steps

1. Read the notes from ticket 07 on how readable the marks are in a crowded track.
2. Review a long PullRequest for at least one session with the Scroll Marks in the track.
3. Check whether the thumb style hides the mark kinds too much on thumb cells.
4. Check whether File header marks crowd out the border on a PullRequest with many Files.
5. Choose one answer:
   - Keep the track marks only.
   - Add the mark column.
   - Change the track marks, for example the glyphs or the priority, without a column.

## The selected column

The user selected the column. It takes one DiffPane content column left of the border scroll bar.
The layout tree always declares that column, and no config key turns it off.
So the geometry does not change between hit testing and paint.
[Ticket 15](15-show-the-scroll-marks-in-a-separate-mark-column.md) describes the column work.
That ticket names its enforcing tests and the rule changes.
No column work starts without that ticket.

## Decision

On 2026-12-03, the user selected the separate mark column.
The column costs one DiffPane content column, and it needs new layout work.
The thumb style on thumb cells hides the mark kind. A column shows the mark and the thumb side by side.
[Ticket 15](15-show-the-scroll-marks-in-a-separate-mark-column.md) describes the column work.
No column work starts before that ticket.

## Acceptance criteria

- [x] The user records the answer and the reason under `## Answer` in this ticket. The operator asked for a `## Decision` heading, so the answer is under `## Decision`.
- [x] If the user selects the column, a new implementation ticket exists, and the spec links it.
- [x] If the user changes the track marks, a new implementation ticket describes the change. The user did not change the track marks.
- [x] If the user keeps the track marks only, `TODO.md` records that M30 needs no mark column. The user did not keep the track marks only.
- [x] `python3 tools/check_agent_docs.py` passes after the change.

## Completion

The ticket records the decision for the mark column.
[Ticket 15](15-show-the-scroll-marks-in-a-separate-mark-column.md) is the implementation ticket, with the status `ready-for-agent`.
It grounds its proposal in `layouts.panes`, `drawReview`, `view_paint.drawScrollbar`, `Theme.scrollMarkStyle`, and `frame.hitTest`.
The M30 SPEC links ticket 15, and `TODO.md` lists it.

Checks: `python3 tools/check_agent_docs.py` passes.

Commit: `scratch: record the mark column decision and file its ticket`.

### Review fix

The code review found text that still described the decision as pending.
The section "The selected column", the M30 SPEC, and ticket 15 now say the same thing.
The column is decided, has no config key, and is always declared.

Commit: scratch: describe the decided mark column and split long ticket 15 sentences
