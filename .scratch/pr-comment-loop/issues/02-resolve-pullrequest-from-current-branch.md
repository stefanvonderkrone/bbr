# Find the PullRequest of the current Branch

Status: needs-info
Blocked by: none

## Problem

Before an agent reads the Comments, it runs 3 to 5 commands. Examples are `git remote -v`, `git branch --show-current`, `list-pull-requests` with `--source-branch`, and then `list-comments` with the PullRequest id. The retro found 48 `list-pull-requests` calls in 22 sessions for this lookup.

The TUI already finds the AdjacentPullRequest. `resolve` in `src/startup.zig` reads the Repository from the Remote and the current Branch from the WorkingCopy. `bbr api` has no GitClient, and each Comment verb requires `--repository` and `--pull-request-id`.

## Proposal

Let the Comment verbs find the AdjacentPullRequest when the call has no `--pull-request-id`. An explicit `--repository` still names the Repository. A `--pull-request-id` with no `--repository` still fails with `MissingRequired`.

- Read the Workspace and the Repository from the Remote when the call has no `--repository`. With `--repository`, the verb does not read the Remote and does no Workspace check.
- Move the lookup of `resolve` in `src/startup.zig` to one shared function. It returns the Workspace, the Repository, and the Branch. `resolveRepo` is private and drops the Workspace today.
- Use the one open PullRequest whose source Branch is the current Branch.
- Fail when there is no open PullRequest or more than one. The message names the Branch. Unlike the TUI, the verb shows no Picker.
- Fail when the Workspace of the Remote differs from the selected Workspace. The message names both Workspaces.
- Give the `bbr api` handlers a GitClient seam, so that tests use a fake GitClient and run no `git`.

## Acceptance criteria

- [ ] A test in `src/api/comments.zig` uses a fake GitClient and `FakeHttpClient`. It checks that `list-comments` with no `--pull-request-id` lists the AdjacentPullRequest Comments.
- [ ] A test in `src/api/comments.zig` checks the failures for no open PullRequest, for more than one, and for a detached HEAD. Each message names the Branch or the detached HEAD.
- [ ] A test in `src/api/comments.zig` checks a call with `--repository` and `--pull-request-id`. The explicit id wins, and the verb makes no `git` call.
- [ ] A test in `src/api/comments.zig` checks that a Remote in another Workspace fails. The message names both Workspaces.
- [ ] A test in `src/api/comments.zig` checks that `--pull-request-id` with no `--repository` fails with `MissingRequired`.
- [ ] A test in `src/api/comments.zig` checks `--repository` with no `--pull-request-id`. The verb reads the Branch, reads no Remote, and does no Workspace check.
- [ ] The tests in `src/startup.zig` pass with the shared lookup. The shared lookup accepts an explicit Repository and then skips the Remote.
- [ ] The test `every command in the bbr skill parses through its CLI handler` in `src/api/cli.zig` checks a command with no `--pull-request-id`. It uses a fake GitClient. The command is a recipe in `skills/bbr/VERBS.md`.
- [ ] `docs/rules/cli.md` names the fake GitClient in the text of the copied-command check.
- [ ] The help of each changed verb and `skills/bbr/VERBS.md` describe the default.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `needs-info`. The design is clear, but the user must decide the verb scope.

Questions:

1. Which Comment verbs find the AdjacentPullRequest?
   - All six Comment verbs: `list-comments`, `get-comment`, `create-comment`, `update-comment`, `resolve-comment`, and `reopen-comment`. Recommended, because the Comment loop needs `create-comment` and `resolve-comment`.
   - Only the reads `list-comments` and `get-comment`. A write then still needs an explicit PullRequest id.
   - All six, but a root `create-comment` with no `--parent-id` still needs `--pull-request-id`. A Reply or a Comment id names a Comment of the PullRequest. But a new root Comment can go to the wrong PullRequest.
2. Do the Task verbs and `get-pull-request` also get the default in this ticket?
   - No, keep the ticket to the Comment verbs. Recommended.
   - Yes, add every verb that takes `--pull-request-id`.

Changes:

- The ticket now uses the glossary terms AdjacentPullRequest, Remote, and WorkingCopy.
- The ticket names the existing lookup in `src/startup.zig`.
- The ticket adds the GitClient seam, the Workspace check, and the skill command check. Without a fake GitClient, the skill check would run `git`.
- The ticket moves the startup lookup to a shared function that keeps the Workspace.
- The ticket updates `docs/rules/cli.md` for the fake GitClient.
- The criteria now name the test files.
