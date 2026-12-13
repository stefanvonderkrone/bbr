# 02: Let a prepared Grammar highlight while another Grammar prepares

Status: resolved
Blocked by: none
Spec: [M33 brief](../brief.md)

## Problem

`BuiltInPackages` has one mutex for all BuiltInGrammars.
The first preparation of one Grammar holds that mutex.
Every other highlight waits for it, also a highlight with a Grammar that is already prepared.
Today the wait is the query preparation, up to about 80 ms for C++.
M33 makes the first use of a Grammar cost an unpack, a check, a load, and the query preparation.
With the current lock, one slow first use stops highlighting of every language.

## Evidence

- One mutex guards all slots.
  `BuiltInPackages` has one `mutex` and an array of `slots` (`src/highlight/tree_sitter_highlighter.zig:43` to `:48`).
- `get` holds the mutex during the preparation.
  It calls `lockUncancelable`, defers the unlock, and calls `prepare` inside the lock (`src/highlight/tree_sitter_highlighter.zig:51` to `:57`).
  `prepare` calls `RuntimePackage.init`, which runs `ts_query_new` (`:69`).
  The M27 profile shows that `ts_query_new` uses almost all of that time (`.scratch/m27-zig-builtin-grammar/binary-size.md`, section on the `init` profile).
- A prepared Grammar takes the same lock.
  `get` locks before it reads the slot, so the fast path `if (slot.*) |*package| return package` also waits (`:52` to `:55`).
- Every highlight goes through `get`.
  `highlightBuiltIn` calls it for the File's Grammar (`:131`).
  `appendLayer` calls it for each injected Grammar during a highlight (`:358`).
- Several tasks highlight at once.
  The TUI runs on the `std.Io.Threaded` runtime that `main` receives (`src/main.zig:2`), so tasks run on OS threads.
  Presentation queues up to 4 speculative File Enrichments (`max_speculative_enrichments`, `src/tui/presentation.zig:6095`) and the active File.
  A modified File starts two side tasks, one per side (`src/tui/file_enrichment.zig:270` and `:274`).
  So up to 10 side tasks can highlight at once.
  While Review Search is open, speculative queueing stops (`src/tui/presentation.zig:13196`).
  Review Search then keeps up to 8 File Enrichments in flight (`:9306`), so up to 16 side tasks.
  Code highlighting jobs use the same highlighter (`.highlight_code` in `src/tui/app.zig:1284`).
- The wait cannot be canceled.
  `lockUncancelable` ignores cancellation, so a task that waits for a download cannot stop when its File leaves the screen.

## Measurement

Measured on 2026-11-17 on an Apple M5 Pro, ReleaseFast, with a temporary `bbr-bench` case that is not committed.
Each run made 11 new `TreeSitterHighlighter` values and printed the medians. There were 3 runs.

| Value | Run 1 | Run 2 | Run 3 | Range of all samples |
| --- | --- | --- | --- | --- |
| First use of C++ (`a.cpp`, one line) | 78.5 ms | 78.2 ms | 78.1 ms | 77.2 to 94.9 ms |
| Highlight of a prepared Zig File, alone | 0.012 ms | 0.012 ms | 0.012 ms | 0.011 to 0.037 ms |
| Highlight of a prepared Zig File, started 5 ms after a C++ first use on another thread | 71.0 ms | 71.1 ms | 70.8 ms | 70.1 to 72.7 ms |

The Zig highlight waits about 6,000 times longer when a C++ preparation runs.
The wait is the C++ time minus the 5 ms delay and the thread start, so the mutex is the limit.
Without the mutex, the Zig highlight would take its 0.012 ms.
The case prepared Zig before each timed highlight, and the C++ preparation takes longer than 5 ms, so the timed highlight did not prepare a Grammar.
The fixtures are small, so the numbers show the lock, not the highlight cost of a real File.

## Proposed change

