# Error handling

## Record a failure once

[ADR-0014](../../../docs/adr/0014-a-failure-is-recorded-once-and-error-reported-marks-it.md) holds the rule and its reasons. In code:

- Propagate with `try` inside a module.
- When the function has no new evidence to add, return the error and record nothing. The boundary records it once.
- When a client that the boundary branches on has evidence that the error name drops, such as an HTTP status or a Git exit code, call `Handle.note` with a `diagnostic.Leaf` for that error and return the error.
  `note` records nothing. `Handle.record` puts the evidence into the boundary's one record of the same error.
  A concurrent fan-out gives each task its own slot (`Handle.withLeaf`), because a slot has one writer at a time.
- At a boundary, give `error.Reported` its own prong that records nothing. Record every other error once.
  `Handle.record` drops `error.Reported`, so the prong keeps the name `Reported` out of the message, not out of the file.
  Then restore state or show the failure.
  The boundaries are worker task entry points, Presentation event and command handlers, CLI `main` through `exitFailure`, and the SQLite seam `SqliteStore.native`.
  The HTTP, Bitbucket, and Git clients are not boundaries. They return the typed error and record nothing.

`error.Reported` drops the name of the cause, and the diagnostic file is off by default.
Before you call `fail`, find the boundary above the site.
If that boundary prints `@errorName(err)` or branches on the error name:

- On a CLI path, call `bbr.cli_failure.fail` with the message writer and its arguments.
  The helper records the cause before the message and returns `error.Reported`.
  A failed stderr write gets one separate record with its native cause.
  The helper stops output after that failure and never retries the message.
  The leaf has the most context for the message.
  At a translation site, the message names the leaf cause and the translated meaning.
- On a TUI path, the site cannot print. Return the plain error without a record, and the boundary records it once.

`tools/check_diagnostics.py` checks error drops and handlers that record a failure before returning an error.

## Error checks and native causes

`tools/check_error_comparisons.py` checks error comparisons, and `tools/check_diagnostics.py` checks named cancellation prongs at direct sleep/await catches.

Return `error.Canceled`, call `io.recancel()`, or use `unreachable` under `io.swapCancelProtection(.blocked)`.
`std.Io.sleep` and `Group.await` return only `error.Canceled`, so an `else` prong does not compile on those calls.

For native read and write causes behind interface errors, see [Standard library](stdlib.md#collections-and-writers).
