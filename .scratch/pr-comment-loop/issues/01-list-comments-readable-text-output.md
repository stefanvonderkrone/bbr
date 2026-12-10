# Show the Comment body in the text output of list-comments

Status: resolved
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

- [x] A test in `src/api/comments.zig` checks the text block of each kind of Comment. The kinds are an inline root, a File-level Comment, a Review-level Comment, a Reply, and a Deleted Comment.
- [x] The same test checks a body with several lines, and each body line has the indent.
- [x] The same test checks an old-side and a new-side Comment on the same line number. Their CommentScopes differ. It also checks a range with two endpoints, and an Anchor with both sides.
- [x] A test in `src/api/comments.zig` checks `--state-filter UNRESOLVED`. It keeps an unresolved Thread and drops a resolved Thread, each with its Replies.
- [x] The filter and the Reply block read the resolved state from the root Comment. The verb finds the root through the parent chain, because the Thread holds the resolved flag.
- [x] A test in `src/api/comments.zig` checks a Reply to a Reply with no `resolution` field in a resolved Thread. The text block and the filter both treat it as resolved.
- [x] The JSON `resolved` field of a Reply keeps its value from `main`, so the JSON format does not change. The same test checks it.
- [x] `--state-filter` with `--query`, `--limit`, `--page`, or `--no-follow` fails with `BadRequest` before a request. A `--query` can remove a Thread root. Its Replies stay. The filter then cannot find the resolved state. A test in `src/api/comments.zig` checks this.
- [x] A test in `src/api/comments.zig` checks that `--limit 1` gives the same first Comment in the text and JSON outputs.
- [x] The existing JSON tests in `src/api/comments.zig` pass without a change to their expected fields.
- [x] The `list-comments` row in `src/api/cli.zig` names `state-filter`. The help describes the filter and the new text output. The test `every verb's help usage shows exactly the flags of its row` checks the row.
- [x] `skills/bbr/VERBS.md` has a recipe for the unresolved Threads. The recipe note "Bitbucket cannot filter resolution or parent" names the new flag. The test `every command in the bbr skill parses through its CLI handler` checks the recipe.
- [x] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `ready-for-agent`. The problem is still true on `main`, and the scope is clear.

- The text output on `main` is `#<comment-id> <author> [<path> <scope-state>]  resolved`. It has no body, no parent id, and no line.
- The flag name is `--state-filter`, because `list-tasks` uses the same flag and values for Tasks.
- Bitbucket rejects a `resolution` filter in `--query`. So the verb filters after it reads every page. Thus the filter does not mix with the page flags.
- The `--limit` observation does not show in the code. A test now pins the same result for both outputs.
- Changes: the glossary terms CommentScope, ScopeState, Thread, Reply, and Deleted Comment replace loose words. The criteria now name the test file.

## Completion

The text output of `list-comments` now prints one block for each Comment. The header has the id, the author, the CommentScope, and the ScopeState. A Reply shows `reply #PARENT` instead of the scope and the ScopeState. The markers are `resolved`, `deleted`, and `thread-state-unknown`. Each body line has a two-space indent. The verb trims a CR at the end of each body line.

An inline CommentScope shows as `path:new:N`, `path:old:N`, or a range such as `path:new:N-M`. An Anchor with both sides shows the new side.

`--state-filter RESOLVED|UNRESOLVED` keeps or drops whole Threads. The verb finds the Thread root through the parent chain. A Reply whose root is not in the list has an unknown Thread state. The filter drops it. The JSON `resolved` field of a Reply keeps its value from `main`.

The `--limit` observation had a cause in the code. `listPages` in `src/bitbucket/client.zig` counted a Deleted Comment toward the limit. Then the prune dropped it, so `--limit 1` printed no Comment. Now a Deleted Comment never counts toward the limit. A Deleted Comment that the verb keeps for its Reply is extra.

Tests in `src/api/comments.zig`:

- `api comments list text blocks show scopes sides ranges replies deleted state and body lines`
- `api comments state filter keeps whole Threads in text and JSON without changing Reply resolved fields`
- `api comments state filter rejects partial Thread options and conflicting values before any request`
- `api comments limit one gives the same first Comment in text and JSON`
- `api comments limit counts a kept Deleted Comment root outside the limit`
- `api comments list handles missing parents and cycles without changing Comment values`

The `--limit 1` test fails on the old limit count.

Checks:

- `zig build test` passed.
- `zig fmt --check src build.zig tests` passed.
- `python3 tools/check_agent_docs.py` passed.

Review: four Open Code Review rounds. Round one found three defects. Round two found two defects. Round three found one defect. The fixes are in the commits. Round four found no defect.

Commits: the commits on the branch `comment-text-output` after `main`.

## Comments

User decisions on 2026-12-06:

- `--limit` counts only live Comments. The user accepts this change.
- `thread-state-unknown` stays. An agent reads it as a missing root and fetches the root. The bound on the parent chain is only a guard against a loop.
- The help and the `skills/bbr/VERBS.md` note tell the agent what to do for `thread-state-unknown`. It runs `get-comment` with the parent id of the Reply. The parent can be a Reply too. So the agent repeats with each parent id until the Comment has no parent. Or it lists again without `--limit`, `--page`, `--no-follow`, and `--query`.
