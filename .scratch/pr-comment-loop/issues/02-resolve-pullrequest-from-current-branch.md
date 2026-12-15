# Find the PullRequest of the current Branch

Status: resolved
Blocked by: none

## Problem

Before an agent reads the Comments, it runs 3 to 5 commands. Examples are `git remote -v`, `git branch --show-current`, `list-pull-requests` with `--source-branch`, and then `list-comments` with the PullRequest id. The retro found 48 `list-pull-requests` calls in 22 sessions for this lookup.

The TUI already finds the AdjacentPullRequest. `resolve` in `src/startup.zig` reads the Repository from the Remote and the current Branch from the WorkingCopy. `bbr api` has no GitClient, and each Comment verb requires `--repository` and `--pull-request-id`.

## Proposal

Let the six Comment verbs find the AdjacentPullRequest when the call has no `--pull-request-id`. The verbs are `list-comments`, `get-comment`, `create-comment`, `update-comment`, `resolve-comment`, and `reopen-comment`. The Task verbs and `get-pull-request` keep `--pull-request-id` as a required flag. An explicit `--repository` still names the Repository. A `--pull-request-id` with no `--repository` still fails with `MissingRequired`.

- Read the Workspace and the Repository from the Remote when the call has no `--repository`. With `--repository`, the verb does not read the Remote and does no Workspace check.
- Move the lookup of `resolve` in `src/startup.zig` to one shared function. It returns the Workspace, the Repository, and the Branch. `resolveRepo` is private and drops the Workspace today.
- A root `create-comment` with no `--parent-id` still needs `--pull-request-id`. A wrong guess would post a new root Comment on a different PullRequest. A Reply with `--parent-id` gets the default.
- Use the one open PullRequest whose source Branch is the current Branch. Its source Repository must be the selected Repository in the selected Workspace. The Remote or `--repository` names the selected Repository. A PullRequest from a different source Repository with the same Branch name does not match. A PullRequest with no source Repository, such as one from a deleted Repository, does not match.
- Add the source Repository to `PullRequestSummary` in `src/bitbucket/types.zig` and to `PrSummaryJson` in `src/bitbucket/client.zig`. The field list follows `PrSummaryJson`. Update the test that pins it.
- The TUI keeps its current match on the Branch only. The source Repository check applies to `bbr api`.
- Fail when there is no open PullRequest or more than one. The message names the Branch. Unlike the TUI, the verb shows no Picker.
- Fail with `DetachedHead` when HEAD has no Branch. The message says that HEAD is detached.
- `writeError` in `src/api/cli.zig` gets an optional context argument. It holds the Branch, the Workspace of the Remote, and the selected Workspace. The verb fills it before it returns the error. The messages print these values.
- Fail with `WorkspaceMismatch` when the Workspace of the Remote differs from the selected Workspace. This ticket adds the error. Ticket 05 reuses it.
- Give the `bbr api` handlers a GitClient seam, so that tests use a fake GitClient and run no `git`.

## Acceptance criteria

