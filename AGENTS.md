# bbr

bbr is a Zig terminal app for local Git and Bitbucket Cloud pull request review.

## Verify

- `zig build test`. Check the exit code.
- `zig fmt --check src build.zig tests`.
- `python3 tools/check_agent_docs.py`.
- `python3 tools/check_live_run_denial.py` after a change to `opencode.jsonc` or to a `build.zig` step.

Never start `bbr`, `zig build run`, or a `zig build` step that reads the Credential, not even with `--help`. Never read `.env`, `auth.toml`, or the Keychain. A check that needs the live environment goes into its ticket as `ready-for-human`.

## Work

Tickets and specs live under `.scratch/`.
Use needs-triage, needs-info, ready-for-agent, ready-for-human, or wontfix.
The tracker also accepts open, claimed, resolved, done, and completed.
Read the relevant decisions in `docs/adr/` before you change a decision.
