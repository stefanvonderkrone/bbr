---
name: bbr
description: Bitbucket Cloud work through bbr api. Use for account ID or UUID lookup, member UUID lookup by name, reviewer assignment, Default Reviewers, Branches, PullRequest creation, draft-to-ready updates, decline, PullRequests by author or reviewer, commit lookup, and Reviewer Verdicts. Also use for Workspaces, Repositories, diffs, file bytes, Comments, Tasks, and the Authenticated Account.
---

# bbr api — Bitbucket Cloud CLI

`bbr api` talks to Bitbucket Cloud REST (`api.bitbucket.org/2.0`) without the TUI. Use this skill for any Bitbucket work in another project. It assumes login already works.

## 1. Select scope

Use the Profile default Workspace. Add `--workspace SLUG` only for cross-Workspace work. Done when you name the Workspace source (default or flag).

On `MissingCredential`, stop and run `bbr auth login`. Never paste tokens into Comments or Tasks.

## 2. Pick verb

To list, reply to, or resolve Comments, copy a command from the PullRequest Comment loop below. To list Tasks or read snapshots, do the same. For a write, do step 5 first. Then do step 4. For any other verb, read [VERBS.md](./VERBS.md) and pick one verb from the matching group. Done when you name one verb.

Groups: Workspaces, Repositories, Branches, PullRequests, Files, Comments, Tasks, Identity.

## 3. Confirm flags

Copy the [VERBS.md](./VERBS.md) recipe or example of your verb when it shows every flag that you need. A test checks each command through the CLI parser and verb handler, including flag values and required flags. Run `bbr api VERB --help` only for a flag that no recipe or example of your verb shows, or after an `UnknownFlag` error. Help needs no login. Done when each flag in your command appears in a recipe or example of the same verb, or in `bbr api VERB --help`.

Rules: `bbr api [--profile NAME] [--workspace SLUG] [--json] VERB [options]`. Globals go before or after the verb. All flags are long kebab-case names, such as `--pull-request-id`. No short flags.

## 4. Run with output rule

Add `--json` for scripts. Default prints human lines. `get-diff`, `get-compare-diff`, and `get-blob` print raw bytes; add `--out PATH` to save to file. Keep stdout clean for `--json`; errors go to stderr. Done when output matches the asked form.

## 5. Mutation guard

Reads run free. Writes need approval unless the user ordered the write. The write commands are `create-branch`, `create-pull-request`, `update-pull-request`, `decline-pull-request`, `create-comment`, `update-comment`, `delete-comment`, `resolve-comment`, `reopen-comment`, `create-task`, `update-task`, `delete-task`, `resolve-task`, `reopen-task`, and `set-verdict`. Done when approval exists or the user ordered it.

`Resolve` closes without editing prose. `reopen` reverses it. bbr refuses to set a Reviewer Verdict for the PullRequest Author. `set-verdict` needs `--expected-source-commit`. Use `--body-file`, `--content-file`, or `--description-file` for long text. Use `whoami` for the Authenticated Account's UUID. For another account named by the user, follow the member lookup steps below.

## PullRequest Comment loop

Without `--pull-request-id`, the Comment verbs use the AdjacentPullRequest, the one open PullRequest from the current Branch into the same Repository. For a PullRequest from a fork, for another PullRequest, or when the lookup fails, add `--repository REPO --pull-request-id 42`. Replace `REPO`, `42`, and `43` with real values. Drop the second `--pull-request` for one PullRequest. Replace `7` with a Comment id from the list. Resolve takes a Thread root, which has no `reply #N` in its header. In `list-comments`, `--state-filter` cannot combine with `--query`, `--limit`, `--page`, or `--no-follow`.

```sh
# Read the unresolved Threads, with each Comment body
bbr api list-comments --state-filter UNRESOLVED
# Reply to Comment 7 (write)
bbr api create-comment --parent-id 7 --body-file reply.md
# Resolve the Thread of root Comment 7 (write)
bbr api resolve-comment --comment-id 7
# Find the id of the PullRequest of the current Branch, for list-tasks and snapshots.
# REPO is the destination Repository. Pick the item whose source_repository holds your Branch.
# Ask the user when several items match.
bbr api list-pull-requests --repository REPO --source-branch "$(git branch --show-current)" --json
# Read the unresolved Tasks, one line each. Add --json for the raw line breaks.
bbr api list-tasks --repository REPO --pull-request-id 42 --state-filter UNRESOLVED
# Read the Threads, Tasks, and Reviewer Verdicts of several PullRequests. Save the first snapshot.
# Run it once. It also saves an incomplete snapshot. Use --since for the next runs.
# After IncompleteSnapshot, run the --since command. A part that fails again shows as not compared. A part that works now shows in full.
bbr api get-pull-request-snapshot --pull-request REPO/42 --pull-request REPO/43 --out snapshot.json
# Report the changes since the saved snapshot, then save the new snapshot if it is complete
bbr api get-pull-request-snapshot --since snapshot.json --out snapshot.json
```

## Resolve an account ID or UUID

Run `bbr api get-user --user-id ID --json`.
Use the exact ID supplied by the user. For a Bitbucket mention `@{ID}`, pass the ID without the mention wrapper.
The response has `uuid`, `account_id`, `display_name`, and `nickname`. This read does not require Workspace membership.
A public profile does not prove Repository access. Keep an unresolved mention literal if the lookup fails.

Files supplied through `--description-file` must not exceed 1 MiB.

## Resolve a member name to a UUID

