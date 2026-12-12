# 23: Adapt the nvim-treesitter queries for the M13 Grammars

Status: needs-triage
Type: task
Blocked by: 21
Spec: [M27 spec](../SPEC.md)

## Problem

The 8 M13 BuiltInGrammars keep their upstream queries, as ADR 0017 decides.
These queries mark fewer nodes than the nvim-treesitter queries.
Since ticket 18, Bash also highlights Dockerfile `RUN` lines and Make recipes, so the gap is more visible. In the ticket 13 images, Bash in a Dockerfile is mostly plain.

## Proposal

- Adapt the nvim-treesitter queries for the M13 Grammars with `tools/adapt_queries.py`, as M27 does for its own Grammars.
- Pin the Grammar revisions that nvim-treesitter uses at the manifest commit.
- Decide per Grammar after the report of ticket 21. A difference that a reviewer does not need can stay, with a recorded reason.
- Amend ADR 0017, which keeps the upstream queries.

## Comments

M33 rewrites the vendoring and the manifest pins. Start after M33 merges.

## Acceptance criteria

- [ ] The ticket 21 tool reports no query difference for the M13 Grammars, or each one has a recorded reason.
- [ ] `tools/check_vendored_grammars.py` passes.
- [ ] ADR 0017 records the change.
