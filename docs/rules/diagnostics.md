# Diagnostics rules

This document holds the checked rules for a `catch`, an error return, an error comparison, a failure record, diagnostic evidence, and a task spawn. The parts that no check covers are in [`CODING_STANDARDS.md`](../../CODING_STANDARDS.md).

[ADR-0014](../adr/0014-a-failure-is-recorded-once-and-error-reported-marks-it.md) gives the reasons for the record-once design. [Diagnostic logging](../diagnostic-logging.md) describes the Sink, the record fields, and the evidence owners.

## A CLI failure message goes through cli_failure.fail

A CLI site that records a failure and prints its message uses `bbr.cli_failure.fail`. The helper records the cause through `fail` first and keeps its `error.Reported` result. Then it prints the message and returns that result, so a failed write cannot drop the record. When the stderr write fails, the helper records that failure once with its native cause. Then it stops output without a second flush and returns `error.Reported`.

Enforcement: `tools/check_diagnostics.py` rejects a direct `.fail` call in production `src/main.zig`, `src/completion.zig`, and `src/api/`. It also rejects one in `validateQuery` and `failTranslated` in `src/highlight/user_grammar.zig`. The `diagnostics` tests in `src/api/cli.zig` refuse stderr writes at the API boundary. `tests/record_once_cli_test.py` refuses stderr writes through the real CLI and reads exactly one original cause and one `NotOpenForWriting` record for each API, grammar, and completion failure. `zig build test` runs them.

## The record count ignores a fallback and an early return

