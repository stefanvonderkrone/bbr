# Add ready-to-run PullRequest Comment loop commands to the bbr skill

Status: resolved
Blocked by: 01, 02, 04, 05, 06

## Problem

In the retro, agents ran `bbr … --help` 88 times in 32 sessions. Each session also loaded `SKILL.md` and `VERBS.md`. At the retro, the two files had about 15k characters together. Most of these sessions only fetched and answered PullRequest Comments.

On `main`, step 3 of `skills/bbr/SKILL.md` no longer makes `--help` mandatory. It tells the agent to copy a recipe or example from `skills/bbr/VERBS.md`. The test `every command in the bbr skill parses through its CLI handler` checks each copied command. But the recipes still need `--repository` and `--pull-request-id`, and they read the Comments only as JSON. `SKILL.md` has no section for the PullRequest Comment loop.

## Proposal

- Add a short section to `skills/bbr/SKILL.md` for the PullRequest Comment loop. It has complete commands to list the unresolved Threads, reply to a Comment, and resolve a Thread. It marks the reply and resolve commands as writes.
- The commands use the text output and `--state-filter` of ticket 01, and the AdjacentPullRequest default of ticket 02.
- Add complete commands to read a snapshot of several PullRequests and to report the changes since a saved snapshot. These commands use the verb of ticket 04 and `--since` of ticket 05.
- Update the recipes in `skills/bbr/VERBS.md` to the same commands. Keep the unresolved Threads recipe of ticket 01.
- Keep `--help` as the fallback for a flag that no recipe shows.

## Acceptance criteria

- [x] `skills/bbr/SKILL.md` has a PullRequest Comment loop section with complete commands to list the unresolved Threads, reply, and resolve.
- [x] The section marks the reply and resolve commands as writes.
- [x] The recipes in `skills/bbr/VERBS.md` use the same commands as the section.
- [x] `skills/bbr/SKILL.md` has complete commands to read a snapshot and to report the changes since a saved snapshot.
- [x] The test `every command in the bbr skill parses through its CLI handler` in `src/api/cli.zig` passes for each new command.
- [x] The test `skills/bbr/VERBS.md lists every bbr api verb once` in `src/api/cli.zig` passes.
- [x] `python3 tools/check_agent_docs.py` passes.
- [x] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `ready-for-agent`. The skill change is clear when tickets 01, 02, 04, and 05 are resolved.

- The blockers are right. The commands use the flags, the default, and the verb of these four tickets.
- Ticket 02 gives the AdjacentPullRequest default to all six Comment verbs. A root `create-comment` still needs `--pull-request-id`.
- Ticket 04 names the verb `get-pull-request-snapshot`. A call names each PullRequest with a repeated `--pull-request REPO/ID` flag.
- Changes: the problem no longer says that step 3 makes `--help` mandatory, because `main` changed step 3. The title now names the remaining work.
- Changes: the manual check against `--help` is gone, because the copied-command test checks each command.
- Changes: the copy to `~/.agents/skills/bbr` is gone. That copy is the local install of the user, and no check in the repo reads it.

## Completion

`skills/bbr/SKILL.md` has a new section `PullRequest Comment loop`. It has seven complete commands:

- `list-comments --state-filter UNRESOLVED` reads the unresolved Threads with each Comment body.
- `create-comment --parent-id 7 --body-file reply.md` replies. The comment line marks it as a write.
- `resolve-comment --comment-id 7` resolves a Thread. The comment line marks it as a write.
- `list-pull-requests --repository REPO --source-branch ...` finds the PullRequest id for the next two commands. It uses `--json`, because only the JSON names the source Repository.
- `list-tasks --repository REPO --pull-request-id 42 --state-filter UNRESOLVED` reads each Task on one line. The comment names `--json` for the raw line breaks.
- `get-pull-request-snapshot --pull-request REPO/42 --pull-request REPO/43 --out snapshot.json` reads and saves the first snapshot. The comment says to run it once, because it also saves an incomplete snapshot.
- `get-pull-request-snapshot --since snapshot.json --out snapshot.json` reports the changes and saves the new snapshot.

The Comment commands use the AdjacentPullRequest default. The Task and snapshot commands need the PullRequest id. So the section keeps the `list-pull-requests` lookup.

Step 2 of `SKILL.md` sends the list, reply, resolve, Task list, and snapshot work to this section. That work then skips `VERBS.md`. Other Comment and Task verbs still use `VERBS.md`.

The recipes in `skills/bbr/VERBS.md` start with the same seven commands. The old `list-comments --json` recipes are gone, because the text output now shows each Comment body. The `--query` and `get-comment` recipes now use the AdjacentPullRequest default. The snapshot bullet and the AdjacentPullRequest rules are shorter. `--help` has the full rules.

The install steps moved from `SKILL.md` to `README.md`, because only a person runs them. `README.md` now installs and updates the skill with the `skills` CLI.

The new test `skills/bbr/VERBS.md recipes repeat the PullRequest Comment loop block of skills/bbr/SKILL.md` is in `src/api/cli.zig`. It keeps the two files in step. It compares the whole block, so it also checks the write marks. With the write mark removed from the reply comment in `VERBS.md`, the test fails.

Size in characters:

| File | Before | After |
| --- | --- | --- |
| `skills/bbr/SKILL.md` | 9,928 | 11,866 |
| `skills/bbr/VERBS.md` | 10,282 | 10,540 |
| Both | 20,210 | 22,406 |

The total grows by 2,196 characters. But a Comment loop session now loads only `SKILL.md`, which is 11,866 characters instead of 20,210.

Checks:

- `zig build test` passes.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py` passes.

## Comments

On 2026-12-10 a live probe checked the note "Resolve takes a Thread root" in `SKILL.md`. `resolve-comment` with the id of a Reply failed. Bitbucket answered `Forbidden: Comment is not a top-level comment`. So the note stays.
