# Add a script that merges main into the branch of a Worktree

Status: needs-triage
Blocked by: none

## Problem

The open milestone branches get `origin/main` merged in again and again. On November 2, 6, and 10, a coordinator session started one subagent for each branch. That was 21 subagents in total. An agent session retro of 2026-11-11 flagged this.

The 21 subagents made 674 tool calls with 2.65 million characters of output. That is about 32 calls and 126,000 characters per merge. No subagent prompt mentions a conflict. Each subagent did the same steps:

1. Loaded skills with `cat`, about 30,000 characters before any Git work.
2. Ran `git status`, `git fetch`, and `git merge --no-ff --no-commit origin/main`.
3. Read the diffs of `AGENTS.md`, `build.zig`, and `src/main.zig`, and counted the rules table rows by hand.
4. Built an isolated test environment. HOME and the XDG directories were under `$TMPDIR`. The `BITBUCKET_*` variables were unset, and the Zig package cache was copied in. Then it ran `zig build test`, often twice.
5. Committed with a fixed message and reported.

Steps 2, 4, and 5 never change. The coordinator also repeated a long "live-environment ban" in each prompt. The subagents must never start bbr against the real environment. An agent needs judgement only when the merge conflicts or a check fails.

## Current state

- `AGENTS.md` now holds pointers only. The rules moved to `docs/rules/*.md`, so the rules table no longer causes merge work. Most conflicts now come from `docs/rules/*.md`, `CODING_STANDARDS.md`, and shared source files.
- `build.zig` already isolates two steps. `test-cli` passes only `PATH` and `BBR_TEST_CLI`. The `--version` check removes `BITBUCKET_*`, `HOME`, and `XDG_CONFIG_HOME`. The section "CLI check environment" of `docs/rules/build-and-checks.md` owns the `test-cli` part.
- No tool in `tools/` merges `origin/main`.

## Proposal

Add a script, for example `tools/merge_main.py <worktree>`. Triage decides the name. A name that does not start with `check_` keeps it out of the `tools/check_*.py` line checks.

- It refuses a Worktree with tracked changes or a merge already in progress.
- It refuses a Worktree with a detached HEAD.
- It fetches `origin` and runs `git merge --no-ff --no-commit origin/main`.
- When `origin/main` is already merged, it exits with the "current" result and changes nothing.
- On a conflict, it stops and prints the conflicted files. It leaves the merge in progress for an agent or a human.
- When untracked files block the merge, it stops, names the files, and changes nothing.
- It runs the whole `zig build test` in an isolated environment. HOME and the XDG directories are temporary. The `BITBUCKET_*` variables are unset. The Zig package cache stays available. The live-environment ban then becomes a property of the script, not a prompt rule.
- It also runs `python3 tools/check_agent_docs.py`. `zig build test` does not run it, and only CI does. Two branches can add ADRs with the same number, and Git merges them without a conflict.
- When all checks pass, it commits with a standard message that names the merged `origin/main` commit.
- When a check fails, it leaves the merge uncommitted and prints the failing step.
- It never pushes, rebases, stashes, resets, checks out, or aborts a merge.
- Each result has its own exit code: merged, current, refused, conflict, and check failed.
- It writes a short log outside the repo, in the temporary directory of the system. The log names the branch, the merged commit, the result, and the check summary.
- A coordinator runs it for each Worktree in a loop. It starts an agent only for a conflict or a failed check.

## Acceptance criteria

- [ ] The script merges `origin/main` into a clean Worktree. It runs `zig build test` in the isolated environment and `python3 tools/check_agent_docs.py`. It commits only when both pass.
- [ ] A failing `check_agent_docs.py` leaves the merge uncommitted, the same as a failing `zig build test`.
- [ ] A Worktree with tracked changes, a merge in progress, or a detached HEAD makes the script exit with an error. It changes nothing.
- [ ] A Worktree that already holds `origin/main` gives the "current" result. It changes nothing.
- [ ] Untracked files that block the merge make the script stop with the files named. It changes nothing.
- [ ] A conflict makes the script stop with the conflicted files listed and the merge left in progress.
- [ ] A failing check leaves the merge uncommitted and names the failing step.
- [ ] Each result has its own exit code, and a test checks each code.
- [ ] The check run gets no `BITBUCKET_*` variable and no real HOME or XDG directory. A test checks the environment that the script passes.
- [ ] A test fails when the script runs `push`, `rebase`, `stash`, `reset`, `checkout`, or `merge --abort`. A recording `git` shim first on `PATH` shows it. A bare `origin` that refuses pushes is not enough, because it cannot see a local command.
- [ ] The check command is injectable, or a fake `zig` comes first on `PATH`. So the tests do not run a real `zig build test` inside `zig build test`.
- [ ] The tests are in `tests/merge_main_test.py`. They build a temporary Git repo with a local bare `origin`.
- [ ] `docs/agents/` names the script as the first step for "merge main into a branch".
- [ ] `zig build test` passes.
