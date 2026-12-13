# 05: Re-highlight an admitted File when its GrammarLibrary becomes ready

Status: ready-for-agent
Blocked by: 04
Spec: [M33 SPEC](../SPEC.md)

## What to build

A reviewer opens a File whose GrammarLibrary is not ready.
The File shows plain text at once.
When the GrammarLibrary becomes ready, the same File gets its Spans in place.
There is no refetch, no `pending` state, and no Refresh.
This is option A of [ticket 01](01-decide-how-a-ready-grammarlibrary-reaches-an-admitted-file.md).
Follow the SPEC section "File side state for re-highlight".

- Add `authored` and `awaiting` to `OwnedSide`, `rehighlighting` to `StoredFile`, and `ready_grammars` to `Storage`.
  `Storage.init` takes the ready set as a parameter. A `linked` build passes the full set.
- After each admission, Presentation queues the File when `enrichmentNeed` returns `rehighlight`. This covers a readiness event that arrives between the highlight and the admission.
- Replace `Storage.needsEnrichment` with `Storage.enrichmentNeed`, which returns `EnrichmentNeed`.
  Migrate every caller in `src/tui/presentation.zig` in the same change and delete `needsEnrichment`.
  The callers are the focus queue, the speculative queue, the Review Search acquisition and its `done` check, and the version select.
- Add the re-highlight request kind. Its task copies `authored` into a new `OwnedSide`, highlights it, and sanitizes it as `enrichSide` does.
- Send the re-highlight result through the Frame job:
  - `admissible` gets a re-highlight branch that finds a stale entry.
  - A Frame job with a stale re-highlight entry is dropped with no message, and Presentation requests a new Frame.
    `refuseEnrichments` is not called.
  - `Storage.stageRehighlight` swaps the side pointers, calls `destroy` on the old sides, updates `known_bytes`, bumps the revision, and calls `stageCacheEnforcement`.
    It does not use `retired`.
- Reset `rehighlighting` on each outcome: admitted, dropped, canceled, discarded by `discardQueuedSearchEnrichments` or `pauseQueuedSpeculativeEnrichment`, failed, and `OutOfMemory`.
- Add the `grammar_library` readiness event to `AppEvent`. The loader posts it through a callback that the TUI installs.
  - On `ready`, Presentation adds the Grammar to `ready_grammars`, runs the focus queue and the speculative queue, and clears the Review Search `acquired` mark of each File that now needs a re-highlight.
  - On `failed`, Presentation shows one status message per Grammar, as the SPEC section "Readiness event" says.
    For `store_noexec`, the message names the store folder. For `no_store`, it says that neither `XDG_CACHE_HOME` nor `HOME` is set.
    The message names the reason of each step that ran: the store, the Memory load, and the temp store, with the details of `Failure.foreign`.
    It makes no request of its own. The next highlight that needs the Grammar starts the next attempt.
- Code highlighting blocks in `src/tui/code_highlighting.zig` keep the `awaiting` set of their result.
  On `ready`, a ready block whose `awaiting` meets the ready set goes back to the state that queues its Highlighting.

## Check

- `zig build test` passes. Check the exit code.
- Tests use a fake Highlighter whose result sets `awaiting`. They need no GrammarLibrary:
  - A focused File admitted with `awaiting` gets new Spans after the readiness event. Its side never shows `pending`.
  - A Read Lease taken before the re-highlight still reads the old Spans and the old blob after it.
  - A Markdown host File gets the Spans of an injected Grammar after the event for that Grammar.
  - An eviction or a Refresh during a re-highlight drops the Frame job. No `.action_refused` appears, and the next Frame shows the current Storage.
  - Two readiness events for the same File queue one re-highlight, not two.
  - A canceled or failed re-highlight clears `rehighlighting`, and a later event queues the File again.
  - A File whose `awaiting` holds only Grammars that are not ready is not queued.
  - A Session made after the readiness event re-highlights a File whose result awaited that Grammar.
  - Open Review Search finishes only after the awaiting Files have their re-highlight.
  - A code block with an awaited Grammar gets Spans after the event.
  - Ten `failed` events for one Grammar with the same `Failure` show one status message. A new `Failure` shows a second one.
  - A `failed` event queues no re-highlight.
  - A readiness event that arrives before the admission of a File that awaits that Grammar still re-highlights the File after the admission.
- `tools/check_guard_mutations.py` gets an entry for the stale check in `admissible`. The entry fails when the check is removed.
- In an `embedded` build, set `XDG_CACHE_HOME` to an empty folder and open a C++ File in the TUI.
  See plain text turn into Spans. Use the `verify-bbr` control skill and record the terminal evidence.
