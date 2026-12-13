# 06: Download a missing GrammarLibrary from the release

Status: ready-for-agent
Blocked by: 04, 05
Spec: [M33 SPEC](../SPEC.md)

## What to build

A reviewer with a release build opens a File in a language that bbr never loaded on that machine.
bbr downloads the GrammarLibrary in the background, stores it, checks it, and loads it.
An offline reviewer sees plain text and one short status message for that Grammar.

- Add the downloader behind a transport seam, so tests use a fake transport and never reach the network.
  It follows the SPEC section "Download rules":
  - no `Authorization` header and its own client setup,
  - `https` on each redirect,
  - the M19 proxy policy and the system certificates,
  - a connect timeout and a total timeout,
  - the pinned size as the body limit,
  - raw bytes only.
- Write the body to a `.partial-` file in the store folder, check its size and SHA-256, and rename it into place.
  Create the folders with mode 0700 and the file with mode 0600.
  A download replaces a damaged file the same way.
- Add the settings `grammar_download` and `grammar_mirror` to `[highlight]` in `src/tui/config.zig`.
  A mirror must be an `https` URL.
- Connect the downloader to the loader. A release build looks in the store and the package folder, then downloads when `grammar_download = "auto"`.
  A development build never downloads.
- Follow the retry rule of the SPEC section "Loader states" and the default of question 1.
- Show one status message per Grammar for `failed` after the retry and for `unavailable`, as the SPEC section "Readiness event" says.

## Check

- `zig build test` passes. Check the exit code.
- Tests with the fake transport:
  - A good body ends in the store under its asset name with mode 0600, and the state becomes `ready`.
  - A body one byte longer than the pin stops at the limit, leaves no `.partial-` file, and gives `failed(too_large)`.
  - A body with a wrong digest leaves no `.partial-` file and gives `failed(digest_mismatch)`.
  - A damaged file in the store is replaced by a good download, and the state becomes `ready`.
  - A redirect to `http` gives `failed(network)`.
  - A transport that never answers ends with `failed(network)` after the timeout.
  - The request has no `Authorization` header, also when a Bitbucket Credential is stored.
  - The request goes through the configured proxy.
  - Two concurrent requests for one Grammar make one transport call.
  - After two failures, a third request makes no transport call.
  - `grammar_download = "never"` makes no transport call and gives `unavailable`.
- A config test rejects a `grammar_mirror` that is not `https`.
- A Presentation test shows one status message for ten Files of a failed Grammar.
- `tools/check_guard_mutations.py` gets entries for the body size limit and the `https` redirect rule.
  Each entry fails when its guard is removed.
