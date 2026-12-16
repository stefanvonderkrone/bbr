# 01: Decide how a ready GrammarLibrary reaches an admitted File

Status: resolved
Blocked by: none
Spec: [M33 brief](../brief.md)

## Problem

The brief promises Spans after the GrammarLibrary becomes ready.
Line 85 says "The Spans arrive when the GrammarLibrary is ready".
Line 202 says that the File Enrichment worker adds the Spans "as it does for content today".
Line 209 says that a ready GrammarLibrary adds the injected Spans "at the next Enrichment".

The current code has no path for this.
A File is enriched once, and its first result is final.
A File that shows plain text because its GrammarLibrary is not ready gets Spans only after a cache eviction or a Refresh.
The focused File is never evicted, so it keeps its plain text.
This limit is older than PR #33. Commit `88696013` (2026-07-11) added the `AlreadyAdmitted` check.

## Evidence

- A side without a Grammar is a finished result.
  `highlightBuiltIn` returns `.{ .spans = &.{} }` when no BuiltInGrammar matches (`src/highlight/tree_sitter_highlighter.zig:130`).
  `enrichSide` stores it as `.ready` (`src/tui/file_enrichment.zig:411`), and `projectSide` sets the status `.ready` (`src/tui/file_enrichment.zig:931`).
- Presentation never asks for a second Enrichment of that File.
  `sideNeedsEnrichment` is true only for `.pending` (`src/tui/file_enrichment.zig:1004`).
  Every queue site in `src/tui/presentation.zig` checks `needsEnrichment` first.
  The focus check does it at lines 13134, 13143, 13150, and 13155.
  The Review Search acquisition does it at lines 9309 and 9328.
  The version select checks `versionNeedsEnrichment` at line 13528, which also tests for `.pending`.
- The Storage rejects a second result for the File.
  `checkAdmission` returns `error.AlreadyAdmitted` when a side holds content or a fetch failure (`src/tui/file_enrichment.zig:695`).
  `stageAdmission` calls it (`src/tui/file_enrichment.zig:700`), and `admit` calls `stageAdmission` (`:686`).
- Presentation treats that error as a refused build, not as new Spans.
  `admissible` returns false on `AlreadyAdmitted` (`src/tui/presentation.zig:4559`).
  The caller then calls `refuseEnrichments` (`src/tui/presentation.zig:10650`).
  It shows `.action_refused` unless every refused File is speculative (`src/tui/presentation.zig:11063`).
- Cache eviction is the only way back to `.pending`.
  `stageCacheVictims` sets a content side to `.pending` through `retainedTerminalSide` (`src/tui/file_enrichment.zig:960` and `:1050`).
  It never evicts a focused or leased File (the assertion at `:962`).
  The configured cache keeps 256 MiB of inactive Files by default (`default_inactive_file_cache_max_bytes`, `src/tui/config.zig:25`).
  So an inactive File gets Spans again only after its eviction and a later visit.
  The File that the reviewer reads keeps its plain text.

Measured on 2026-11-17 with a temporary test, not committed.
The test admitted a content result with no Spans for File 0, and then a second result.
`needsEnrichment(0)` was false, and the second `admit` returned `error.AlreadyAdmitted`.

## Options

The operator decides. The agent does not choose.

| Option | What changes | Cost |
| --- | --- | --- |
| A. Re-highlight an admitted File | A new side state, such as "content without its Grammar", makes `needsEnrichment` true again when the GrammarLibrary becomes ready. A re-highlight request reuses the retained blob and needs no fetch. The single queued Enrichment rebuild replaces the File's Spans through a new Storage operation that retires the old side, as `stageCacheVictims` does. | The most code. It adds a Storage transition, a request kind, and a readiness event from the GrammarLibrary loader to Presentation. A Read Lease on the old side must stay valid. The Buffer rebuild and Review Search must accept new Spans for the same blob. A focused File gets Spans without a refetch. |
| B. Reload the File when its GrammarLibrary becomes ready | The readiness event resets each File of that language to `.pending`, also a focused File. The normal Enrichment path then fetches and highlights it again. | Less code than A, but a new reset path for focused and leased Files, because eviction cannot reset them. Each File is fetched again. A remote Review pays the Bitbucket requests again. Between the reset and the new result, the File shows its pending state, so the reviewer can see a flicker. |
| C. Wait for the GrammarLibrary before the first admission | `enrichSide` waits for the download, the check, and the load before it highlights. A failed download gives plain text, as today. | The least Presentation code. The content of the File, its Whole File gaps, and Review Search over it wait for the download. A side task holds its worker while it waits. With at most 4 speculative Files and the active File (`src/tui/presentation.zig:6095`), a slow download delays the other Files too. |
| D. Accept plain text until an eviction or the next Session load | Nothing in the Enrichment path changes. The brief changes lines 85, 202, and 209 to say that the Spans come after a cache eviction or at the next Session load, such as a Refresh. | No code. The first Review of a new language shows plain text for that File until its eviction. The focused File keeps plain text for the whole Session. The reviewer must refresh to see its Spans. |

An injected GrammarLibrary has the same limit, because the host File is already admitted with its host Spans.
Each option must also cover that case.

## Comments

Operator decision, 2026-12-13: option A.
A File that was admitted without its GrammarLibrary is highlighted again in place when the GrammarLibrary becomes ready.
The re-highlight reuses the retained blob and needs no fetch.
A focused File gets its Spans without a refetch and without a pending state.
An injected GrammarLibrary uses the same path: the host File is highlighted again when the injected GrammarLibrary becomes ready.
The brief lines 85, 202, and 209 stay as written, and the M33 work must build this path.
