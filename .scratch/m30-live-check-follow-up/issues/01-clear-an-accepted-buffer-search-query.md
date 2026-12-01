# 01: Clear an accepted Buffer Search query

Status: ready-for-human
Blocked by: none
Source: [M30 ticket 07, finding 2](../../m30-viewer-scrollbars/issues/07-run-the-live-m30-outside-check.md#findings)

## Problem

No input clears an accepted Buffer Search query.
`/`, `Ctrl-U`, and `Enter` repeat the accepted query. `Esc` and a motion keep the highlights.
The hit Scroll Marks follow the highlights, as the M30 SPEC asks, so they stay too.
Only a query with no hits removes the marks and the highlights.

## What to decide

- Which input clears the query, its highlights, and its marks. Candidates are `Esc` in the DiffPane, an empty accepted query, or a separate Action.
- Whether `n` and `N` still work after a clear, or need a new query.
- The help Overlay entry and the Keymap Action for it.

## Comments

### 2026-11-16 filed

The operator filed this ticket from finding 2 of the live M30 outside check.

### 2026-12-01 triage

Status: `ready-for-human`, because the fix changes an M21 product decision.

Cause. The behavior is the M21 design, not a defect.
[M21 ticket 02](../../m21-buffer-review-search/issues/02-define-buffer-search-interaction.md) says that `ctrl-u` clears the query input and that an empty `Enter` reuses the prior accepted query.
User story 36 of the [M21 spec](../../m21-buffer-review-search/SPEC.md) asks for that reuse.
In `src/tui/presentation.zig`, `acceptBufferSearch` calls `traverseBufferSearchBy` when the input query is empty, and it keeps `accepted_query` and `accepted_batch`.
No other path sets `accepted_query` to null while the Session lives.
`Esc` in the DiffPane is bound to `clear_selection` in `src/tui/keymap.zig`.
With no Selection, `clear_selection` in `applyAction` sets `buffer_search.status_visible` to false.
So that `Esc` hides the Buffer Search count, and it keeps the highlights and the hit Scroll Marks.
A motion clears only the active Search Occurrence, as M21 asks.
So bbr has no Action that drops the accepted query.

Product question. Which input drops the accepted query, its highlights, and its hit Scroll Marks?

Options:

1. `Esc` in the DiffPane, when no Selection is active. This is one key, and `Esc` already clears the Selection there.
   This option changes the current `Esc`, which now hides only the count.
   A user who presses `Esc` twice to end a Selection loses the highlights at the second `Esc`.
2. A new Action, `clear_buffer_search`, in the Command Palette and the help Overlay. It has no default key or a free two-key chord. It changes no current key.
3. An empty `Enter` clears the query. This breaks M21 user story 36, so `/` then `Enter` no longer repeats the search.

Recommended answer. Option 2, with the Command Palette entry "clear Buffer Search" and the default chord `g /`.
It keeps M21 and every current key.
After the clear, `n` and `N` do nothing until the next accepted query.
`traverseBufferSearchBy` in `src/tui/presentation.zig` returns at once when `accepted_batch` is null.
So the keys move no cursor and show no status message.
The agent must check that `g /` is free in `src/tui/keymap.zig`. `validateBindings` rejects a prefix conflict.

Proposal for the agent after the answer:

- Add `clear_buffer_search` to the `Action` enum in `src/tui/action.zig`.
- In `src/tui/keymap.zig`, add the Action to the `.search` arm of the exhaustive `helpSection` switch.
  Allow it in the `.diff` arm of `supportsContext`.
  Add the `g /` row to `default_bindings`, with its help text.
- Add a row to the curated `CommandPalette.commands` in `src/tui/list_overlay.zig`.
  Its `comptime` check fails when `supportsContext` allows the Action in no Pane context.
- In `applyAction` in `src/tui/presentation.zig`, free `accepted_query`, `accepted_batch`, `accepted_ranges`, and `accepted_navigation_rows`.
  Set `active` to null, and set `status_visible` back to true.
  Queue the disclosure build that the cancel path uses, so the revealed disclosures close.
- Add a Presentation test that accepts a query and runs the Action.
  The test checks that the projected hit Scroll Marks and the highlights are empty, and that `n` moves no cursor.