When the user names a reviewer or another account, resolve that name in the selected Workspace:

1. Run `bbr api search-workspace-members --name 'Ada Lovelace' --json` with the user's name as the value.
   For several names in the same Workspace, use one command with repeated `--name` flags:
   `bbr api search-workspace-members --name 'Ada Lovelace' --name 'Grace Hopper' --json`.
   The command fetches the member list once for all names.
   If the request fails, report the error and stop this lookup.
2. Read the JSON array, which contains one group per supplied name in input order, including duplicate names.
   Each group contains `name` and `matches`. Each match contains `uuid`, `display_name`, and `nickname` directly.
   Use the complete matches without `--limit` to check for ambiguity.
   Apply these selection rules independently to each group:
   - For one result, use its UUID directly when the complete display name or nickname matches with only minor differences.
     Minor differences include casing, repeated spaces, umlaut spelling, or one character added, removed, or replaced.
     Treat `max mustermann` and `Max Mustermann` as the same name.
     Accept `jon doe` for `John Doe` when that query returns only this member.
     Accept `Jorg Muller` for `Jörg Müller` under the same condition.
   - For multiple results, ask the user to choose, even when one result matches exactly.
     Show each candidate's display name, nickname, and UUID.
   - For one result with larger differences or only a partial name match, ask the user to confirm that member.
3. If a group contains no matches, ask for a more complete name, nickname, or another Workspace.
   Search another Workspace only after the user selects it.
4. Pass the selected UUID to the command's existing `--reviewer` or `--uuid` option.
   Reviewer Verdict writes still use the Authenticated Account.

Done when a single result with only minor name differences or the user's selection supplies the UUID for the next command.

Search reads every member page before it ranks matches. It handles reversed name parts, omitted middle names, and small typos. German spelling forms are approximate matches, including `Jorg` for `Jörg` and `Mueller` for `Müller`. A complete spelling match ranks above a partial name match. Exact matches compare the complete display name or nickname, ignoring case differences and repeated spaces. A nickname match has no priority over another member's exact display-name match.

Use `list-workspace-members --json` to read the member directory without a name filter. Both commands need the `read:workspace:bitbucket` API token scope. Workspace membership does not prove Repository access.

## Branch and PullRequest workflow

Use `create-branch --repository REPO --name NAME --target REV` with a commit hash or an existing branch name as the target. Branch names exclude the `refs/heads/` prefix.

`create-pull-request` requires a title and a source branch. It creates a Ready PullRequest by default. Add `--draft true` for a Draft PullRequest. An omitted destination branch uses the Repository's main branch.

For a fork source, use `--source-repository WORKSPACE/SLUG` with `--source-branch NAME`. The selected Workspace and `--repository` identify the destination Repository.

Use `update-pull-request --repository REPO --pull-request-id 42 --draft false` to make a Draft PullRequest ready. Use `--draft true` to make it a draft. The command changes only supplied fields. An empty description clears the description.

Repeated `--reviewer UUID` options replace the complete reviewer list. `--clear-reviewers` sends an empty list. Do not combine `--reviewer` with `--clear-reviewers`. Without a reviewer flag, `create-pull-request` sends no reviewers and `update-pull-request` keeps them.

The Bitbucket web UI adds the Default Reviewers of the Repository to a new PullRequest. The API adds none. When the user wants these reviewers, add `--default-reviewers`. The command then sends the Default Reviewers and the `--reviewer` values. Add `--effective` to use the Effective Default Reviewers, which also include the Default Reviewers of the Project. The command leaves out the PullRequest Author. It prints a warning on stderr when a `--reviewer` value names the Author. On update, `--default-reviewers` replaces the reviewer list. Do not combine `--default-reviewers` with `--clear-reviewers`. Run `list-default-reviewers --repository SLUG` to show the Default Reviewers before a write.

Approval uses `set-verdict --repository REPO --pull-request-id 42 --verdict approved --expected-source-commit abc123` with the expected SourceCommit. `decline-pull-request` closes the PullRequest without merging. Decline is not a Reviewer Verdict.

## PullRequests by author or reviewer

`list-workspace-pull-requests` lists the PullRequests in the Workspace that one account authored (`--author UUID`) or reviews (`--reviewer UUID`). Use `whoami` for the Authenticated Account, or resolve a name to a UUID first. Without `--repository`, the command needs `--author` and reads the Workspace author endpoint. Bitbucket has no reviewer endpoint, so a reviewer search needs each Repository named with a repeated `--repository SLUG`. The command sends one request or more for each named Repository. Each row names its Repository by `full_name`.

## Commit lookup

`list-commit-pull-requests --repository REPO --commit HASH` lists PullRequests where Bitbucket reviewed the commit, including closed PullRequests. It follows pages by default. Use `--page`, `--pagelen`, `--no-follow`, and `--limit` to control the results.

The Pull Request Commit Links app must exist. Bitbucket installs it when someone selects `Go to pull request` on a commit's details page. Pending indexing fails with `PullRequestLinksIndexing`. Report the hint instead of treating that failure as an empty list. The command does not poll automatically. `NotFound` can also mean that links lack an index.

## Keep current

`bbr api --help` lists verbs. `bbr api VERB --help` defines flags. Follow help on conflict. Use the canonical terms Workspace, Workspace Member, Repository, Branch, PullRequest, Draft PullRequest, Ready PullRequest, Default Reviewer, Effective Default Reviewer, Comment, Task, Reviewer Verdict, and Authenticated Account.
