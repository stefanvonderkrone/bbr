# Show the Comment body in the text output of list-comments

Status: ready-for-agent
Blocked by: none

## Problem

Agents fetch and answer PullRequest Comments in many sessions. A 30-day retro of the sessions in one Repository found 21 sessions for this task. These sessions made 84 `list-comments` calls. The agents run `list-comments --json` because the text output has no Comment body. `runList` in `src/api/comments.zig` prints one line for each Comment:

```
#<comment-id> <author> [<path> <scope-state>]  resolved
```

The line has no parent id, no line number, no deleted state, and no body.

The JSON output costs 6 to 11k characters per call. Agents fetch it about 4 times per session, after each Reply.

## Proposal

- Make the text output one compact block for each Comment. The first line has the id, the author, the CommentScope, and the ScopeState. It also has the parent id of a Reply, the resolved state, and the deleted state. The body lines follow with an indent.
- Show an inline CommentScope as `path:line`, a File-level Comment as its path, and a Review-level Comment as `review`.
- Add `--state-filter UNRESOLVED|RESOLVED`, the same flag as `list-tasks`. The filter keeps or drops whole Threads.
- Keep the `--json` output format unchanged.

## Observation

`bbr api list-comments --repository <repository> --pull-request-id <id> --limit 1 --json` printed `[]`. The same call with `--limit 3` and no `--json` printed one Comment. On `main`, the text and JSON branches of `runList` print the same fetched list. So the code shows no interaction between `--limit` and `--json`.

## Acceptance criteria

- [ ] A test in `src/api/comments.zig` checks the text block of each kind of Comment. The kinds are an inline root, File-level, Review-level, a Reply, and a Deleted Comment.
- [ ] The same test checks a body with several lines, and each body line has the indent.
- [ ] A test in `src/api/comments.zig` checks `--state-filter UNRESOLVED`. It keeps an unresolved Thread and drops a resolved Thread, each with its Replies.
- [ ] A Reply takes the resolved state of its root Comment, because Bitbucket sets `resolution` only on the root.
- [ ] `--state-filter` with `--limit`, `--page`, or `--no-follow` fails with `BadRequest` before a request. A test in `src/api/comments.zig` checks this.
- [ ] A test in `src/api/comments.zig` checks that `--limit 1` gives the same first Comment in the text and JSON outputs.
- [ ] The existing JSON tests in `src/api/comments.zig` pass without a change to their expected fields.
- [ ] The `list-comments` row in `src/api/cli.zig` names `state-filter`, and the help describes the filter and the new text output.
- [ ] `skills/bbr/VERBS.md` has a recipe for the unresolved Threads. The recipe note "Bitbucket cannot filter resolution or parent" names the new flag.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `ready-for-agent`. The problem is still true on `main`, and the scope is clear.

- The text output on `main` is `#<id> <author> [<path> <scope-state>] resolved`. It has no body, no parent id, and no line.
- The flag name is `--state-filter`, because `list-tasks` uses the same flag and values for Tasks.
- Bitbucket rejects a `resolution` filter in `--query`. So the verb filters after it reads every page. Thus the filter does not mix with the page flags.
- The `--limit` observation does not show in the code. A test now pins the same result for both outputs.
- Changes: the glossary terms CommentScope, ScopeState, Thread, Reply, and Deleted Comment replace loose words. The criteria now name the test file.
