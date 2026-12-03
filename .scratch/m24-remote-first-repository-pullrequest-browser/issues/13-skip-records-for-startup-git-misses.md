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

`zig build test-browser` exited `1` before the fix with `expected 0, found 1`.
`zig build test` exited `0` after the change.
`python3 tools/check_agent_docs.py` exited 0.
The diff review found no other change in behavior.
This commit records the decision.

### 2026-12-03 Git exit classification

The real GitClient no longer names every failed Git run as a normal miss.
The branch, common-directory, and Worktree reads return `NotAGitRepo` only when stderr contains `not a git repository`.
Remote URL reads return `NoRemote` for exit code `2` or that stderr text.
Other failed runs of these commands return `GitFailed`.
A signal, stop, or unknown termination never matches an exact miss.
Other commands keep their existing error names and config fallbacks.
Launch failures keep their own error and launch evidence.

The client copies a supplied environment and sets `LC_ALL=C` in the copy.
The three main-command clients supply their environment map.
TUI workers still inherit their environment without a locale override.
Translated stderr in those workers gives `GitFailed`, so Startup Detection keeps a failure record.
The `browseAfter` helper does not change.

The real-client test checks normal misses, detached HEAD, and a garbage `.git` file.
It checks `GitFailed` leaf evidence with exit code `128`.
The CLI test checks one startup record for the garbage file and no records for normal misses.
Both tests set a German locale before the client override.
`zig build test-diagnostics` failed before the fix with `expected error.GitFailed, found error.NotAGitRepo`.
`zig build test-cli` failed before the fix with `AssertionError: (['detect'], [], b'branch: <NotAGitRepo>\nremote: <NoRemote>\nresolved: browser\n')`.
Both checks exited `0` after the fix.
A temporary mutation removed the locale override.
The real-client miss check then failed with `expected error.NotAGitRepo, found error.GitFailed`.
The CLI miss check also failed because it wrote a `GitFailed` record.
The mutation does not remain.

The detached-HEAD check also found an existing double free.
The error path now frees the branch once through its existing `errdefer`.
An existing Session test supplies an environment map so its no-repository case does not depend on the host locale.

`zig build test` exited `0` on native `aarch64-macos`.
The format, agent-doc, doc-symbol, diagnostics, and task-spawn checks each exited `0`.
The diff review found no other behavior change.

## Comments

A GitHub Remote still writes one `NotBitbucket` or `MalformedUrl` record per start, and the user must decide this open question.
