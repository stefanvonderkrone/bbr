# Exit 1 when the Credential is missing

Status: resolved
Blocked by: none

## Problem

A CLI failure must exit with status 1, as [ADR 0014](../../../docs/adr/0014-a-failure-is-recorded-once-and-error-reported-marks-it.md) says. Bad usage and a closed `BBR_ALLOW_*` switch follow this rule. These paths in `src/main.zig` still exit 0 after a failure:

- When `auth.resolve` fails, bbr prints `bbr: missing credential: <error>` and returns. The process exits 0. So a script that calls `bbr <repo> <id>` without a Credential passes.
- bbr reads the Credential before it validates the arguments. So `bbr <repo> <bad-id>` without a Credential reports the missing Credential and exits 0. It does not report the bad id.
- `check-blobs` without a Credential prints `skipped: blob checker needs a login ...` and exits 0.
- An `error.InvalidAuthFile` returns without a message on both paths, and the process exits 0.

`checkBlobsRun` also sends `getPullRequest` before it validates its argument groups. A bad class, side, or missing path fails only after a live request.

## Proposal

- A missing or invalid Credential records the failure once and exits 1, on the main path and in `check-blobs`.
- Decide in triage if `check-blobs` keeps "skipped" as a successful result for CI. If it does, document the reason.
- Validate all arguments before bbr reads the Credential, so bad usage wins over a missing Credential.
- `checkBlobsRun` validates every argument group before its first request.

## Acceptance

- Tests in `tests/record_once_cli_test.py` check status 1, one record, and the record phase for: no Credential, no Credential plus a bad id, `check-blobs` without a Credential, and `check-blobs` with a bad class. Each test fails before the fix.
- The `check-blobs` bad-class test proves that no request ran.
- The README states the new exit codes.

## Triage

The operator decided on 2026-12-11:

- `check-blobs` without a Credential exits 1. No CI job runs it, and live checks stay out of CI.
- Every command validates its arguments before it reads the Credential. This covers `<repo> <id>`, `check-blobs`, `check`, `raw-comment`, `raw-comments`, `check-mutation`, `check-verdict`, and `detect`.

Triage corrected two facts:

- `InvalidAuthFile` prints `<path>:<line>:<col>: invalid auth file` in `auth.load`. Only its exit status 0 is wrong.
- Every other `auth.resolve` error, such as `UnsafeAuthTarget` or `NoDataHome`, prints `missing credential`. The message must name the real cause.

Out of scope: "could not resolve a PR" and the Git failures of `bbr local` also exit 0. `tests/record_once_cli_test.py` asserts that on purpose. They need their own ticket.

m24 changes the same part of `runMain`, `tests/record_once_cli_test.py`, and the README. Whichever lands second resolves the conflict.

## Completion

2026-12-11, branch `credential-exit-code`.

- `runMain` parses the arguments of each command that reads the Credential into a `RemoteCommand` before it calls `auth.resolve`. Each runner takes the parsed arguments, so no runner can read an argument after the Credential.
- The parse also covers `check-acquisition`. The triage list leaves it out, but the triage rule says every command.
- `credentialFailed` records the failure of `auth.resolve` once with operation `auth` and phase `read`, and the command exits with status 1. A missing field prints `bbr: missing credential: <error>` and the login hint. An invalid auth file keeps the message of `auth.load`. Any other cause prints `bbr: cannot read the credential: <error>`.
- `check-blobs` without a Credential prints the same message and exits with status 1. The "skipped" line for a missing Credential is gone.
- `check-blobs` parses each fixture group into a `BlobFixture` before its first request. A bad class, a duplicate class, a bad side, an empty attribute, or a missing field prints the usage text and exits with status 1.
- The operator decided on 2026-12-12 that `check-acquisition` stays in scope, and that an argument after the known ones is bad usage. `parseRemoteCommand` rejects a leftover argument in one place, before the Credential. `check-acquisition` and `check-blobs` take every argument, so the check never fires for them. `bbr <repo> <id>`, a PullRequest URL, `check`, `raw-comments`, `raw-comment`, and `detect <repo>` ignored it before. `check-mutation` and `check-verdict` rejected it already.
- `tests/record_once_cli_test.py` checks status 1, one record, and the record phase for each case. Each new case failed against the binary before the fix.
- The README states the new order and exit codes.
