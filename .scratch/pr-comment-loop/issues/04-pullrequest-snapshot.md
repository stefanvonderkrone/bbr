# Read a PullRequest snapshot in one command

Status: needs-info
Blocked by: 01

## Problem

Agents check several related PullRequests for new review activity. One example is a split change with one PullRequest each in three Repositories. A retro found four of these checks on November 5 and 6. Together they used 73 tool calls and returned about 196,000 characters.

In each check, the agent did the same steps:

- read the bbr skill, `VERBS.md`, and the `--help` of each verb
- wrote a Python collector around `bbr api ... --json`
- fetched the Comments, Tasks, and Reviewer Verdicts of each PullRequest
- separated root Comments from Replies by hand

Examples: the sessions "Fetch both PR comments", "Check split cluster findings", and "Check three split PRs".

On `main`, `bbr api` has one verb for each resource. No verb reads several PullRequests or groups Comments into Threads.

## Proposal

Add a read-only `bbr api` verb that reads one or more PullRequests and prints one snapshot.

- The input is one or more Repository and PullRequest id pairs. The pairs can be in different Repositories of the selected Workspace.
- For each PullRequest, the snapshot has:
  - the SourceCommit and the PullRequest state
  - each Thread: the root Comment, then its Replies in order
  - for each Comment: the id, the author, the CommentScope, the ScopeState, the resolved state, the deleted state, and the raw body
  - the Tasks with their state
  - the Reviewer Verdict of each participant
- The verb follows all pages.
- When a fetch fails or stops early, the snapshot marks that part of that PullRequest as incomplete. It never shows a partial list as complete.
- The text output is compact and uses the Comment block of ticket 01. `--json` gives the complete structure.
- `--out PATH` saves the JSON snapshot for ticket 05. The JSON has a format version, so ticket 05 can refuse a file in an unknown format.

The client already has the parts. `getPullRequest` in `src/bitbucket/client.zig` returns the SourceCommit and the Reviewer Verdicts. `listTasks` returns the Tasks.

## Acceptance criteria

- [ ] A test with `FakeHttpClient` checks that one command reads a snapshot of two PullRequests in different Repositories.
- [ ] For each PullRequest, a test checks the SourceCommit, the Threads with their Replies, the Tasks, and the Reviewer Verdicts.
- [ ] A test checks that the snapshot keeps the raw body of a Comment byte for byte.
- [ ] A test checks that a failed page fetch marks that part of the PullRequest as incomplete. The verb then fails with a non-zero exit.
- [ ] A test checks that `--out PATH` writes the JSON snapshot with its format version.
- [ ] A test checks that the verb sends only GET requests.
- [ ] The verb has a row in `src/api/cli.zig`. The help and `skills/bbr/VERBS.md` describe the verb.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `needs-info`. The scope is clear, but the user must name the verb and its input form.

Questions:

1. What is the name of the verb?
   - `get-pull-request-snapshot`. Recommended, because the `get-` prefix marks a read, like `get-pull-request`.
   - `snapshot-pull-requests`. The verb name then says that it reads several PullRequests.
   - `review-status`. This name is short, but it uses no glossary term.
2. How does a call name each PullRequest?
   - A repeated `--pull-request REPO/ID`, such as `--pull-request sample/42`. Recommended, because each value holds one pair.
   - Repeated `--repository` and `--pull-request-id` flags, paired by order. A missing flag then shifts every later pair.

Changes:

- The ticket is now blocked by 01, so both verbs share one Comment block format.
- The snapshot now holds the deleted state of each Comment, because ticket 05 reports deleted Comments.
- The JSON now has a format version for ticket 05.
- The ticket now uses the glossary terms SourceCommit, CommentScope, ScopeState, and Thread.
- Each criterion now names a test.
- The new verb file and its tests go in `src/api/`.
