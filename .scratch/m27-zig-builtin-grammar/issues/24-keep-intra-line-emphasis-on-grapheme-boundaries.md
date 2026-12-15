# 24: Keep intra-line emphasis on grapheme boundaries

Status: needs-triage
Type: task
Blocked by: none
Spec: [M27 spec](../SPEC.md)

## Problem

`tokenize` in `src/diff/intraline.zig` makes each non-ASCII byte its own token.
So an emphasis run can start inside a UTF-8 sequence or inside a grapheme cluster.
`main` has the same code.

A CodeRabbit finding on the M27 pull request shows one effect.
An edit from `👩\tXYZ` to `👩‍🚀\tXYZ` splits the new emoji into two runs.
Each run is measured alone, so the paint column reaches 4, but wrapping measures 2.
The tab after the emoji then gets 4 spaces in the paint and 2 in the wrap.

The paint of the split emoji is also wrong without a tab, because each run prints a part of the cluster.

## Acceptance criteria

- [ ] Emphasis runs start and end only on grapheme boundaries.
- [ ] A test with the edit above paints the emoji as one cluster and `XYZ` at the wrap column.
