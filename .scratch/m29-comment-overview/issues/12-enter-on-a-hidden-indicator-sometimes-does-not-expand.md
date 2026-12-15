# 12: Enter on a hidden indicator sometimes does not expand

Status: ready-for-agent
Blocked by: none
Spec: [M29 spec](../SPEC.md)

## Summary

The live M29 outside check, ticket 07, found this on 2026-11-10 at commit `8e5a94a`.
Enter on a `[...] (enter to expand)` row sometimes did not expand the ReviewCard.
Other times it worked.

## Answers

The operator answered on 2026-11-10.

1. The row was in the DiffPane.
2. The cursor got there through normal navigation, not through the Comment Overview.
3. The cards were a Draft and a Draft Reply.

So the bug probably exists on `main` too. Check `main` first.

## Suspected cause

Not proved.
`review_card.hidden_indicator` is the row text.
The expand Action can depend on the row kind under the cursor.
A Draft card can map Enter to the Composer or another Draft Action before the disclosure.

## What to do

1. Reproduce with a fixture Review that has a long Draft and a long Draft Reply, on `main` and on this branch.
2. Add a Presentation test that fails before the fix.

## Comments

## Triage

Follow-up on `main`, not M29. A Presentation test reproduces the defect on `main` and on the M29 branch with the same result.
One Enter on the indicator of a Draft or a Draft Reply always expands it.
The test covered a `down` walk, an `up` walk, a Count jump, and a half page, at two widths and in both Layouts.
The defect needs two Enters on two cards before the first disclosure build lands.
Then the first card stays collapsed and only the second card expands.

Cause: `toggleDisclosure` in `src/tui/presentation.zig` builds its target from `published.disclosure_keys` and `published.expanded_disclosures`, not from the pending accepted target.
So the second target does not contain the first key.
`queueAcceptedDisclosure` then replaces the queued job, or `acceptAcceptedDisclosure` drops the in-flight job with an old `request_id`.
The fix takes the base and the add or remove choice from the pending target.

The failing test: expand Draft 10, take its build command, move to Draft Reply 11, press Enter, land the first build, settle, and expect both cards expanded.

## Answer

The operator decided on 2026-12-15 that the fix lands in its own pull request on `main`, not in the M29 pull request.
