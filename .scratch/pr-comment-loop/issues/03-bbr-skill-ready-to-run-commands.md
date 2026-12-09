# Add ready-to-run PullRequest Comment loop commands to the bbr skill

Status: claimed
Claimed by: worktree bbr-skill-ready-commands
Blocked by: 01, 02, 04, 05, 06

## Problem

In the retro, agents ran `bbr … --help` 88 times in 32 sessions. Each session also loaded `SKILL.md` and `VERBS.md`, about 15k characters together. Most of these sessions only fetched and answered PullRequest Comments.

On `main`, step 3 of `skills/bbr/SKILL.md` no longer makes `--help` mandatory. It tells the agent to copy a recipe or example from `skills/bbr/VERBS.md`. The test `every command in the bbr skill parses through its CLI handler` checks each copied command. But the recipes still need `--repository` and `--pull-request-id`, and they read the Comments only as JSON. `SKILL.md` has no section for the PullRequest Comment loop.

## Proposal

- Add a short section to `skills/bbr/SKILL.md` for the PullRequest Comment loop. It has complete commands to list the unresolved Threads, reply to a Comment, and resolve a Thread. It marks the reply and resolve commands as writes.
- The commands use the text output and `--state-filter` of ticket 01, and the AdjacentPullRequest default of ticket 02.
- Add complete commands to read a snapshot of several PullRequests and to report the changes since a saved snapshot. These commands use the verb of ticket 04 and `--since` of ticket 05.
- Update the recipes in `skills/bbr/VERBS.md` to the same commands. Keep the unresolved Threads recipe of ticket 01.
- Keep `--help` as the fallback for a flag that no recipe shows.

## Acceptance criteria

- [ ] `skills/bbr/SKILL.md` has a PullRequest Comment loop section with complete commands to list the unresolved Threads, reply, and resolve.
- [ ] The section marks the reply and resolve commands as writes.
- [ ] The recipes in `skills/bbr/VERBS.md` use the same commands as the section.
- [ ] `skills/bbr/SKILL.md` has complete commands to read a snapshot and to report the changes since a saved snapshot.
- [ ] The test `every command in the bbr skill parses through its CLI handler` in `src/api/cli.zig` passes for each new command.
- [ ] The test `skills/bbr/VERBS.md lists every bbr api verb once` in `src/api/cli.zig` passes.
- [ ] `python3 tools/check_agent_docs.py` passes.
- [ ] `zig build test` passes.

## Triage

Triaged on 2026-12-06 as `ready-for-agent`. The skill change is clear when tickets 01, 02, 04, and 05 are resolved.

- The blockers are right. The commands use the flags, the default, and the verb of these four tickets.
- Ticket 02 gives the AdjacentPullRequest default to all six Comment verbs. A root `create-comment` still needs `--pull-request-id`.
- Ticket 04 names the verb `get-pull-request-snapshot`. A call names each PullRequest with a repeated `--pull-request REPO/ID` flag.
- Changes: the problem no longer says that step 3 makes `--help` mandatory, because `main` changed step 3. The title now names the remaining work.
- Changes: the manual check against `--help` is gone, because the copied-command test checks each command.
- Changes: the copy to `~/.agents/skills/bbr` is gone. That copy is the local install of the user, and no check in the repo reads it.
