# 12: Name Summary Cache parse misses

Status: resolved
Blocked by: none
Spec: [M24 spec](../SPEC.md)

## Question

The Summary Cache decoder dropped unnamed JSON parse errors through an `else` prong.
Must each expected parse miss name its error?

## Decision

The user decided on 2026-12-03 that each JSON parse error must have a named prong.
The decoder keeps `OutOfMemory` as a failure.
A broken Summary Cache remains a normal miss with no failure record.

## Completion

The decoder names all 13 parse errors from the compiler error set.
The installed `std/json/static.zig` and `std/json/Scanner.zig` define that set.
The catch baseline no longer allows a drop in this file.

`python3 tools/check_diagnostics.py` exited `1` before the fix.
It failed with ``src/bitbucket/summary_cache.zig: 1 `catch` sites drop their cause, 0 allowed``.
The compiler also rejected the incomplete switch and named all 13 errors.

`python3 tools/check_diagnostics.py` exited 0 after the change.
`zig build test` exited `0`.
The existing Summary Cache decode miss test passed.
`python3 tools/check_agent_docs.py` exited 0.
The diff review found no other change in behavior.
This commit records the decision.