Give each slot its own once-state and keep the lookup of a prepared Grammar free of locks.

- Each slot has an atomic state: empty, preparing, or ready.
  A ready slot never changes or moves until `deinit`, as today.
- `get` reads the state with acquire order.
  A ready slot returns its package with no lock.
- An empty slot takes a lock of that slot only, checks the state again, prepares, and publishes `ready` with release order.
  A failed preparation leaves the slot empty, so the next use tries again, as M27 ticket 15 decided.
- Concurrent first uses of the same Grammar still wait for one preparation.
  First uses of different Grammars run in parallel.

A smaller change also works for today's code: a lock only for the slot lookup, with the preparation outside the lock.
But then two first uses of one Grammar prepare twice, and the second result must be freed.
For M33 that means two downloads of the same GrammarLibrary, so the per-slot once-state fits better.

## Open points for triage

- Ticket 01 decides where M33 waits for a GrammarLibrary.
  If the download runs inside `get`, the per-slot wait must be cancelable, or a canceled task holds its worker until the download ends.
  If a separate loader downloads and `get` only reads a ready GrammarLibrary, the wait in `get` stays at the query preparation.
- A guard that the change adds gets an entry in `MUTATIONS` in `tools/check_guard_mutations.py`.
  The entry `m27-lazy-reuse` matches the fast path of `get`, so the change updates it.
  The entry `m27-lazy-init` targets `init`, but its snippet no longer matches, because M27 added `withLeaf(null)`.
  That entry needs a repair before the change can rely on it.
  A test that proves the change: a prepared Grammar highlights while the first preparation of another Grammar is blocked.
  The test needs a way to block one preparation, such as a test seam in `prepare`.
  The existing test "M27 lazy concurrent first uses of one BuiltInGrammar give the eager output" (`src/highlight/tree_sitter_highlighter.zig:1064`) must still pass.

## Comments

Triage, 2026-12-13: ticket 01 chose option A, so a separate loader downloads a GrammarLibrary and `get` only reads a ready one. The wait in `get` stays at the query preparation, and it does not need to be cancelable. The guard entry `m27-lazy-init` on `main` already matches `init`. Use the per-slot once-state.

Embed design, 2026-12-13: the loader unpacks the embedded GrammarLibrary instead of a download, and it still runs outside `get`.
So the triage above stands. The download in the open points now reads as the unpack and the first `dlopen`, about 100 ms for `sql` on macOS.

## Completion notes

2026-12-13, branch `m33-per-slot-once`, commits `29d009f7` and the OCR fixes after it.

### Data shape

Each slot of `BuiltInPackages` is a `Slot` with three fields: an atomic `ready` flag, a `lock` of that slot only, and the `package`.
The slot is empty while `ready` is false and no task holds `lock`.
The slot is preparing while a task holds `lock` and `ready` is false.
The slot is ready when `ready` is true.
Only the task that holds `lock` writes `package`.
That task stores `ready` with release order after the write, and `ready` never turns false again until `deinit`.
The preparing state needs no own value, because the lock holder is the preparer.

### Change

- `get` loads `ready` with acquire order. A ready slot returns its package with no lock.
- An empty slot takes the slot lock and loads `ready` again. The lock orders this load after the release store of an earlier preparer, so monotonic order is sufficient.
- A failed preparation returns before the store of `ready`, so the slot stays empty and the next use tries again (M27 ticket 15).
- Concurrent first uses of one Grammar wait on the slot lock for one preparation. First uses of different Grammars take different locks and run in parallel.
- The wait stays `lockUncancelable`, because the triage moved the unpack and the load out of `get`.
- A test-only `prepare_hook` runs under the slot lock before the preparation. Tests use it to block or count a preparation.

### Tests

