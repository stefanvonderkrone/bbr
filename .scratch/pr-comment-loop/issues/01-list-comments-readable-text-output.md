# Show the Comment body in the text output of list-comments

Status: claimed
Claimed by: Worktree /Volumes/Work/t3-code/comment-text-output
Blocked by: none

## Problem

Agents fetch and answer PullRequest Comments in many sessions. A 30-day retro of the sessions in one Repository found 21 sessions for this task. These sessions made 84 `list-comments` calls. The agents run `list-comments --json` because the text output has no Comment body. `runList` in `src/api/comments.zig` prints one line for each Comment:

```
#<comment-id> <author> [<path> <scope-state>]  resolved
```

The line has no parent id, no line number, no deleted state, and no body.

The JSON output costs 6 to 11k characters per call. Agents fetch it about 4 times per session, after each Reply.

## Proposal

- Make the text output one compact block for each Comment. The first line has the id, the author, the CommentScope, and the ScopeState. It also has the parent id of a Reply, the resolved state, and the deleted state. A Reply block shows the resolved state of its Thread. The body lines follow with an indent.
- Show an inline CommentScope with its diff side and its line range, such as `path:new:8` or `path:old:3-5`. An old-side and a new-side Comment on the same line then differ. An Anchor with both sides shows the new side, as `Anchor.top` does. Show a File-level Comment as its path, and a Review-level Comment as `review`.
- Add `--state-filter UNRESOLVED|RESOLVED`, the same flag as `list-tasks`. The filter keeps or drops whole Threads.
- Keep the `--json` output format unchanged.

## Observation

`bbr api list-comments --repository <repository> --pull-request-id <id> --limit 1 --json` printed `[]`. A call with `--limit 3` and no `--json` printed one Comment. On `main`, the text and JSON branches of `runList` print the same fetched list. So the code shows no interaction between `--limit` and `--json`.

## Acceptance criteria

- [ ] A test in `src/api/comments.zig` checks the text block of each kind of Comment. The kinds are an inline root, a File-level Comment, a Review-level Comment, a Reply, and a Deleted Comment.
- [ ] The same test checks a body with several lines, and each body line has the indent.
- [ ] The same test checks an old-side and a new-side Comment on the same line number. Their CommentScopes differ. It also checks a range with two endpoints, and an Anchor with both sides.
- [ ] A test in `src/api/comments.zig` checks `--state-filter UNRESOLVED`. It keeps an unresolved Thread and drops a resolved Thread, each with its Replies.
- [ ] The filter and the Reply block read the resolved state from the root Comment. The verb finds the root through the parent chain, because the Thread holds the resolved flag.
- [ ] A test in `src/api/comments.zig` checks a Reply to a Reply with no `resolution` field in a resolved Thread. The text block and the filter both treat it as resolved.
- [ ] The JSON `resolved` field of a Reply keeps its value from `main`, so the JSON format does not change. The same test checks it.
- [ ] `--state-filter` with `--query`, `--limit`, `--page`, or `--no-follow` fails with `BadRequest` before a request. A `--query` can remove a Thread root. Its Replies stay. The filter then cannot find the resolved state. A test in `src/api/comments.zig` checks this.
- [ ] A test in `src/api/comments.zig` checks that `--limit 1` gives the same first Comment in the text and JSON outputs.
- [ ] The existing JSON tests in `src/api/comments.zig` pass without a change to their expected fields.
- [ ] The `list-comments` row in `src/api/cli.zig` names `state-filter`. The help describes the filter and the new text output. The test `every verb's help usage shows exactly the flags of its row` checks the row.
- [ ] `skills/bbr/VERBS.md` has a recipe for the unresolved Threads. The recipe note "Bitbucket cannot filter resolution or parent" names the new flag. The test `every command in the bbr skill parses through its CLI handler` checks the recipe.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `ready-for-agent`. The problem is still true on `main`, and the scope is clear.

- The text output on `main` is `#<comment-id> <author> [<path> <scope-state>]  resolved`. It has no body, no parent id, and no line.
- The flag name is `--state-filter`, because `list-tasks` uses the same flag and values for Tasks.
- Bitbucket rejects a `resolution` filter in `--query`. So the verb filters after it reads every page. Thus the filter does not mix with the page flags.
- The `--limit` observation does not show in the code. A test now pins the same result for both outputs.
- Changes: the glossary terms CommentScope, ScopeState, Thread, Reply, and Deleted Comment replace loose words. The criteria now name the test file.
