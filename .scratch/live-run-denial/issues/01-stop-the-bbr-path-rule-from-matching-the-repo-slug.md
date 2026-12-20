# Stop the bbr path rule from matching the repo slug

Status: resolved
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

- [x] `gh pr create --repo stefanvonderkrone/bbr --base main` and `gh run list --repo stefanvonderkrone/bbr` are in `ALLOWED`, and the check passes for them.
- [x] `cd /tmp/src/bbr && zig build test` is in `ALLOWED`.
- [x] `zig-out/bin/bbr review`, `./zig-out/bin/bbr`, `/usr/local/bin/bbr --help`, and `bbr review` stay in `DENIED`.
- [x] `tests/check_live_run_denial_test.py` fails before the rule change and passes after it.
- [x] `python3 tools/check_live_run_denial.py` and `python3 tools/check_agent_docs.py` pass.

## Resolution

Five rules replace `*/bbr *`: `*/bin/bbr *`, `bin/bbr *`, `* bin/bbr *`, `./bbr *`, and `* ./bbr *`. OpenCode anchors the match at both ends, and `*` crosses `/`. A trailing ` *` also matches no arguments, so a path with no arguments needs no rule of its own.

- `bin` must start a word or follow `/`. A first try with `*bin/bbr *` also refused slugs and folders such as `robin/bbr`.
- The `* ./bbr *` and `* bin/bbr *` rules keep the coverage that `*/bbr *` gave after a wrapper, such as `timeout 5 ./bbr demo` and `FOO=1 ./bbr demo`. A chained form such as `cd x&&./bbr demo` needs no rule, because OpenCode matches each subcommand on its own. A plain word `bbr` still needs the `*=* bbr *` and `timeout * bbr *` forms, because `* bbr *` would refuse `grep bbr src/main.zig`.
- `*zig-out/bin/bbr*` adds nothing and would also refuse `./zig-out/bin/bbr-bench`.

The checker fails on a rule that decides no listed command, so the set has no spare rule.

On 2026-12-20, agent sessions measured how OpenCode splits a shell command. The probes used the rule `. *.env*` and a file that does not exist. `cd /tmp; . x.env`, `cd /tmp&&. x.env`, `cd /tmp||. x.env`, `true|. x.env`, `true&. x.env`, and the same command after a line end were refused. `true|. x.sh` ran. `sh -c true; echo bbr` ran, so OpenCode does not match the whole text. `sh -c 'true;. x.env'` ran, so the text in quotes stays one subcommand. The OpenCode permissions page agrees: "compound commands may produce several" resources, and "Any `deny` denies the operation". `subcommands` in `tools/check_live_run_denial.py` models this split. The split showed that the old comment in `opencode.jsonc` was false. `echo x; bbr` and `cat .env | head -1` are refused, and both are now in `DENIED`.

The known limits are in the comment in `opencode.jsonc`. A bbr binary outside a `bin` folder stays open through any path but `./bbr`, such as `../bbr` or `~/src/bbr/bbr`. The old rule `*/bbr *` refused these paths. A command that only names the path, such as `ls ./bbr`, is refused.