- [x] A test in `src/api/comments.zig` uses a fake GitClient and `FakeHttpClient`. It checks that `list-comments` with no `--pull-request-id` lists the AdjacentPullRequest Comments.
- [x] A test in `src/api/comments.zig` checks the failures for no open PullRequest, for more than one, and for a detached HEAD. The test checks each error. For the two PullRequest failures, it also checks the Branch in the context.
- [x] A test in `src/api/cli.zig` checks the three messages. Each message names the Branch, or says that HEAD is detached.
- [x] A test in `src/api/comments.zig` checks a call with `--repository` and `--pull-request-id`. The explicit id wins, and the verb makes no `git` call.
- [x] A test in `src/api/comments.zig` checks two PullRequests with the same Branch name. One has a different source Repository. One has no source Repository. Neither matches.
- [x] A test in `src/bitbucket/client.zig` checks that the list of PullRequests decodes the source Repository.
- [x] A test in `src/api/comments.zig` checks that a Remote whose Workspace differs from the selected Workspace fails with `WorkspaceMismatch`. A test in `src/api/cli.zig` checks that the message names both Workspaces.
- [x] A test in `src/api/comments.zig` checks that `--pull-request-id` with no `--repository` fails with `MissingRequired`.
- [x] A test in `src/api/comments.zig` checks that a root `create-comment` with no `--parent-id` and no `--pull-request-id` fails with `MissingRequired`. A Reply with `--parent-id` and no `--pull-request-id` uses the AdjacentPullRequest.
- [x] A test in `src/api/comments.zig` checks `--repository` with no `--pull-request-id`. The verb reads the Branch, reads no Remote, and does no Workspace check. A PullRequest with a different source Repository does not match.
- [x] The tests in `src/startup.zig` pass with the shared lookup. The shared lookup accepts an explicit Repository and then skips the Remote.
- [x] The test `every command in the bbr skill parses through its CLI handler` in `src/api/cli.zig` checks a command with no `--pull-request-id`. It uses a fake GitClient. The command is a recipe in `skills/bbr/VERBS.md`.
- [x] `docs/rules/cli.md` names the fake GitClient in the text of the copied-command check.
- [x] The help of each changed verb and `skills/bbr/VERBS.md` describe the default.
- [x] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `needs-info`. The user decided the verb scope on 2026-12-06, so the state is now `ready-for-agent`.

Decisions:

- All six Comment verbs get the default. A root `create-comment` with no `--parent-id` still needs `--pull-request-id`.
- The Task verbs and `get-pull-request` do not get the default in this ticket.
- On 2026-12-06 the user decided that `delete-comment` keeps the required `--pull-request-id`. A delete must name its PullRequest explicitly.

Changes:

- The ticket now uses the glossary terms AdjacentPullRequest, Remote, and WorkingCopy.
- The ticket names the existing lookup in `src/startup.zig`.
- The ticket adds the GitClient seam, the Workspace check, and the skill command check. Without a fake GitClient, the skill check would run `git`.
- The ticket moves the startup lookup to a shared function that keeps the Workspace.
- The ticket updates `docs/rules/cli.md` for the fake GitClient.
- The criteria now name the test files.

## Completion

The six Comment verbs find the AdjacentPullRequest when the call has no `--pull-request-id`.

- `src/startup.zig` has the shared lookup `locate`. It returns the Workspace of the Remote, the Repository, and the Branch. An explicit Repository skips the Remote.
- `src/api/adjacent.zig` has the `bbr api` lookup. It checks the Workspace of the Remote, the Branch, and the source Repository.
- `PullRequestSummary` and `PrSummaryJson` have the source Repository.
- A row of `verbs` in `src/api/cli.zig` has a `bitbucket` or an `adjacent` handler. An `adjacent` handler gets a GitClient and the error context.
- `writeError` takes the error context. It prints the Branch or the two Workspaces.
- A failed Remote or Branch read asks for `--repository` and `--pull-request-id`.
- `delete-comment`, the Task verbs, and `get-pull-request` still need `--pull-request-id`.
- The Git glossary entry for AdjacentPullRequest describes the `bbr api` match.

Commits:

- `9adb60fd` bitbucket: decode the source Repository of a PullRequest summary
- `0a1b468a` startup: share the Repository and Branch lookup of the WorkingCopy
- `ace82b54` api: find the AdjacentPullRequest for the Comment verbs
- `1fa0fce3` api: say how to name the PullRequest when the Remote lookup fails
- `b17749ff` api: name the Branch read in the NotAGitRepo message
- `7cea516a` git: describe the bbr api match in the AdjacentPullRequest entry
- `9c208c4e` api: keep the PullRequest id recipe and state the --repository need

Checks:

- `zig build test` passed with exit 0.
- `zig fmt --check src build.zig tests` passed.
- `python3 tools/check_agent_docs.py` passed.

Review: five Open Code Review rounds. Rounds 1 to 4 found one message, one glossary, and two skill or help items. Each is fixed. Round 5 found zero defects.
