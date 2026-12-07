# bbr

bbr is a Zig terminal app for local Git and Bitbucket Cloud pull request review.

## Verify

- `zig build test`. Check the exit code.
- `zig fmt --check src build.zig tests`.
- `python3 tools/check_agent_docs.py`.

## Work

Tickets and specs live under `.scratch/`.
Use needs-triage, needs-info, ready-for-agent, ready-for-human, or wontfix.
The tracker also accepts open, claimed, resolved, done, and completed.
Read the relevant decisions in `docs/adr/` before you change a decision.
