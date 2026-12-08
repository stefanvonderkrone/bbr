# bbr api verbs

Each recipe and example passes only flags that its verb takes. Run `bbr api VERB --help` for a flag that none of them shows.

A PullRequest is `--pull-request-id`, a Comment `--comment-id`, and a Task `--task-id`. No verb takes --id. Only `get-pull-request-snapshot` names a PullRequest with `--pull-request REPO/ID`.

## Recipes

Replace `REPO`, `42`, and `7` with real values. Replace `UUID` with the `uuid` of `bbr api whoami --json`, which includes its braces. A write recipe still needs the approval of the mutation guard in SKILL.md.

```sh
# Read the Comments of the PullRequest of the current Branch
bbr api list-comments --json
# Find the id of the PullRequest of the current Branch, for a verb that needs --pull-request-id
bbr api list-pull-requests --repository REPO --source-branch "$(git branch --show-current)" --state OPEN --json
# Read the Threads, Tasks, and Reviewer Verdicts of several PullRequests in one command
bbr api get-pull-request-snapshot --pull-request REPO/42 --pull-request REPO/7
# Report changes since a saved snapshot, then save the new snapshot
bbr api get-pull-request-snapshot --since snapshot.json --out snapshot.json
# Read every Comment on a PullRequest
bbr api list-comments --repository REPO --pull-request-id 42 --json
# Read only the unresolved Threads, with each Comment body
bbr api list-comments --repository REPO --pull-request-id 42 --state-filter UNRESOLVED
# Read only the Comments of other accounts, such as review findings
bbr api list-comments --repository REPO --pull-request-id 42 --query 'user.uuid != "UUID"' --json
# Bitbucket rejects resolution and parent in --query. Use --state-filter for resolution.
# Read the parent_id field of the JSON for parentage.
# Wrap each inline.path term in parentheses, such as 'user.uuid != "UUID" AND (inline.path != null)'.
# Find the Thread root of a thread-state-unknown Reply, such as [reply #7]
bbr api get-comment --repository REPO --pull-request-id 42 --comment-id 7
# Repeat with each parent id until the Comment has no parent. That is the root.
# Or list again without --limit, --page, --no-follow, and --query.
# Reply to Comment 7 (write)
bbr api create-comment --repository REPO --pull-request-id 42 --parent-id 7 --body-file reply.md
# Replace the PullRequest description (write)
bbr api update-pull-request --repository REPO --pull-request-id 42 --description-file body.md
```

## Workspaces

- `list-workspaces` — list Workspaces for the account. Example: `bbr api list-workspaces --pagelen 10 --no-follow`
- `get-workspace` — get one Workspace. Example: `bbr api get-workspace --workspace demo`
- `list-workspace-members`. List Workspace Member UUIDs, display names, and nicknames. Example: `bbr api list-workspace-members --json`
- `search-workspace-members`. Find member UUIDs by name with local ranked matches. Repeat `--name` to share one member list acquisition. Example: `bbr api search-workspace-members --name 'Ada Lovelace' --name 'Grace Hopper' --json`

## Repositories

- `list-repositories` — list Repositories in a Workspace. Example: `bbr api list-repositories --workspace demo --limit 10`
- `get-repository` — get one Repository. Example: `bbr api get-repository --workspace demo --repository sample`

## Branches

- `create-branch`. Create a Branch from a commit hash or an existing branch name. Example: `bbr api create-branch --repository sample --name feature/example --target main`
- `list-branches`. List Branches with filters and page controls. Example: `bbr api list-branches --repository sample --sort name --limit 10`
- `get-branch`. Read a Branch, its target Commit, and its merge strategies. Example: `bbr api get-branch --repository sample --name feature/example`

## PullRequests

- `list-pull-requests` — list PullRequests in a Repository. Example: `bbr api list-pull-requests --repository sample --state OPEN --pagelen 10 --page 2 --no-follow`
- `list-workspace-pull-requests`. List PullRequests across the Workspace by author UUID, or in the named Repositories by author or reviewer UUID. Example: `bbr api list-workspace-pull-requests --reviewer '{reviewer}' --repository sample --repository other --state OPEN --state MERGED --limit 20`
- `get-pull-request` — get one PullRequest. Example: `bbr api get-pull-request --repository sample --pull-request-id 42`
- `get-pull-request-snapshot`. Read the state, the SourceCommit, the Reviewer Verdicts, the Threads, and the Tasks of one or more PullRequests. Repeat `--pull-request REPO/ID` for each PullRequest. `--json` keeps each Comment body byte for byte. `--out PATH` saves the JSON snapshot. `--since PATH` reports changes since a saved snapshot. Without `--pull-request`, it reads the PullRequests from that snapshot. With `--since PATH --out PATH`, it reports changes before it saves the new snapshot. A failed request marks its part as incomplete, and the command then fails. An incomplete new snapshot does not replace the file that `--since` names. When only the saved part is incomplete, the report shows the whole current part once. The text marks it as `not compared: NAME (saved ERROR), current content:`, and the JSON key is `not_compared_current`. Example: `bbr api get-pull-request-snapshot --pull-request sample/42 --pull-request other/7 --json`
- `list-default-reviewers`. List the Default Reviewers that the Bitbucket web UI adds to a new PullRequest. `--effective` adds the Default Reviewers of the Project. Example: `bbr api list-default-reviewers --repository sample --effective`
- `create-pull-request`. Create a Ready PullRequest or a Draft PullRequest. Example: `bbr api create-pull-request --repository sample --title 'Example change' --source-branch feature/example --draft true`
- `update-pull-request`. Update supplied fields on an open PullRequest. Example: `bbr api update-pull-request --repository sample --pull-request-id 42 --draft false`
- `decline-pull-request`. Close a PullRequest without merging. Example: `bbr api decline-pull-request --repository sample --pull-request-id 42`
- `list-commit-pull-requests`. List PullRequests where Bitbucket reviewed a commit. Example: `bbr api list-commit-pull-requests --repository sample --commit abc123 --limit 10`
- `list-commits` — list commits by PullRequest, revision, or from..to range. Example: `bbr api list-commits --repository sample --revision main --limit 10`

