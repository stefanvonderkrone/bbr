# 02: Clear the Review Search input with Ctrl-U

Status: ready-for-human
Blocked by: none
Source: [M30 ticket 07, finding 5](../../m30-viewer-scrollbars/issues/07-run-the-live-m30-outside-check.md#findings)

## Problem

`Ctrl-U` does not clear the Review Search input.
In a shell and in many terminal inputs, `Ctrl-U` deletes the text before the cursor.
[Ticket 01](01-clear-an-accepted-buffer-search-query.md) reports that `Ctrl-U` in the Buffer Search input repeats the accepted query.

## What to decide

- Whether `Ctrl-U` clears every text input of bbr, such as Review Search, Buffer Search, and the List Overlays, through one shared input handler.
- The help Overlay entry for it.

## Comments

### 2026-11-16 filed

The operator filed this ticket from finding 5 of the live M30 outside check.

### 2026-12-01 triage

Status: `ready-for-human`, because the fix is a key choice.

Cause. The behavior is a deliberate key choice, not a defect.
Commit `0706b086` bound `ctrl-d` and `ctrl-u` in the Review Search context to `half_page_down` and `half_page_up`, which scroll the Results list.
`supportsContext` in `src/tui/keymap.zig` allows both Actions in `.review_search`.
The same commit moved the query clear to `ctrl-k` in the Review Search branch of `applyKey` in `src/tui/presentation.zig`.
The help Overlay in `src/tui/help.zig` lists `ctrl-k` for Review Search Input and `ctrl-u` for Buffer Search Input and the Help search.
The test "M21 authored ctrl-d and ctrl-u scroll the result list without changing Query or selection" locks the scroll keys.
So the clear key differs between the two search inputs, and `ctrl-u` scrolls the list.

Product question. In Review Search, does `ctrl-u` clear the query or scroll the Results list half a page up?

Options:

1. Keep the current keys. `ctrl-k` clears, and `ctrl-u` scrolls. Add `ctrl-k clear` to a visible hint, because Review Search shows no key hint now.
2. `ctrl-u` clears the query in every text input. In Review Search, the half-page scroll moves to `PageUp` and `PageDown`, which `src/tui/keymap.zig` already names. Keep `ctrl-k` as a second clear key.
3. `ctrl-u` clears when the query is not empty and scrolls when it is empty. This is one key with two meanings, and the user cannot predict it.

Recommended answer: option 2.
One clear key in every text input matches the shell, the Composer, Buffer Search, and the Help search.
The Results list keeps the arrow keys, `ctrl-n`, and `ctrl-p` for selection, so a page scroll on `PageUp` and `PageDown` is enough.
The cost is one changed authored test and the `ctrl-d` scroll, which then has no `ctrl-u` pair. Move `ctrl-d` to `PageDown` too.

Proposal for the agent after the answer:

- In the Review Search branch of `applyKey`, match `ctrl-u` to `editReviewSearch(.delete_all)` before the resolver.
- Remove `half_page_down` and `half_page_up` from `.review_search` in `supportsContext`, and add `page_down` and `page_up`.
- Update the Review Search Input entry in `src/tui/help.zig` and the authored scroll test.
