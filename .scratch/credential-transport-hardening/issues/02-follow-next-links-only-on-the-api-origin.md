# 02: Follow next links only on the API origin

Status: needs-triage
Blocked by: none

## Problem

`listPages` and the Workspace Member pagination in `src/bitbucket/client.zig` follow each `next` link from the response body.
They send the Credential to that URL with no scheme, host, or port check.
[Ticket 01](01-port-the-http-credential-fixes-to-main.md) fixed the redirect and proxy paths in `StdHttpClient`, but a `next` link is a new request, so its origin is the origin of the link.

Review findings: M24-3 in the review notes of ticket 01.

## Reference

Commit `ba24a6e` on the never-merging branch `m32-image-prototype` stops pagination with `error.MalformedResponse` when a `next` link has another scheme, host, or port than the API base URL.
Port the behavior and the test. Do not cherry-pick.

## Acceptance criteria

- [ ] `listPages` and the Workspace Member pagination accept a `next` link only with the API base URL scheme, host, and port.
- [ ] A `FakeHttpClient` test in `src/bitbucket/client.zig` returns a `next` link on another host and asserts an error and no second request.
- [ ] The guard has an entry in `tools/check_guard_mutations.py`.
- [ ] `zig build test` passes.

## Triage questions

- M24-3 also asks for a page cap and a body size cap on `listPages`. Decide if this ticket owns them.
- The m24 branch changes `listPages` (`missingShapeField`). Decide if this ticket waits for the m24 merge.
