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

## Judgment

- Choose the ErrorOrigin of the completion that must clear its error.
- Keep the shown message on a maintenance failure. Record a dropped user input and show its failure.
- Keep published Session content immutable, including content that a mutable alias can reach.
- Reserve storage before a rebuild loop when its final size is known.
- Hold cached File content while a view reads it.
