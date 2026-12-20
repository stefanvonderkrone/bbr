# 02: Follow next links only on the API origin

Status: needs-triage
Blocked by: none

## Problem

`listPages` and the Workspace Member pagination in `src/bitbucket/client.zig` followed each `next` link from the response body.
They sent the Credential to that URL with no scheme, host, or port check.
[Ticket 01](01-port-the-http-credential-fixes-to-main.md) fixed the redirect and proxy paths in `StdHttpClient`, but a `next` link is a new request, so its origin is the origin of the link.

Review findings: M24-3 in the review notes of ticket 01.

## Done in PR #95

The origin part landed in PR #95, on the branch `credential-proxy-fallback`.
`FollowedPages.follow` is the one point where the sequential pager, the concurrent pager, and the Browser shape check accept a `next` link.
It fails with `error.MalformedResponse` and the diagnostic cause `PageLinkOffApiOrigin` when the link has another scheme, host, or port than `base_url`.
It returns the accepted link as an `ApiPageUrl`, so a pager has no other way to get a `next` URL.
The numbered-link rule of the concurrent pager is unchanged.
`sameOrigin` moved to `src/http/client.zig`, so the redirect rule and the page link rule share one origin definition.
`FakeHttpClient` tests with the `credential transport:` prefix cover each pager and the diagnostic cause.
The guard mutation entries `credential-page-link-origin` and `credential-origin-port` cover the check.

## Acceptance criteria

- [x] `listPages` and the Workspace Member pagination accept a `next` link only with the API base URL scheme, host, and port.
- [x] A `FakeHttpClient` test in `src/bitbucket/client.zig` returns a `next` link on another host and asserts an error and no second request.
- [x] The guard has an entry in `tools/check_guard_mutations.py`.
- [x] `zig build test` passes.
- [ ] `listPages` stops after a page cap.
- [ ] `listPages` stops a page body above a size cap.

## Triage questions

- M24-3 also asks for a page cap and a body size cap on `listPages`. This ticket keeps them. Decide the two caps.
- The caps also apply to `missingShapeField`, the Browser shape check, which pages with `requestJson`.
