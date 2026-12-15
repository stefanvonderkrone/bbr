# 02: Clear the Review Search input with Ctrl-U

Status: resolved
Blocked by: none
Source: [M30 ticket 07, finding 5](../../m30-viewer-scrollbars/issues/07-run-the-live-m30-outside-check.md#findings)

## Problem

`Ctrl-U` does not clear the Review Search input.
In a shell and in many terminal inputs, `Ctrl-U` deletes the text before the cursor.
In the Buffer Search input, `Ctrl-U` clears the query. [Ticket 01](01-clear-an-accepted-buffer-search-query.md) reports that `Enter` then repeats the accepted query.

## What to decide

- Whether `Ctrl-U` clears the Review Search query, as in Buffer Search and the Help search.
- The help Overlay entry for it.

## Decision

On 2026-12-03, the user selected option 2.
In Review Search, `ctrl-u` clears the query, as in a shell and as M21 SPEC user story 40 asks.
`ctrl-k` stays a second clear key.
`PageUp` keeps the half-page scroll up. `PageDown` and `ctrl-d` keep the half-page scroll down.
The two authored tests, the help Overlay text in `src/tui/help.zig`, and each key hint change with it.

## Comments

### 2026-11-16 filed

The operator filed this ticket from finding 5 of the live M30 outside check.

### 2026-12-01 triage

Status: `ready-for-human`, because the fix is a key choice.

Cause. The behavior is a deliberate key choice, not a defect.
Commit `0706b086` bound `ctrl-d` and `ctrl-u` in the Review Search context to `half_page_down` and `half_page_up`, which scroll the Results list.
`supportsContext` in `src/tui/keymap.zig` allows both Actions in `.review_search`.
`PageDown` and `PageUp` are bound to the same two Actions, so they also scroll the Results list.
`ctrl-f` and `ctrl-b` are bound to `page_down` and `page_up`, which `.review_search` does not allow.
The same commit moved the query clear to `ctrl-k` in the Review Search branch of `applyKey` in `src/tui/presentation.zig`.
The help Overlay in `src/tui/help.zig` lists `ctrl-k` for Review Search Input.
It lists `ctrl-u` for Buffer Search Input and the Help search.
Two tests in `src/tui/presentation.zig` lock `ctrl-u` as a scroll key:

- "M21 authored ctrl-d and ctrl-u move selection with the result list without changing Query" checks that `ctrl-u` moves the list and the selection up.
- "M21 authored ctrl-d scrolls File states before the Query has matches" checks that `ctrl-u` scrolls the list back with an empty query.

So the clear key differs between the two search inputs, and `ctrl-u` scrolls the list.

Each text input has its own branch in `applyKey`, and no shared input handler exists.
In the Buffer Search input and the Help search input, `ctrl-u` clears the query.
In the Composer, `ctrl-u` erases to the start of the line.
The List Overlays have no `ctrl-u` branch.
This ticket changes Review Search only.

Product question. In Review Search, does `ctrl-u` clear the query or scroll the Results list half a page up?

Options:

1. Keep the current keys. `ctrl-k` clears, and `ctrl-u` scrolls. Add `ctrl-k clear` to a visible hint, because Review Search shows no key hint now.
2. `ctrl-u` clears the query in Review Search, as in Buffer Search and the Help search. In Review Search, `PageUp` keeps the half-page scroll up. `PageDown` and `ctrl-d` keep the half-page scroll down. Keep `ctrl-k` as a second clear key.
3. `ctrl-u` clears when the query is not empty and scrolls when it is empty. This is one key with two meanings, and the user cannot predict it.

Recommended answer. Option 2.
Then `ctrl-u` clears the query in all three search inputs, as in a shell.
`PageUp` already scrolls the Results list half a page up, so the list keeps every scroll direction.
The arrow keys, `ctrl-n`, and `ctrl-p` still move the selection.
The cost is two changed authored tests.
`ctrl-d` also loses its `ctrl-u` pair, but `PageDown` and `PageUp` stay a pair.

Proposal for the agent after the answer:

- In the Review Search branch of `applyKey`, match `ctrl-u` to `editReviewSearch(.delete_all)` before the resolver, next to `ctrl-k`.
- Keep `half_page_down` and `half_page_up` in `.review_search` in `supportsContext`.
  Then `PageUp`, `PageDown`, and `ctrl-d` keep their scroll, and only `ctrl-u` changes.
- Update the Review Search Input entry in `src/tui/help.zig`.
- In the two authored tests, scroll up with `PageUp`, and check that `ctrl-u` clears the query.

## Completion

On 2026-12-03, the Review Search key handler changed in `src/tui/presentation.zig`.
The handler reads `ctrl-u` before the Keymap resolver and calls `editReviewSearch(.delete_all)`.
The handler keeps `ctrl-k` as a second clear key.
The Review Search Input help entry in `src/tui/help.zig` lists both clear keys.
The Keymap keeps `half_page_down` and `half_page_up` in the `.review_search` context.
Thus `PageUp` scrolls half a page up.
`PageDown` and `ctrl-d` scroll half a page down.

The two authored tests now use these names:

- `M21 authored ctrl-d and PageUp scroll Results while ctrl-u and ctrl-k clear the Query`.
- `M21 authored ctrl-d and PageUp scroll File states before the Query has matches`.

The tests dispatch keys through Presentation and read the visible Query, selection, and list scroll.
The first test also checks that `ctrl-k` clears a new non-empty Query.
Both tests scroll up with `PageUp`.

The test edits preceded the handler change.
The red run of `test-authored-search` exited 1 with 47 passes and one failure.
The first test failed at `testing.expectEqualStrings("", presentation.projection().review_search.?.query)`.
The assertion expected an empty Query but read `"needle"` after `ctrl-u`.
After the handler change, the green run exited 0 with 48 passes.

All commands below exited 0 on native aarch64 macOS:

- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh test-authored-search --summary all` passed all 48 tests.
- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh` passed the full test gate.
- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh test --summary all` passed 1,877 tests and all 69 steps.
- `zsh /private/var/folders/dq/11fgn5lj5l539gh02ty2qjv40000gn/T/opencode/zt.sh --summary all` passed the build.
- `zig fmt --check src build.zig tests` passed.
- `python3 tools/check_agent_docs.py` passed.
- `python3 tools/check_doc_symbols.py .` passed.
- `python3 tools/check_diagnostics.py` passed.
- `python3 tools/check_task_spawns.py` passed.

The key-text search covered `README.md`, `src/tui/help.zig`, `src/tui/*.md`, and `docs`.
Only the Review Search Input help entry needed a text change.
The other `ctrl-u` scroll references describe Pane motions or Help outside its search input.
The code review found no other required change.
The review confirmed that the handler keeps the existing clear action and the Keymap scroll actions.
The `advisor` tool and the `deslop` skill were not available.

Commit: tui: clear Review Search query with ctrl-u