A negative numeric fallback after a record is not an error return. An error return before a record is not a record before a return. So neither form counts against the rule in [A failure has one record](#a-failure-has-one-record).

Enforcement: `tools/check_diagnostics.py` checks only the returns after each record, and it keeps switch prongs in source order. `zig build test` runs it.

## A task wrapper receiver is the diagnostics module

A task spawn goes through `diagnostics.concurrent` or `diagnostics.selectConcurrent` (see [A task gets its slot by pointer](#a-task-gets-its-slot-by-pointer)). The receiver of that call is the whole chain `diagnostics` or `bbr.diagnostics`. A top-level declaration in the file must make it the `diagnostics` module, in one of these forms:

- `const diagnostics = @import("diagnostics.zig")`, with any `../` prefix.
- `const diagnostics = @import("bbr").diagnostics`.
- `const bbr = @import("bbr")`.
- `const diagnostics = bbr.diagnostics`, but only beside `const bbr = @import("bbr")`.

Zig rejects a local that shadows a top-level name, so that declaration names the receiver in the whole file. A receiver such as `task_diagnostics`, a parameter named `diagnostics`, or a field `self.diagnostics` is not the wrapper. A call chain can break before each `.`.

Enforcement: `tools/check_task_spawns.py` reads the whole receiver chain before each `.concurrent(`, `.selectConcurrent(`, and `.async(` call, and the top-level declarations of the file. `zig build test` runs it.

## A merged record keeps the boundary error and the leaf cause

A record that merges leaf evidence keeps the typed error of the boundary in `boundary_error` and the leaf cause in `cause`.

Enforcement: the test "diagnostics the api boundary record holds the leaf evidence of a Bitbucket failure" in `src/api/cli.zig` checks both `MalformedResponse` and the JSON parse error. `zig build test` runs it.

## An optional Git config lookup has its own slot

An optional Git config lookup uses its own evidence slot. A fallback discards its evidence. A cancellation or an allocation failure moves its evidence to the slot of the caller and propagates.

Enforcement: the `diagnostics Git metadata fallbacks` tests in `src/git/client.zig`, run by `zig build test`.

## Paged list cleanup joins before it records

Paged list cleanup joins the workers first. Then it records each unconsumed Slot error once and frees the Slot.

Enforcement: the test "diagnostics coordinator allocation failures keep every joined page failure record" in `src/bitbucket/client.zig` checks the HTTP record count after an allocation failure. `zig build test` runs it.

## Evidence uses Context and Cause and the Sink writes it

Diagnostic evidence uses `diagnostic.Context` and `diagnostic.Cause`. Evidence holds no strings and no pointers. The process-owned `diagnostics.Sink` writes it. No code writes a failure through the standard log or the legacy Submission log.

Enforcement: the `assertSafe` checks in `src/diagnostic.zig` reject strings and pointers in context and causes. `tools/check_diagnostics.py` rejects standard-log bypasses and the legacy Submission log. `zig build test` runs them.

## A CLI error exit goes through exitFailure

A CLI error exit in `src/main.zig` calls `exitFailure` with its cause and `@src()`. `exitFailure` records every cause except `error.Reported` and exits with status 1.

Enforcement: `tools/check_diagnostics.py` rejects `std.process.exit` outside `exitFailure` in `src/main.zig`. `zig build test` runs it.

## A SQLite result goes through SqliteStore.native

A SQLite exec, prepare, step, reset, bind, or finalize result passes through `SqliteStore.native` before conversion or disposal. The wrapper can open on an earlier line and can use any receiver.

Enforcement: `tools/check_diagnostics.py` checks each result call in `src/persist/sqlite_store.zig` against its enclosing expression. `zig build test` runs it.

## A recording function takes a required Handle

A function that records diagnostics takes a required `diagnostics.Handle` parameter. No `XWithDiagnostics` function sits beside an `X` that passes a silent `.{}`. Only tests and benchmarks pass `.{}`.

Enforcement: `tools/check_diagnostics.py` rejects each production `fn` whose name ends in `WithDiagnostics`. `zig build test` runs it.

## A catch captures and records its cause

A production `catch` captures its cause (`catch |err|`) and records it through a `diagnostics.Handle` or `Presentation.reportFailure`. An expected outcome, such as a cache miss, can drop the cause. The one sanctioned drop names each dropped error in a switch prong and has no `else` prong:

```zig
catch |err| switch (err) {
    error.X => fallback,
}
```

A handler that discards the capture with `_ = err;` is a drop. An `else` prong is a drop when its handler neither records nor returns the cause.

Enforcement: `tools/check_diagnostics.py` counts the drops in each production file and fails when a count differs from `tools/diagnostic_catch_baseline.txt`. A new drop fails. A removed drop fails until the baseline goes down. `python3 tools/check_diagnostics.py --write-catch-baseline` rewrites the file. `zig build test` runs the check.

## A failure has one record

Code records each failure exactly once. Inside a module, code uses `try`. A site that records a failure and must still fail upward returns `diagnostic.fail(phase, cause, @src())`. `Handle.fail` records the Failure and returns `error.Reported`, and the callers above keep `try`.

A `catch` handler never records its cause and then returns the capture or another plain error. An `errdefer |err|` never records. [ADR-0014](../adr/0014-a-failure-is-recorded-once-and-error-reported-marks-it.md) gives the reasons.

Enforcement: `tools/check_diagnostics.py` counts each production `catch` or `errdefer` handler that records and then returns an error. A record through a same-file void helper that receives the captured cause also counts. A return of nothing, a literal, `null`, a function call, `try`, or `error.Reported` does not count. A record and a return in different prongs of a `switch` on the capture do not count. The check fails when a per-file count differs from `tools/diagnostic_record_baseline.txt`. That file lists no file, so every new site fails. `python3 tools/check_diagnostics.py --write-record-baseline` rewrites it. The `diagnostics` tests in `src/diagnostics.zig` and `src/highlight_record_once_test.zig` check `Handle.fail`. `zig build test` runs them.

## A boundary records every error except error.Reported

A boundary records every error except `error.Reported` once. Then it restores state or shows the failure. These are the boundaries:

- Worker task entry points.
- Presentation event and command handlers.
- CLI `main`, through `exitFailure`.
- The SQLite seam `SqliteStore.native`.

`Handle.record` drops a Failure whose cause is `error.Reported`, so a boundary that records it writes no second record. A boundary that maps errors to user messages names `error.Reported` in its own prong.

In Presentation, `failMaintenance` and `failDroppedInput` write the one record of a failed queue. A failed queue of a Review Search destination has its one record from `reviewSearchAllocationFailed`. A failed queue of a card destination has its one record from the `.dropped` failure of `failCardDestination`. [Maintenance work keeps the shown message](../../CODING_STANDARDS.md#maintenance-work-keeps-the-shown-message) and [A dropped user input shows its failure](../../CODING_STANDARDS.md#a-dropped-user-input-shows-its-failure) say which message each shows.

Enforcement: `Handle.record` in `src/diagnostics.zig` drops `error.Reported` in every build. `Sink.record` is private, so no record reaches the Sink another way. `SqliteStore.native` returns an error union, so a plain SQLite error after a recorded result does not compile. The `diagnostics` tests in `src/diagnostics.zig`, `src/tui/presentation.zig`, `src/tui/presentation_runtime.zig`, `src/tui/app.zig`, `src/api/cli.zig`, `src/main.zig`, and `src/bitbucket/client.zig` read exactly one record per failure at each boundary kind. So do `tests/record_once_cli_test.py`, `tests/config_load_cli_test.py`, and `tests/store_message_cli_test.py`. `zig build test` runs them.

## An out_of_memory message has a record

Code in `src/tui/` records the cause before it shows `out_of_memory`. An Action that fails at once calls `failAction` with its operation and phase. A dropped user input calls `failDroppedInput`. Maintenance work calls `failMaintenance`. Code that shows another message for the same cause calls `reportFailure` before the message. A failure that a worker boundary recorded needs no second record. `recordFailures` records it before Presentation shows the message. Examples are a failed Buffer build and a failed file enrichment. A completion handler shows such an `out_of_memory` through `showWorkerFailure`. That call takes a `RecordedFailure`, the proof that the worker boundary recorded the failure. `recordFailures` in `src/tui/presentation_runtime.zig` puts it in the `worker_record` field of the completion when it records the `evidence`. Today `SessionLoaded` and `FileEnrichmentCompleted` carry it. A completion without the token did not pass the worker boundary, so its handler records the failure itself.

A site is an `.out_of_memory` value or a use of a wrapper. The value can have a type name, as in `ReplacementError.out_of_memory`. A name in a prong pattern, such as `.out_of_memory =>` or `.out_of_memory, ActionError.too_long =>`, is not a site. A value after `=>` is a site, also when the next prong pattern follows it. A function is a wrapper when the file uses it and it has a site without a record. It must also return an `ActionError` or have a body of one statement with no block. Each use of a wrapper is a site. The body of the wrapper is not a site.

A record is a `reportFailure` call, a `.failure` or `.record` call, or a `Failure.capture` that code stores as `evidence`. The receiver of a `.failure` or `.record` call can be a call result, as in `_ = bb.diagnostic.withLeaf(outcome.leaf).failure(…)`. A call of a void function that takes an `anyerror` cause and records on every path is also a record. Examples are `failAction`, `failDroppedInput`, and `failMaintenance`. When the file declares the name more than once, as in two structs, each declaration must record. A record in the function body must cover the end of the body by the coverage rule below. So `settleMaintenance` is not a record, because it records only when its outcome is an error. A `return` before that record in the body also stops the function from being a record. Examples are `if (self.off) return;` and `x orelse return;`. A `defer` record is not a record. In a block that shows the message, it runs after the message.

A record covers a later site in its block or its switch prong. A record in a prong that names `error.OutOfMemory` also covers the sites after its `switch`. The prong can name other errors too. A record that runs only on a branch of its statement covers the rest of that branch.

Enforcement: `tools/check_diagnostics.py` fails on each site without a record in `src/tui/`. The compiler rejects a `showWorkerFailure` call without a `RecordedFailure`. But Zig coerces `undefined` to the token. So the check exempts the sites of a `showWorkerFailure` call only for a bound token. The function binds that name from a completion. One binding is `if (x.worker_record) |name|`, and the call is in its branch. The other binding is `const name = x.worker_record orelse return`. A `break`, a `continue`, or a block that ends in one of them also works. The call is in the same block or a nested block. Zig forbids a second name that shadows it there. A safe build also asserts the seal value in `showWorkerFailure`. Zig has no private fields, so a convention and a check guard the token. Only `sealRecordedFailure` in `src/tui/presentation_runtime.zig` makes one. The check allows the name `RecordedFailure` in three places only. These are its declaration and the return type of `sealRecordedFailure`. The third place is the type of the parameter of `showWorkerFailure` or of a `worker_record` field. That field has no default other than `null`. A parameter of another function could take `undefined` from its caller, so the check rejects it. So it rejects a literal, a `var` or `const` of the type, an alias, a cast, and a zeroed value. It also rejects each other function that returns the type. It allows a write of `.seal` only once, in `sealRecordedFailure`. It rejects a call of `sealRecordedFailure` outside `src/tui/presentation_runtime.zig` and a `pub` sealer. In that file it allows one call, in `recordFailures`. A `record` call that runs each time its block runs must come before it in that block. It rejects a write of a `worker_record` field with another value than `null` or a new seal. Examples are `undefined` and a copy of another token. It reads every file under `src/`, test blocks included. It also rejects a discarded result of `recordFailures` in production code, because the token is in the returned input. There only an External Edit completion, which carries no token, can discard it. A `test` block can discard it. The check cannot see a zeroed or `undefined` value of a struct that holds a token field. The seal assertion catches such a token only in a safe build. It also allows a token from one completion to show the failure of another completion. A review must catch those. The token also cannot tell a worker failure from an allocation failure of Presentation inside the same completion handler. Such a failure calls a recording helper, such as `reportFailure`, `failAction`, `failDroppedInput`, or `failMaintenance`, and not `showWorkerFailure`. A site inside the parentheses of a `showWorkerFailure` call with a bound token is not a site. The check does not follow a call into a function that is not a wrapper. The check matches a helper call by name and not by receiver. It reads only the declarations in the same file. So a call to a same-named function in another file also counts as a record. This is true even when that function records nothing. A function that records in each branch of an `if`, such as `dropEnrichments`, is not a record. A failed Buffer build shows `buffer_build_failed`, so it has no site. `tests/check_diagnostics_test.py` tests the check, also with each kind of forged token that it rejects. The tests "diagnostics a failed File Enrichment from the worker boundary shows out_of_memory with exactly one record" and "diagnostics a failed Session load from the worker boundary shows out_of_memory with exactly one record" read one record in the Sink and none from Presentation. These tests also fail when a boundary drops the token. The test "diagnostics a fatal File Enrichment failure from the worker boundary has exactly one record" fails too. The test "diagnostics deliver seals each recorded worker failure for its handler" covers `deliver`. The test "diagnostics a Session load that cannot launch for lack of memory has one record from the command drain" covers `dispatchLaunchFailure`. The `diagnostics` tests in `src/tui/presentation.zig` that call `sweepActionAllocations` fail each allocation of an Action in turn. They read one record with the operation and the phase of each failure. `zig build test` runs them all.

## A failed Buffer build has its record from the worker boundary

A failed Buffer build carries its cause as `evidence` in the `DisclosureBuild`.
`recordFailures` in `src/tui/presentation_runtime.zig` writes the one record of that evidence.
`deliver` calls it for a worker result before it posts the completion.
For a launch failure, the command drain in `src/tui/app.zig` calls `dispatchLaunchFailure`, which calls it.
So `acceptBufferDisclosure` writes no record for a failed build of any kind. It only shows the message.

Enforcement: the tests "diagnostics a failed Buffer build has one record from the worker boundary" and "diagnostics a failed Buffer build launch has one record from the command drain" in `src/tui/presentation_runtime.zig` read exactly one record in the Sink and no report command from Presentation. They fail when `recordFailures` skips the evidence, when `dispatchLaunchFailure` skips `recordFailures`, and when Presentation writes a second record. `zig build test` runs them. The drain needs a terminal, so they do not run it. They do not see a drain that stops calling `dispatchLaunchFailure`.

## A client notes leaf evidence in the boundary slot

The HTTP, Bitbucket, and Git clients are not boundaries. Their callers branch on the error name, so the clients return the typed error without a record. A client notes the evidence that only it has through `Handle.note` in the slot of the boundary. Examples are the HTTP status, the transport phase, the JSON parse error, the page, and the Git termination. `Handle.record` puts that evidence into the one record of the same error.

The boundary frame owns the slot through `Handle.withLeaf`. `main` owns the CLI slot. The `PresentationSinkContext` of each TUI worker owns the slot of that worker.

Enforcement: the `diagnostics` tests in `src/diagnostics.zig`, `src/api/cli.zig`, `src/tui/presentation_runtime.zig`, `src/bitbucket/client.zig`, `src/tui/session.zig`, `src/tui/file_enrichment.zig`, and `src/tui/app.zig` read the leaf evidence in the one record. So do the evidence checks in `tests/record_once_cli_test.py` and `tests/git_launch_cli_test.py`. `zig build test` runs them.

## A task gets its slot by pointer

A concurrent fan-out of one client gives each task its own slot by pointer. The task binds the slot with `withLeaf`. After the join, the fan-out moves the slot of the returned failure to the parent with `Handle.adopt`.

Every production task starts through `diagnostics.concurrent` or `diagnostics.selectConcurrent`. No task argument holds a `Handle` that carries a slot.

The slot strip makes this rule true in every build mode. It is not a check, because it rejects nothing. The two wrappers copy the task arguments. In the copy, the strip sets `leaf` to `null` on each `Handle` that the copy holds by value. It finds a `Handle` in these places:

- the argument itself
- a struct field
- an optional
- an array element
- the active field of a tagged union

The task gets the copy. The strip keeps each pointer. A Debug build also panics when the strip clears a slot.

Enforcement: a `@compileError` in `diagnostics.concurrent` and `diagnostics.selectConcurrent` rejects each task argument that the strip cannot reach. Such an argument holds a pointer of any size to a type that holds a `Handle` by value. Or it holds an untagged union, an error union, or a `comptime` field that can hold a `Handle`. The check finds these in the places of the strip. `tests/task_spawn_slots_test.py` compiles a bad spawn of each kind and reads the message. `src/diagnostics.zig` has a test of the strip. Its name is "diagnostics the slot strip clears each Handle slot a task gets by value and keeps each pointer". `tools/check_task_spawns.py` rejects every other production `.concurrent(`, `.selectConcurrent(`, or `.async(` call. `zig build test` runs them.

## A Bitbucket client error return notes fresh evidence

In `src/bitbucket/client.zig`, each production error return goes through `noted(diagnostic, error.X, phase, cause)`. This applies inside a result such as `.api_error` too. It also applies to an error outside `ApiError`, such as `OutOfMemory` or `BlobSizeMismatch`. Only a testing error such as `error.TestUnexpectedResult` in a test helper needs no note.

An input check notes `.prepare`. A response with the wrong structure notes `.validate`. A bbr policy refusal on well-formed response data, such as the PullRequest Author verdict refusal, also notes `.validate`. An item decoder that can reject an item takes the `diagnostics.Handle` of the page first. Without a fresh note, a boundary record of the error takes the evidence of an earlier failure with the same name.

Enforcement: `tools/check_diagnostics.py` checks every `error.X` except `error.Test*` in each complete return expression. It ignores error patterns in switch prongs. The `diagnostics` tests in `src/bitbucket/client.zig` check the phase, the page, and the replacement of stale evidence. The test "diagnostics a refused set-verdict shows its message and has one record" in `src/api/cli.zig` checks the `.validate` note of the PullRequest Author refusal in `Client.changeReviewerVerdict`. `zig build test` runs them.

## An error comparison uses a switch

Production Zig does not compare an error with an `error.X` literal through `==` or `!=`, in either operand order. `err == error.X` compiles against `anyerror`, so the compiler accepts a name that the error set does not contain. Use a `switch` on the error that names that error in the real set. The switch has named prongs and no `else` that drops a cause. Two runtime error values can use `==` or `!=`, because neither operand adds an error name.

Enforcement: `tools/check_error_comparisons.py` rejects comparisons with error literals in either operand order, also across lines and comments. It skips `test` blocks. `zig build test` runs it.
