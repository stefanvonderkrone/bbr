# 08: Publish GrammarLibraries with the release

Status: ready-for-agent
Blocked by: 03
Spec: [M33 SPEC](../SPEC.md)

## What to build

A release publishes the 29 GrammarLibraries of each of the four targets next to the archives.
The archive stays `linked` in this ticket. Ticket 09 switches it.

- `.github/workflows/release.yml` gets a step on each runner that builds the GrammarLibraries and their pins with `-Drelease-tag=<tag>`.
  The step uploads the GrammarLibraries under their asset names, next to the archive.
  It also uploads a list file with the asset names and their SHA-256.
- `tools/publish_release.py` expects the four archives, `SHA256SUMS`, and the 116 GrammarLibraries that the four lists name.
  - `SHA256SUMS` lists each GrammarLibrary.
  - The final check compares the remote asset names with that set, as it does today.
  - Publication never deletes an asset.
  - A second run for the same tag with a different digest fails and names the asset, as the SPEC section "Release publication" says.
- The asset name of each GrammarLibrary must equal the `asset_name` of its pin.
  The SHA-256 in `SHA256SUMS` must equal the pin.
- `THIRD_PARTY_NOTICES` keeps the license of each parser.

## Check

- `python3 -m unittest tests/publish_release_test.py` passes with new cases:
  - A missing GrammarLibrary fails the check and names the asset.
  - An asset that no list names fails the check.
  - A GrammarLibrary whose digest differs from its asset name fails the check.
  - A second run with the same asset names publishes nothing new and deletes nothing.
- `zig build test` passes. Check the exit code.
- Run the workflow on a fork, or in a dry-run mode if the workflow has one.
  Record the asset count and the workflow time in the ticket comments.
  Compare the SHA-256 of each runner-built GrammarLibrary with a local build of the same commit for that target.
  Record any difference, because the SPEC assumes byte-equal builds between machines.
  If no run is possible, say so in the comments and leave the run to ticket 09.
