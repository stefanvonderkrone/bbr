# 11: Show Overview Entries as ReviewCards

Status: ready-for-agent
Blocked by: none
Spec: [M29 spec](../SPEC.md)

## Finding

The operator asked for this change during the live M29 outside check, ticket 07, on 2026-11-10.

- Each Comment, Draft, and Reply in the Comment Overview must look as it does in the DiffPane.
- An entry has a rounded border and its Title in the top border.
- A Reply has the same indentation as in the DiffPane.
- The body text wraps automatically to the width of the Comment Overview.

## Current behavior

The spec defines an Overview Entry as one row of the Comment Overview.
The row shows the author and a part of the body, and it does not wrap.

## Decisions

The operator answered on 2026-11-10.

1. An entry uses the row budget of the DiffPane, with the `[...] (enter to expand)` disclosure.
2. The first line inside the card, before the body, names the anchor context, such as the path and the line. It uses a dimmer text color than the body.
3. A context entry, the dim parent that the Comment Overview shows above a matching Reply, shows as a full card in a dim style.
4. Enter on the `[...] (enter to expand)` row or on the bottom border below it expands the card in the Comment Overview. Enter on every other row of the entry opens the DiffPane at the ReviewCard.
5. The query highlights its matches in the card body, as Buffer Search does.
6. The expanded state of a card in the Comment Overview stays separate from the DiffPane disclosure state.

## Comments

## Triage

Follow-up, not M29.
The change replaces the one-row Overview Entry of the SPEC with a full ReviewCard, wrapping, a second disclosure state, and query highlights.
It touches the listing model, the scroll unit, hit testing, and the new entries scroll bar.
Landing M29 first keeps the pull request reviewable and gives this ticket a merged base.

## Answer

The operator confirmed on 2026-12-15 that this ticket is a follow-up after M29.
