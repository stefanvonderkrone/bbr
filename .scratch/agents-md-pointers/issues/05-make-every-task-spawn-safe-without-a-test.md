# Make every task spawn safe without a test

Status: resolved
Blocked by: none

## Problem

`diagnostics.concurrent` and `diagnostics.selectConcurrent` in `src/diagnostics.zig` panic in a Debug build when a task argument holds a `Handle` with a slot. The check walks the argument values at run time. It runs only in a Debug build, and only for a spawn that a test reaches. A spawn that no test reaches has no check. A release build has no check.

`CODING_STANDARDS.md` says that each new production task spawn has a Debug test that reaches it. The operator decided that this rule must be enforced, not only reviewed. The existing worker spawns in `drainPresentationCommands` in `src/tui/app.zig` have no such test today.

A check that a test reaches each spawn needs these parts:

- an inventory of the spawn sites
- a record of the reached sites from every test binary
- a build step after all test runs

The `zig_test` runs of `zig build test` are cached, so a cached run writes no record. That design depends on build-system internals that change between Zig versions. This ticket removes the need for it.

## Proposal

Make the wrapper safe in every build mode, so that a spawn needs no test for its slot check.

1. **Strip the slots.** `concurrent` and `selectConcurrent` copy `args`. They set `leaf = null` on each `Handle` that the copy holds by value. The strip finds a `Handle` in these places:
   - the argument itself
   - a struct field
   - an optional
   - an array element
   - the active field of a tagged union

   The task gets the copy. Pointers stay as they are. A Debug build keeps the existing panic before the strip, so a mistake on a tested path still fails loudly.
2. **Reject what the strip cannot reach, at compile time.** A `Handle` holder is a type that holds a `Handle` by value. A pointer to a `Handle` holder in a spawn argument is a compile error. The check walks the argument type in the places of step 1, and also into untagged unions and error unions. The pointer can be the argument itself, a field, an optional, an array element, or a tagged union field. The check rejects every pointer size, a slice included. The message names the argument type and the fix. The fix passes the task its own slot as `*?Leaf` and passes the `Handle` by value. `mayHoldHandle` needs `@setEvalBranchQuota`, because the walk of the large worker types exceeds the default quota of 1,000 backward branches.
   The strip cannot reach a field of an untagged union or the payload of an error union. The check also rejects such a union in a spawn argument. It does so when a field or the payload can hold a `Handle`. It rejects a `Handle` by value and a pointer to a `Handle` holder there. The implementing agent confirms that no spawn on the current tree passes such a union.
   The strip also cannot change a `comptime` struct field. So the check also rejects a `comptime` field that can hold a `Handle`. `holdsSlot` and `mayHoldHandle` skip such a field today, so the walk must read it. The implementing agent confirms that no spawn on the current tree passes such a field.
3. **Move the rules.** In `docs/rules/diagnostics.md`, the rule section "A task gets its slot by pointer" names its enforcement. The compile error rejects a violation. The strip rejects nothing. The strip makes the rule true in every build mode, because a task never gets a slot by value. Remove the standard "Each new task spawn is reached by a Debug test" from `CODING_STANDARDS.md`. Narrow the standard "A task argument holds no slot behind a pointer" to what the compile error cannot see. That is a pointer behind a pointer and a type-erased source such as `anyopaque`. A pointer behind a pointer points to a type with no `Handle` by value. That type holds a pointer to a `Handle` holder.

## Evidence

A prototype on `origin/main` at 2026-11-23 showed the following:

- Most spawns pass a `Handle` by value, directly or inside `bitbucket.client.Client`, `highlight.highlighter.Highlighter`, or `tui.file_enrichment.Request`. Some spawns pass no `Handle`. Examples are the `pickerTickWorker` spawn in `syncPickerTick` and the `std.Io.sleep` timeout spawn in `loadSessionWithin`. The `serveOne` spawns in `src/http/std_client.zig` also pass none. The strip leaves their arguments as they are. A compile-time ban of every by-value `Handle` therefore needs a type split of those types. The strip needs no change at a spawn site.
- With the strip, `zig build` and `zig build test` pass. The full run took 3 min 17 s.
- No spawn argument is a single-item pointer to a type that holds a `Handle`. The pointer part of the compile error of step 2 passes on the current tree. No prototype tested the union part. The `PagedLists` Slot pointers and the `*?Leaf` slot pointers are not rejected.
- A second prototype on `b64c6943` at 2026-12-01 walked the argument types into fields, optionals, arrays, and tagged union fields. It rejected a pointer of any size to a `Handle` holder. `zig build` passed. `zig build test` compiled every test binary and passed all 1,795 tests. Two version scripts failed only because the prototype copy had no Git metadata. A planted spawn with a `struct { h: *Handle }` argument failed to compile.

The prototype of step 1:

```zig
fn stripSlots(subject: anytype) void {
    const T = @TypeOf(subject.*);
    if (T == Handle) {
        subject.leaf = null;
        return;
    }
    if (comptime !mayHoldHandle(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.fields) |field| {
            if (!field.is_comptime) stripSlots(&@field(subject.*, field.name));
        },
        .optional => if (subject.*) |*child| stripSlots(child),
        .array => for (subject) |*item| stripSlots(item),
        .@"union" => switch (subject.*) {
            inline else => |*payload| stripSlots(payload),
        },
        else => {},
    }
}
```

## Limits

- A release build that passes a slot by mistake loses that evidence without a message. Today the same mistake lets two tasks overwrite each other's evidence. The evidence tests in `src/tui/app.zig`, `src/tui/session.zig`, `src/tui/file_enrichment.zig`, and `src/bitbucket/client.zig` read the leaf evidence on the tested paths.
- The compile error sees a pointer at any depth of the value walk, but it does not follow a pointer. A pointer behind a pointer and a type-erased source stay a standard in `CODING_STANDARDS.md`. The check rejects an untagged union or an error union that can hold a `Handle`, so neither stays a standard.
- A type split of `Handle` would make every wrong spawn a compile error. The split makes one type with a slot and one type without a slot. It changes `Client`, `Highlighter`, `Request`, and every spawn that passes a `Handle`. It is out of scope.
- A Debug test for each worker spawn in `drainPresentationCommands` is still useful for behavior. It is not part of this rule.

## Acceptance criteria

- [x] A test in `src/diagnostics.zig` shows that the strip removes the slot of a `Handle` in each place of step 1. The test also shows that the strip keeps each pointer.
- [x] A pointer to a `Handle` holder in a spawn argument is a compile error. This includes a pointer in a field, an optional, an array element, or a tagged union field. The message names the type and the fix. A compile-error regression test or a `tests/` script that compiles a bad spawn shows it. The bad spawns have a direct pointer and a pointer in a struct field.
- [x] A spawn argument with an untagged union or an error union is a compile error. This holds when a field or the payload can hold a `Handle`. A bad spawn with a `Handle` in an error union payload shows it.
- [x] A spawn argument with a `comptime` struct field that can hold a `Handle` is a compile error. A bad spawn with a `comptime` field of type `Handle` shows it.
- [x] `docs/rules/diagnostics.md` names the compile error as the check that rejects a violation. It names the strip as the mechanism that makes the rule true, not as a check. `CODING_STANDARDS.md` no longer holds "Each new task spawn is reached by a Debug test". Its pointer standard names only what the compile error cannot see.
- [x] `python3 tools/check_agent_docs.py` and `zig build test` pass.

## Comments

### 2026-11-18 filed

The operator asked for this ticket and said that rules must be enforced.

### 2026-11-24 triage

- The first proposal recorded each reached spawn site in a test build and failed `zig build test` on an unreached site. Triage rejected it. The `zig_test` runs are cached. The sites sit in at least 8 test binaries. The record hand-off depends on build-system internals.
- The operator chose the strip and the compile error. The file name changed with the scope. `CODING_STANDARDS.md` links the new name.

## Completion

### Changes

- `e5a5e332` adds the slot strip to `diagnostics.concurrent` and `diagnostics.selectConcurrent`. `stripSlots` replaces `holdsSlot`. It returns true when it clears a slot. A Debug build panics then.
- `f1003fd7` adds the compile check `checkTaskArgs` and `tests/task_spawn_slots_test.py`. `mayHoldHandle` now reads `comptime` fields, untagged unions, and error unions.
- `7447c374` moves the rules. It updates `docs/rules/diagnostics.md`, `CODING_STANDARDS.md`, ADR-0014, and the fix text of `tools/check_task_spawns.py`.

### Decisions

- The Debug panic runs after the strip, not before it. The strip result tells if a slot was set. So one walk does both jobs, and `holdsSlot` is gone.
- The union and `comptime` parts of step 2 work as the ticket says. No real spawn passes such an argument, and no real spawn is rejected.
- ADR-0014 described the Debug check as current. The ADR now describes the strip and the compile check.
- `tools/check_task_spawns.py` did not depend on the removed standard. Only its fix text changed. No check code was dead.

### Tests

- `src/diagnostics.zig` has a test of the strip. Its name is "diagnostics the slot strip clears each Handle slot a task gets by value and keeps each pointer". The test failed first with a stub strip. It passes now.
- `tests/task_spawn_slots_test.py` has six bad spawns and one good spawn. Three bad spawns are a direct pointer, a pointer in a struct field, and a slice. The other three are an error union payload, an untagged union, and a `comptime` field. All six bad spawns compiled before `f1003fd7`. All seven cases pass now.

### Checks

- `zig build test` passed with exit code 0.
- `zig fmt --check src build.zig tests` passed.
- `python3 tools/check_agent_docs.py`, `python3 tools/check_doc_symbols.py .`, `python3 tools/check_diagnostics.py`, and `python3 tools/check_task_spawns.py` passed.
