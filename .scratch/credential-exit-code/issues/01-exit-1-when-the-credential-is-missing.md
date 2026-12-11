# Exit 1 when the Credential is missing

Status: needs-triage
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
