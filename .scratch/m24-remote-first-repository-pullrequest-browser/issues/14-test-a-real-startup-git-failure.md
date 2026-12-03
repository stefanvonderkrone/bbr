# 14: Test a real Startup Detection Git failure

Status: resolved
Blocked by: none
Spec: [M24 spec](../SPEC.md)

## Question

Plain `bbr` now opens the TUI, so the old plain-command failure case no longer fits.
Which deterministic CLI case keeps the one-record check for a real Startup Detection failure?

## Decision

The user accepted the removal of the plain-command case on 2026-12-03.
The CLI test must check one real Git failure through `bbr detect`.
An empty `PATH` causes a launch failure without a server or a Git exit-code translation.

## Completion

The new detect case uses an empty directory as `PATH`.
Both probe lines show `FileNotFound`.
The command exits 0 and returns a plain Browser Start.
Exactly one record names operation `startup`, error `FileNotFound`, and phase `launch`.
`zt.sh test-cli` exited 0 with these checks.

The red proof is `m24-dec3-red.log` in the session temporary directory.
A temporary mutation removed the recording call from the `browseAfter` helper.
`zt.sh test-cli` exited 1 with `AssertionError: (['detect'], [])`.
The mutation does not remain in this commit.

The full suite through `zt.sh` exited 0 after the restoration.
`zig fmt --check src build.zig tests` exited 0.
`python3 tools/check_agent_docs.py` exited 0.
`python3 tools/check_doc_symbols.py .` exited 0.
`python3 tools/check_diagnostics.py` exited 0.
`python3 tools/check_task_spawns.py` exited 0.
The diff review found only the new launch case and this ticket.
This commit records the decision.

### 2026-12-03 Git execution failure

The CLI test also uses a folder whose `.git` file contains `garbage`.
Both probe lines show `GitFailed`, and the command exits `0`.
Exactly one startup record keeps `cause=git termination=exited code=128 error=GitFailed`.
Normal miss cases still write no record.
Every detect case sets `GIT_CONFIG_NOSYSTEM=1` and `LC_ALL=de_DE.UTF-8`.
The client overrides the locale in its copy of the environment.
The test already isolates `HOME` and `XDG_CONFIG_HOME` in its temporary directory.

Before the fix, `zig build test-cli` failed with `AssertionError: (['detect'], [], b'branch: <NotAGitRepo>\nremote: <NoRemote>\nresolved: browser\n')`.
After the fix, `zig build test-cli` exited `0`.
The empty-PATH case still checks one launch-failure record.
`zig build test` exited `0` on native `aarch64-macos`.
The format, agent-doc, doc-symbol, diagnostics, and task-spawn checks each exited `0`.
