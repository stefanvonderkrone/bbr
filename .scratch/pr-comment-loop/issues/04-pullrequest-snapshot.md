# Read a PullRequest snapshot in one command

Status: resolved
Blocked by: 01

## Problem

Agents check several related PullRequests for new review activity. One example is a split change with one PullRequest each in three Repositories. A retro found four of these checks on November 5 and 6. Together they used 73 tool calls and returned about 196,000 characters.

In each check, the agent did the same steps:

- read the bbr skill, `VERBS.md`, and the `--help` of each verb
- wrote a Python collector around `bbr api ... --json`
- fetched the Comments, Tasks, and Reviewer Verdicts of each PullRequest
- separated root Comments from Replies by hand

On `main`, `bbr api` has one verb for each resource. No verb reads several PullRequests or groups Comments into Threads.

## Proposal

Add the read-only `bbr api` verb `get-pull-request-snapshot`. It reads one or more PullRequests and prints one snapshot.

- The input is one or more `--pull-request REPO/ID` flags, such as `--pull-request sample/42`. Each value holds one Repository and PullRequest id pair. The pairs can be in different Repositories of the selected Workspace.
- A value with no `/`, an empty part, or an id that is not a number fails as a usage error. The error name follows the errors in `src/api/cli.zig`.
- For each PullRequest, the snapshot has:
  - the SourceCommit and the PullRequest state
  - each Thread: the root Comment, then its Replies in order
  - for each Comment: the id, the author, the CommentScope, and the ScopeState
  - for each Comment: the resolved state, the deleted state, and the raw body
  - the Tasks with their id, content, and state
  - the Reviewer Verdict of each participant
- The verb follows all pages.
- When a fetch fails, the snapshot marks that part of that PullRequest as incomplete. It never shows a partial list as complete.
- With an incomplete part, the verb still prints the snapshot and saves it with `--out`. Then it exits with a non-zero status. Ticket 05 limits the save when `--since` names the same file.
- The text output is compact and uses the Comment block of ticket 01. `--json` gives the complete structure.
- `--out PATH` saves the JSON snapshot for ticket 05. The JSON has a format version, so ticket 05 can refuse a file in an unknown format. The JSON also records the Workspace, so ticket 05 can refuse a file from a different Workspace.

The client already has the parts. `getPullRequest` in `src/bitbucket/client.zig` returns the SourceCommit and the Reviewer Verdicts. `listTasks` returns the Tasks.

## Acceptance criteria

- [x] A test with `FakeHttpClient` checks that one command reads a snapshot of two PullRequests in different Repositories.
- [x] For each PullRequest, a test checks the SourceCommit, the Threads with their Replies, and the Reviewer Verdicts. It also checks the id, content, and state of each Task.
- [x] A test checks the id, author, CommentScope, ScopeState, resolved state, and deleted state of each Comment. It includes a Deleted Comment.
- [x] A test checks that the JSON output keeps the raw body of a Comment byte for byte.
- [x] A test checks that a failed page fetch marks that part of the PullRequest as incomplete. The verb prints and saves the marked snapshot, and then exits with a non-zero status.
- [x] A test checks that `--out PATH` writes the JSON snapshot with its format version and its Workspace.
- [x] A test checks that the verb sends only GET requests.
- [x] A test checks that a malformed `--pull-request` value fails before the verb sends a request.
- [x] The verb has a row in `src/api/cli.zig`. The help and `skills/bbr/VERBS.md` describe the verb. The tests `every verb's help usage shows exactly the flags of its row` and `skills/bbr/VERBS.md lists every bbr api verb once` check them.
- [x] The tests are in the `src/api/` file of the verb.
- [x] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `needs-info`. The user decided the open questions on 2026-12-06, so the state is now `ready-for-agent`.

Decisions:

- The verb name is `get-pull-request-snapshot`. The `get-` prefix marks a read, like `get-pull-request`.
- A call names each PullRequest with a repeated `--pull-request REPO/ID` flag. Each value holds one pair, so a missing flag cannot shift the later pairs.

Changes:

- The ticket is now blocked by 01, so both verbs share one Comment block format.
- The snapshot now holds the deleted state of each Comment, because ticket 05 reports deleted Comments.
- The JSON now has a format version for ticket 05.
- The ticket now uses the glossary terms SourceCommit, CommentScope, ScopeState, and Thread.
- Each test criterion now states its check, and the criteria name the test file.
- The snapshot now holds the id and content of each Task, because ticket 05 reports Task changes.
- The incomplete case now prints and saves the snapshot before the non-zero exit.
- The session titles of the retro are gone.
- The new verb file and its tests go in `src/api/`.

## Completion

The verb `get-pull-request-snapshot` is in `src/api/snapshots.zig`. Its row is in `src/api/cli.zig`.

- Each `--pull-request REPO/ID` names one PullRequest. A repeated pair is read once.
- Each PullRequest has three parts: `details`, `threads`, and `tasks`. A part is either `complete` or `incomplete` with the error name. So no partial list can show as complete.
- Without the details, the threads are incomplete too, because the ScopeState needs the SourceCommit.
- `threadPlaces` and `printCommentBlock` in `src/api/comments.zig` are shared with `list-comments`. They are not copied.
- The JSON has `format_version` 1 and `workspace`. `--out` writes the JSON before stdout.
- Each failed request has one diagnostic record. The summary `IncompleteSnapshot` goes through `cli_failure.fail`, so the boundary writes no second record.
- `skills/bbr/VERBS.md` has a recipe and a bullet for the verb.

Checks:

- `zig build test` passes with exit 0.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py` passes.

Review: Open Code Review on `main..pullrequest-snapshot` ran two rounds. Round 1 found a second record of the incomplete snapshot and an unexplained recipe placeholder. Both are fixed. Round 2 found zero defects.

Commits on the branch `pullrequest-snapshot`:

- `0b015e90` api: share the Thread places and the Comment block of list-comments
- `ed5fe9c4` api: add get-pull-request-snapshot
- `1a125d10` api: record an incomplete snapshot once and name REPO in the recipe

## Comments

On 2026-12-07 the user decided to keep the current behavior after a failed details read. The snapshot then marks the Threads as incomplete. The verb skips the Comment reads, because the ScopeState of a Comment needs the SourceCommit.
