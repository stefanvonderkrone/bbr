# Skip records for Startup Detection Git misses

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

On 2026-12-03, the user also decided that an unborn branch is a normal miss.
Startup Detection writes no failure record when HEAD names a branch without a commit.

On 2026-12-03, the user also decided that `NotBitbucket` is a normal miss.
A non-Bitbucket Remote writes no startup failure record.
`MalformedUrl` remains a failure and writes exactly one record.

## Completion

The `browseAfter` helper names five misses in one switch prong.
The misses are `NotAGitRepo`, `NoRemote`, `DetachedHead`, `UnbornBranch`, and `NotBitbucket`.
Its `else` prong records every other error.
The `inspect` comment states the record policy.

The new test uses a real Sink and FakeGitClient.
It checks named branch, unnamed branch, and unnamed Remote paths.
It checks all five misses, `MalformedUrl`, `GitFailed`, `OutOfMemory`, and `FileNotFound`.
The CLI test checks stderr and record counts for true misses and real failures.

`zig build test-browser` exited `1` before the fix with `expected 0, found 1`.
`zig build test` exited `0` after the change.
`python3 tools/check_agent_docs.py` exited 0.
The diff review found no other change in behavior.
This commit records the decision.

### 2026-12-03 Git exit classification

The real GitClient no longer names every failed Git run as a normal miss.
The branch, common-directory, and Worktree reads return `NotAGitRepo` only when stderr contains `not a git repository (or any`.
Remote URL reads return `NoRemote` for exit code `2` or that stderr text.
Other failed runs of these commands return `GitFailed`.
A signal, stop, or unknown termination never matches an exact miss.
Other commands keep their existing error names and config fallbacks.
Launch failures keep their own error and launch evidence.

The client copies a supplied environment and sets `LC_ALL=C` in the copy.
Every client requires an environment map, including the TUI workers.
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

### 2026-12-03 Required Git environment map

Every `ShellGitClient` now requires an environment map in `init`.
Every production caller passes the process map, so Git runs with `LC_ALL=C` everywhere.
This includes both local TUI workers, the Anchor resolver, and the File acquisition benchmark.
The client copies the map before it sets the locale.
The TUI joins its workers before the process map owner returns.
Tests pass their existing map or a small map that disables system and global Git configuration.
The fallback test uses the required map instead of its spawn override.

The compiler rejected callers without a map with `expected 3 argument(s), found 2`.
The red `zig build test` run exited `1`.
After the main callers changed, another red run named both local workers and the remaining test callers.
The existing real-client test checks misses with `LC_ALL=de_DE.UTF-8` and confirms that the input map keeps that value.
No new worker behavior test runs because both workers use the process directory inside this repository.
The required parameter enforces the map at every client construction.
Unborn-branch behavior and the GitHub Remote record do not change.

`zig build test` exited `0` on native `aarch64-macos`.
The test step also compiled the File acquisition benchmark.
`zig fmt --check src build.zig tests` exited `0`.
`python3 tools/check_agent_docs.py` exited `0`.
`python3 tools/check_doc_symbols.py .` exited `0`.
`python3 tools/check_diagnostics.py` exited `0`.
`python3 tools/check_task_spawns.py` exited `0`.
The diff review found no other behavior change.

### 2026-12-03 Unborn branch

The GitClient returns `UnbornBranch` when the branch read fails and `git symbolic-ref -q HEAD` succeeds.
The normal branch path still runs only `git rev-parse --abbrev-ref HEAD`.
The probe uses its own leaf slot.
A `GitFailed` probe keeps the original `GitFailed` evidence.
Every other probe error propagates with the probe evidence.
The diagnostic catch baseline keeps its previous limit.
Startup Detection treats `UnbornBranch` as a miss and writes no record.
Other callers keep their record policy and show the new error name.

The real-client test uses isolated Git configuration and a German locale.
`zig build test-diagnostics` exited `1` before the fix with `expected error.UnbornBranch, found error.GitFailed`.
`zig build test-browser` exited `1` before the fix with `expected 0, found 1`.
Both CLI cases failed before the fix because they wrote one `GitFailed` record.
The named case showed `branch: <GitFailed>\nremote: <NoRemote>\nresolved: browser record-once expanded\n`.
The unnamed case showed `branch: <GitFailed>\nremote: record-once-workspace/record-once\nresolved: browser record-once expanded\n`.
Both now show `branch: <UnbornBranch>`, return a Browser Start, exit `0`, and write no record.
The unnamed case uses the Credential Workspace for its Bitbucket Remote.
Neither path calls `detect`, so neither path sends a network request.

