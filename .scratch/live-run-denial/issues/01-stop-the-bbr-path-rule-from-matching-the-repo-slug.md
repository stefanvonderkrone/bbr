# Stop the bbr path rule from matching the repo slug

Status: needs-triage
Blocked by: none

## Problem

`opencode.jsonc` has the shell deny rule `*/bbr *`. The rule stops an agent from starting bbr through a path, such as `zig-out/bin/bbr review`.

The rule also matches any command where the text `/bbr` is followed by a space. The GitHub repo slug `stefanvonderkrone/bbr` has this form. So the rule refuses ordinary commands that start no bbr process:

```sh
gh pr create --repo stefanvonderkrone/bbr --base main ...
gh run list --repo stefanvonderkrone/bbr --branch main
```

On 2026-12-20, the rule refused `gh pr create` three times while an agent opened PR #92. The agent first suspected that the operator refused the command. The same command without `--repo` passed, because `gh` reads the repo from the folder.

A worktree folder or a checkout path that ends in `/bbr` gets the same false refusal, for example `cd ~/src/bbr && zig build test`.

## Proposal

- Replace `*/bbr *` with rules that match only a path to the bbr executable. Examples are `*bin/bbr *`, `*bin/bbr`, `./bbr *`, and `*zig-out/bin/bbr*`. Triage decides the exact set.
- Keep the other bbr rules. The known limit of matching command text stays, as the comment in `opencode.jsonc` says. The fake Bitbucket server in `.scratch/bitbucket-fake-server/` stays the real fix.
- Add the refused forms to `ALLOWED` in `tools/check_live_run_denial.py` and to its test. Keep the live forms in `DENIED`.

## Acceptance criteria

- [ ] `gh pr create --repo stefanvonderkrone/bbr --base main` and `gh run list --repo stefanvonderkrone/bbr` are in `ALLOWED`, and the check passes for them.
- [ ] `cd /tmp/src/bbr && zig build test` is in `ALLOWED`.
- [ ] `zig-out/bin/bbr review`, `./zig-out/bin/bbr`, `/usr/local/bin/bbr --help`, and `bbr review` stay in `DENIED`.
- [ ] `tests/check_live_run_denial_test.py` fails before the rule change and passes after it.
- [ ] `python3 tools/check_live_run_denial.py` and `python3 tools/check_agent_docs.py` pass.
