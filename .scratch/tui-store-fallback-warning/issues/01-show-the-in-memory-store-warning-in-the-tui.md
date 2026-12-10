# Show the in-memory store warning in the TUI

Status: needs-triage
Blocked by: none

## Problem

`openStore` in `src/main.zig` falls back to an in-memory SQLite store in three cases:

- `statePath` finds no state home (`error.NoStateHome`).
- `statePath` cannot create the `bbr` state directory.
- `persist.SqliteStore.openDiagnostic` cannot open `pending.db`.

Only the third case prints a message. It prints `bbr: could not open <path>; drafts won't persist this session` to stderr. The first two cases print nothing. The second case records the failure only in the diagnostic file, and the `[logging]` table leaves that file off by default.

`openTui` and `localRun` call `openStore` just before the TUI enters the alternate screen. The alternate screen hides the stderr line at once, so the user does not see it. The reviewer then writes Drafts into a store that bbr drops at exit. Nothing in the TUI says that the Drafts will not persist. After M22, File read state uses the same store and is lost in the same way.

`openTui` also calls `openSubmissionLockDir` with `try` after `openStore`. Without a state home, that call fails with `error.NoStateHome`, so the first case cannot reach the TUI in remote review. Triage must decide whether this order is correct before it scopes the warning for that case.

## Proposal

- Make `openStore` return the reason for the fallback with the store, not only a stderr line.
- Show the reason inside the TUI. Two options:
  - A status message on the first frame, for example `Drafts won't persist: could not open <path>`.
  - A header mark that stays while the store is in memory.
- Keep the stderr line for runs that do not start the TUI.
- Add a test that opens the TUI with an in-memory fallback store and checks that the first frame shows the reason.

## Acceptance criteria

- [ ] Each fallback case of `openStore` gives a reason that the TUI can show.
- [ ] The first TUI frame of a remote review and of `bbr local` shows the reason when the store is in memory.
- [ ] A test fails before the change and passes after it.
- [ ] `zig build test` passes.