## Files (raw bytes)

- `get-diff` — raw diff of a PullRequest. Example: `bbr api get-diff --repository sample --pull-request-id 42 --out review.diff`
- `get-compare-diff` — raw diff between two commits. Example: `bbr api get-compare-diff --repository sample --from abc123 --to def456 --patch`
- `get-blob` — file bytes at a commit. Example: `bbr api get-blob --repository sample --commit abc123 --path src/main.zig --out main.zig`
- `check-blob` — verify file metadata at a commit. Example: `bbr api check-blob --repository sample --commit abc123 --path src/main.zig --attributes -`

## Comments

Six Comment verbs use the AdjacentPullRequest when `--pull-request-id` is absent.
The lookup must find exactly one open PullRequest.
Its source Branch must match the current Branch.
Its source Repository must match the selected Repository in the selected Workspace.
The Repository comes from `--repository`, or from the Remote when the flag is absent.
An explicit `--pull-request-id` needs `--repository` and skips this lookup.
`delete-comment`, Task verbs, and `get-pull-request` still require `--repository` and `--pull-request-id`.

- `list-comments`. List Comments on a PullRequest, with the AdjacentPullRequest as the default. Example: `bbr api list-comments --no-head --limit 10`
- `get-comment`. Get one Comment, with the AdjacentPullRequest as the default. Example: `bbr api get-comment --comment-id 7`
- `create-comment`. Create a live root Comment or Reply. A Reply with `--parent-id` uses the AdjacentPullRequest by default. A root Comment requires `--repository` and `--pull-request-id`. Example: `bbr api create-comment --repository sample --pull-request-id 42 --body 'Please add a test.'`. Reply: `bbr api create-comment --parent-id 7 --body 'Done.'`
- `update-comment`. Edit a live Comment body, with the AdjacentPullRequest as the default. Example: `bbr api update-comment --comment-id 7 --body 'Please test this case.'`
- `delete-comment` — delete a Comment (live). Example: `bbr api delete-comment --repository sample --pull-request-id 42 --comment-id 7`
- `resolve-comment`. Resolve a live Thread without a prose edit, with the AdjacentPullRequest as the default. Example: `bbr api resolve-comment --comment-id 7`
- `reopen-comment`. Reopen a live Thread, with the AdjacentPullRequest as the default. Example: `bbr api reopen-comment --comment-id 7`

## Tasks

- `list-tasks` — list Tasks on a PullRequest. Example: `bbr api list-tasks --repository sample --pull-request-id 42 --state-filter UNRESOLVED --limit 10`
- `get-task` — get one Task. Example: `bbr api get-task --repository sample --pull-request-id 42 --task-id 3`
- `create-task` — create a Task (live). Example: `bbr api create-task --repository sample --pull-request-id 42 --content 'Add a test.'`
- `update-task` — update Task content and/or state (live). Example: `bbr api update-task --repository sample --pull-request-id 42 --task-id 3 --state RESOLVED`
- `delete-task` — delete a Task (live). Example: `bbr api delete-task --repository sample --pull-request-id 42 --task-id 3`
- `resolve-task` — resolve a Task (live). Example: `bbr api resolve-task --repository sample --pull-request-id 42 --task-id 3`
- `reopen-task` — reopen a Task (live). Example: `bbr api reopen-task --repository sample --pull-request-id 42 --task-id 3`

## Identity

- `whoami` — Authenticated Account UUID. Example: `bbr api whoami --json`
- `get-user`. Read public account information by Atlassian account ID or Bitbucket UUID. Example: `bbr api get-user --user-id ACCOUNT_ID --json`
- `get-verdict` — Reviewer Verdict for an account. Example: `bbr api get-verdict --repository sample --pull-request-id 42 --uuid '{reviewer}'`
- `set-verdict` — set Reviewer Verdict (live). bbr refuses to set a Reviewer Verdict for the PullRequest Author. Example: `bbr api set-verdict --repository sample --pull-request-id 42 --verdict approved --expected-source-commit abc123`
