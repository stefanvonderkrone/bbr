# 01: Clear an accepted Buffer Search query

Status: resolved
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

## Decision

On 2026-12-03, the user selected option 2.
A new Action, `clear_buffer_search`, clears the accepted Buffer Search.
It removes the accepted query, its highlights, and its hit Scroll Marks.
The Command Palette entry is "Clear Buffer Search", and the default chord is `g /`.
No current key changes.
After the clear, `n` and `N` do nothing until the next accepted query.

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

## Completion

The `clear_buffer_search` Action clears the accepted query, highlights, and hit Scroll Marks.
The default chord is `g /`.
The Command Palette lists "Clear Buffer Search".
The help Overlay lists the Action in Search.
No current key changes.
The Action closes search-revealed disclosures through the existing restore build.
The Action also invalidates older search disclosure builds.
After a clear, `n` and `N` move no cursor.
The README and the Presentation glossary describe the new input.

The regression test is `M21 kernel g slash clears accepted Buffer Search highlights marks and traversal`.
The test accepts a query through the key path.
It checks highlights, projected hit Scroll Marks, restored disclosures, and traversal after `g /`.
It also accepts a new query and clears that query through the Command Palette.
Before implementation, `after.search_ranges.len` failed with `expected 0, found 1`.
The red run passed 196 tests and failed this test.
After implementation, all 197 search-kernel tests pass.

The first full run found one configuration fixture that unbinds every `g` chord.
The fixture now also unbinds `clear_buffer_search`.
The final full run passes all 1877 tests across 69 build steps.
The tests run natively on Apple Silicon macOS with the `native-macos.15.0` target.

All check commands exit with code 0:

- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh test-search-kernel --summary all`.
- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh`.
- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh test --summary all`.
- `zig fmt --check src build.zig tests`.
- `python3 tools/check_agent_docs.py`.
- `python3 tools/check_doc_symbols.py .`.
- `python3 tools/check_diagnostics.py`.
- `python3 tools/check_task_spawns.py`.
- `git diff --check`.

The code review checked ownership cleanup, stale build rejection, disclosure restoration, key conflicts, and help generation.
The review found no remaining issue.

Commit: tui: add an action to clear accepted Buffer Search

### Review fix

The code review found three defects. A later review showed that item 2 was wrong.

1. The Command Palette title was lowercase. The title is now "Clear Buffer Search", in Title Case like the other entries.
   The test "M21 kernel g slash clears accepted Buffer Search highlights marks and traversal" failed red on the old title.
2. Withdrawn. The finding said that `g /` makes `g` a Leader. But `gg`, `gf`, `ga`, `gc`, `gn`, and `gC` already made `g` a Leader.
   So `g /` adds no new conflict, and the README sentence about it is removed.
3. The three glossary sentences now sit in the Buffer Search definition, before `_Avoid_`.

Commit: tui: title the Clear Buffer Search entry and document its Leader