- "M27 lazy a prepared and a new BuiltInGrammar highlight while the first preparation of another BuiltInGrammar is blocked" blocks the first C++ preparation. A second task highlights a JSON File (first use) and a prepared Zig File. The test fails when that task does not end within 5 s.
  The test failed on the old shape (one lock for all slots, no lock-free path) with `expect(highlighted_while_blocked)` and passes now.
- "M27 lazy concurrent first uses of one BuiltInGrammar run one preparation" starts four first uses of C++, holds the first preparation for 50 ms, and expects one preparation.
  The 50 ms wait lets the other first uses reach the slot lock. On a loaded machine a late task can take the lock-free path instead. Then the test still passes, so the guard entries of this test can report SURVIVED, but the test cannot fail wrongly.
- "M27 lazy concurrent first uses of one BuiltInGrammar give the eager output" still passes.
- The tests use the prefix "M27 lazy", because the step `test-builtin-grammars` filters on "M27" and the guard entries run that step.

### Guard entries

Each entry was proved with `python3 tools/check_guard_mutations.py --only <id> --jobs 1`, and each reported `caught`.

| Entry | Mutation | Test that fails |
| --- | --- | --- |
| `m27-lazy-reuse` | Remove both checks of `ready`, so every use prepares again | Leak checks of the testing allocator |
| `m33-per-slot-lock` | All slots use the lock of slot 0 | The blocked-preparation test, at the JSON first use |
| `m33-one-preparation-lock` | Remove the slot lock | The one-preparation test |
| `m33-one-preparation-recheck` | Remove the check of `ready` under the lock | The one-preparation test |
| `m33-ready-after-prepare` | Store `ready` before the preparation | "M27 lazy a failed preparation fails only that highlight and the next use succeeds" |

The lock-free path alone has no guard entry.
When only that path is removed, a ready slot takes its own lock, which no task holds for long, so no test can see the difference.
A manual run of that mutation passed all tests.

### Measurement after the fix

Measured on 2026-12-13 on the same Apple M5 Pro, ReleaseFast, with a temporary `bbr-bench` case that is not committed.
Each run made 11 new `TreeSitterHighlighter` values per value and printed the medians.
The runs alternated between this branch and the base commit `5bd21f10`, 3 runs each.
The load average was about 4 on 18 cores.
The fixtures are `int main() { return 0; }` for `a.cpp` and `pub fn main() void {}` for `a.zig`, so the Zig values are not the same Zig File as in the first Measurement.

| Value | Side | Run 1 | Run 2 | Run 3 | Range of all samples |
| --- | --- | --- | --- | --- | --- |
| First use of C++ | after | 79.1 ms | 79.8 ms | 80.3 ms | 78.7 to 89.1 ms |
| First use of C++ | before | 80.4 ms | 80.2 ms | 78.5 ms | 78.1 to 101.5 ms |
| Highlight of a prepared Zig File, alone | after | 0.0057 ms | 0.0061 ms | 0.0058 ms | 0.0054 to 0.0095 ms |
| Highlight of a prepared Zig File, alone | before | 0.0065 ms | 0.0060 ms | 0.0058 ms | 0.0055 to 0.0091 ms |
| Highlight of a prepared Zig File, 5 ms after a C++ first use on another thread | after | 0.0123 ms | 0.0136 ms | 0.0124 ms | 0.0076 to 0.0262 ms |
| Highlight of a prepared Zig File, 5 ms after a C++ first use on another thread | before | 73.4 ms | 73.3 ms | 72.3 ms | 71.0 to 76.2 ms |

The Zig highlight during a C++ first use falls from about 73 ms to about 0.013 ms.
The before value is the C++ time minus the 5 ms delay and the thread start, so the shared lock was the limit.
The after value is about twice the value alone. A guess for the cause is contention on the allocator or the memory system with the C++ preparation. The lock is not the cause, because the Zig slot is ready and its path takes no lock.
The first use of C++ does not change, because it does the same work.
Every highlight in the case returned Spans, and the C++ task ran on its own thread through `io.concurrent`.
