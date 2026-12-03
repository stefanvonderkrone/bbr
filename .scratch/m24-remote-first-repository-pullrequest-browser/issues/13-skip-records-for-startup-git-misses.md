# 13: Skip records for Startup Detection Git misses

Status: resolved
Blocked by: none
Spec: [M24 spec](../SPEC.md)

## Question

Startup Detection recorded every Git error before it returned a Browser Start.
Must no Git repository, no Remote, and detached HEAD count as failures?

## Decision

The user decided on 2026-12-03 that these three normal misses write no failure record.
Every other error keeps exactly one record.
The Browser Start and the probe messages do not change.

## Completion

The existing `browseAfter` helper names the three misses in one switch prong.
Its `else` prong records every other error.
The `inspect` comment states the record policy.

The new test uses a real Sink and FakeGitClient.
It checks named branch, unnamed branch, and unnamed Remote paths.
It checks all three misses, `GitFailed`, `OutOfMemory`, and `FileNotFound`.
The CLI test keeps the stderr checks and expects no record for the three existing detect cases.

The red proof is `m24-dec2-red.log` in the session temporary directory.
`zt.sh test-browser` exited 1 with `expected 0, found 1`.
The full suite through `zt.sh` exited 0 after the change.
`python3 tools/check_agent_docs.py` exited 0.
The diff review found no other change in behavior.
This commit records the decision.