`zig build test-diagnostics`, `zig build test-browser`, and `zig build test-cli` exited `0` after the fix.
`zig build test` exited `0` on native `aarch64-macos`.
The format, agent-doc, doc-symbol, diagnostics, and task-spawn checks each exited `0`.
The diff review found no other behavior change.

### 2026-12-03 Non-Bitbucket Remote

The `browseAfter` helper also treats `NotBitbucket` as a miss.
The `inspect` comment states this policy.
`MalformedUrl` stays outside the miss prong and keeps exactly one record.
The startup test checks both errors on all three paths, including the unnamed Remote path.

`zig build test-browser` exited `1` before the fix with `expected 0, found 1` for `NotBitbucket`.
The check exited `0` after the fix.
The same test confirms one record for `MalformedUrl`.
`zig build test-cli` exited `0`.
`zig build test` exited `0` on native `aarch64-macos`.
The format, agent-doc, doc-symbol, diagnostics, and task-spawn checks each exited `0`.
The diff review found no other behavior change.

### 2026-12-03 Review fixes

The client uses one named constant for the parent-search diagnostic.
A missing gitdir returns `GitFailed`, not a true miss.
Real Git under `LC_ALL=C` printed `fatal: not a git repository (or any of the parent directories): .git` outside a repository.
A gitfile with `gitdir: <root>/missing` printed `fatal: not a git repository: (null)`.
Both Git runs exited `128`.
The real-client red showed `expected error.GitFailed, found error.NotAGitRepo`.
The CLI red failed at `assert len(records) == (0 if cause is None else 1)` with no record.
Both checks now pass.
The CLI checks exactly one record with `cause=git termination=exited code=128 error=GitFailed`.

The CLI test puts a Git stub first on `PATH`.
The stub prints German stderr unless `LC_ALL=C`.
Otherwise, the stub calls real Git through its absolute path.
This proof does not need a German locale or Git translations.
Without the locale override, the red failed at `assert len(records) == (0 if cause is None else 1)`.
The mutation produced one `GitFailed` record instead of a true miss.
The override now remains in place.
The check passes with `NotAGitRepo`, `NoRemote`, and no record.

The unborn-branch probe retains the original error only for `GitFailed`.
Every other error, including `SystemResources`, propagates with its probe leaf.
The catch baseline returns to `3 src/git/client.zig`.
Before the fix, `python3 tools/check_diagnostics.py` failed with ``4 `catch` sites drop their cause, 3 allowed``.
The check now passes.

Every CLI fixture process has a timeout.
Every text read and write names UTF-8.
The source audit red showed `line 110 missing timeout` and `line 66 missing encoding`.
The source audit now passes.

This ticket removes the stale TUI locale claims.
The undated Completion text now names all five misses.
The text audit red showed `AssertionError: stale TUI locale claim remains`.
The text audit now passes.

`zig build test` and `zig build test-cli` exited `0` on native `aarch64-macos`.
`zig fmt --check src build.zig tests` exited `0`.
`python3 tools/check_agent_docs.py` exited `0`.
`python3 tools/check_doc_symbols.py .` exited `0`.
`python3 tools/check_diagnostics.py` exited `0`.
`python3 tools/check_task_spawns.py` exited `0`.
The diff review found no other behavior change.

### 2026-12-03 Probe launch test and Git directory limit

The new diagnostics test lets real Git reject a garbage `.git` file.
Its spawn stub returns `SystemResources` for the unborn-branch probe.
The test checks the returned error and the caller's `SystemResources` leaf with phase `launch`.
The client writes no record.
The boundary consumes the leaf and writes exactly one record through a real Sink.
The old return made `zig build test-diagnostics` exit `1` with `expected error.SystemResources, found error.GitFailed`.
The restored probe propagation made the check exit `0`.
The temporary mutation does not remain.

Real Git under `LC_ALL=C` returned `128` for an empty `.git` directory below a ceiling directory.
Git itself treats this folder as no repository, so bbr returns `NotAGitRepo` without a record.
Git prints the same parent-search message for this folder and a folder without `.git`, so stderr cannot distinguish them.

`zig build test` exited `0` on native `aarch64-macos`.
The format, agent-doc, doc-symbol, diagnostics, and task-spawn checks each exited `0`.
The diff review found no production code change.

## Comments

The user decided the non-Bitbucket Remote policy on 2026-12-03.
The Decision section records that policy.
