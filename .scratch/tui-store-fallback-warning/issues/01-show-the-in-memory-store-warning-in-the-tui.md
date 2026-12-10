# Show the in-memory store warning in the TUI

Status: needs-triage
Blocked by: none

## Problem

`openStore` in `src/main.zig` falls back to an in-memory SQLite store in three cases:

- `statePath` finds no state home (`error.NoStateHome`).
- `statePath` fails in another way, for example when it cannot create the `bbr` state directory.
- `persist.SqliteStore.openDiagnostic` cannot open `pending.db`.

Each case prints one line to stderr that ends in `drafts and File read state won't persist this session`. For example, the third case prints `bbr: could not open <path>; drafts and File read state won't persist this session`.

`openTui` and `localRun` call `openStore` just before the TUI enters the alternate screen. The alternate screen hides the stderr line at once, so the user does not see it. The reviewer then writes Drafts into a store that bbr drops at exit. File read state is lost in the same way. Nothing in the TUI says that this data will not persist.

`openTui` also calls `openSubmissionLockDir` with `try` after `openStore`. That call needs the same state home and creates `<state home>/bbr/submission-locks`. So in the first two cases a remote review fails before the TUI starts, and only the third case reaches the TUI with an in-memory store. `bbr local` opens no lock directory, so all three cases reach its TUI. Triage must decide whether this order is correct before it scopes the warning for the first two cases.

## Proposal

- Make `openStore` return the reason for the fallback with the store, not only a stderr line.
- Show the reason inside the TUI. Two options:
  - A status message on the first frame, for example `Drafts and File read state won't persist: could not open <path>`.
  - A header mark that stays while the store is in memory.
- Keep the stderr line for runs that do not start the TUI.
- Add a test that opens the TUI with an in-memory fallback store and checks that the first frame shows the reason.

## Acceptance criteria

- [ ] Each fallback case of `openStore` gives a reason that the TUI can show.
- [ ] The first TUI frame of `bbr local` shows the reason in each fallback case. The first frame of a remote review shows it when `pending.db` fails to open.
- [ ] A test fails before the change and passes after it.
- [ ] `zig build test` passes.
