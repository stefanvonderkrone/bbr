# 01: Port the HTTP Credential fixes to main

Status: resolved
Blocked by: none

## Problem

Three paths on main can send the Credential to a host that is not Bitbucket.
The code predates M32. The M32 review verified the first and the third path with loopback tests.

1. `StdHttpClient.send` in `src/http/std_client.zig` puts every request header, also `authorization`, into the `std.http` `extra_headers`.
   It lets std follow three redirects for a request without a body.
   Zig 0.16 keeps `extra_headers` on a redirect to another host and on a redirect from `https` to `http`.
   A loopback test printed `second-host-got-authorization=true`.
2. `listPages` and the Workspace Member pagination in `src/bitbucket/client.zig` follow each `next` link from the response body.
   They send the `authorization` header to that URL with no scheme, host, or port check.
3. When a proxy refuses `CONNECT`, std falls back to a plain proxy connection.
   That connection sends the `https` URL and the `authorization` header in clear text.
   A fake proxy test showed this.

Review findings: X-2, M24-3, M32I-1, M32I-14, and M32I-15 in `/Volumes/Work/t3-code/review-all-branches.md`.

## Trap

Do not move the Credential into `privileged_headers`.
Zig 0.16 `sendHead` writes `extra_headers` but never writes `privileged_headers` (`std/http/Client.zig:990-1073`).
So every request then has no Credential, and Bitbucket answers 401.
The M32 review verified this with a mutation.
A `FakeHttpClient` test cannot see this trap, because `FakeHttpClient` replaces `StdHttpClient` completely.

## Reference

The never-merging branch `m32-image-prototype` has the fixes as three commits.
Port the behavior and the tests. Do not cherry-pick, because the prototype branch carries prototype code.

| Commit | Subject | Behavior |
| --- | --- | --- |
| `6cf853e` | http: follow redirects without leaking Authorization | `StdHttpClient` sets `redirect_behavior = .unhandled` and follows at most three hops itself. A hop to another scheme, host, or port drops the `authorization` header. A hop from `https` to `http` fails with `error.InsecureRedirect`. |
| `c69aea2` | http: refuse an https request on a plain proxy fallback | `StdHttpClient` closes a plain proxy connection for an `https` request before it sends, and returns `error.InsecureProxy`. |
| `ba24a6e` | bitbucket: follow next links only on the API origin | Pagination and Workspace Member cursor pages stop with `error.MalformedResponse` when a `next` link has another scheme, host, or port than the API base URL. |

## Acceptance criteria

- [x] `StdHttpClient` sets `redirect_behavior = .unhandled` and follows each redirect hop itself.
- [x] Each hop checks the scheme, the host, and the port. A hop to another authority sends no `authorization` header.
- [x] A hop from `https` to `http` fails with an error and sends no request.
- [x] A hop to the same authority keeps the `authorization` header, so Bitbucket API requests still authenticate.
- [x] An `https` request on a plain proxy fallback fails before bbr writes the request.
- [ ] `listPages` and the Workspace Member pagination accept a `next` link only with the API base URL scheme, host, and port. Moved to [ticket 02](02-follow-next-links-only-on-the-api-origin.md).
- [x] A loopback server test in `src/http/std_client.zig` sends `authorization` to one origin, redirects to another origin, and asserts that the second connection has no `authorization` line. The test uses two ports on `127.0.0.1`, because `localhost` can resolve to `::1` first.
- [x] A loopback server test in `src/http/std_client.zig` asserts that the first request carries the `authorization` line. This test fails when the Credential moves into `privileged_headers`.
- [x] A fake proxy test in `src/http/std_client.zig` refuses `CONNECT` and asserts that the proxy never receives the Credential value.
- [ ] A `FakeHttpClient` test in `src/bitbucket/client.zig` returns a `next` link on another host and asserts an error and no second request. Moved to [ticket 02](02-follow-next-links-only-on-the-api-origin.md).
- [x] Each new guard has one mutation run that removes the guard and shows the test fails.
- [ ] `AGENTS.md` gets a rule that names the loopback tests as its enforcement. Wontfix: commit `ea8c4eb1` removed the rule lines from `AGENTS.md`, and checks carry their reason in the failure message. A type and the guard mutations enforce this rule instead.
- [x] `zig build test` passes.

## Triage questions

- M24-3 also asks for a page cap and a body size cap on `listPages`. Decide if this ticket owns them.
- The m24 branch changes `listPages` (`missingShapeField`). Decide if this ticket waits for the m24 merge.

## Comments

### 2026-11-02

The M32 review fix run filed this ticket.
M32 records the redirect finding but does not fix production code, so this ticket owns the fix.

### 2026-12-20

A review of the M32 PullRequest asked whether a refused `CONNECT` can leak the Credential to a proxy.
`StdHttpClient` on `main` still puts `authorization` into `extra_headers`, lets std follow redirects, and has no plain-proxy guard. So paths 1 and 3 are still open for the API requests.
ADR-0015 and M34 now require the same proxy guard and test for the image transport. M34 needs this ticket first, or it builds the guards itself.

## Completion

2026-12-20, branch `credential-proxy-fallback`.

Scope: paths 1 and 3. Path 2 and the triage questions moved to [ticket 02](02-follow-next-links-only-on-the-api-origin.md).

- The triage found a fourth path. Zig 0.16 `connectProxied` returns the tunnel connection with the protocol of the proxy, so std never starts TLS inside a `CONNECT` tunnel to an `https` origin. A proxy that accepts `CONNECT` then reads the request and the `authorization` header in plain text. The fake proxy test showed it on `main`.
- `Request.credential` holds the `Authorization` value. `Header.name` is the `HeaderName` enum, which has no `authorization` member, so a caller cannot put the Credential into `headers`.
- `StdHttpClient.send` sets `redirect_behavior = .unhandled` and follows at most three hops for a request without a body. A hop to another scheme, host, or port drops the Credential for the rest of the request. A hop from `https` to another scheme fails with `error.InsecureRedirect`.
- Before each hop connects, `refuseProxy` fails with `error.InsecureProxy` when a proxy is set for an `https` request or for a Credential request. A first version checked the connection after std connected. The review found that an `https://` proxy passed it, because std ends TLS at the proxy and the connection looks direct. The check before the connection covers every proxy kind and sends no `CONNECT`.
- So with Zig 0.16, bbr cannot reach an `https` origin through a proxy. ADR-0003 and ADR-0015 now say this. Before this change, such a request either leaked the Credential or failed on the TLS server.
- A redirect of a POST or PUT request now returns the redirect status to the caller. Before, std followed some of them.
- `zig build test-credential-transport` runs the nine `credential transport:` tests. Seven entries in `tools/check_guard_mutations.py` remove one guard each.
- A live check against Bitbucket was not run. The Atlassian spec documents a `302` from the PullRequest diff path to a `/diff/{spec}` path. We infer that this path is on the API origin, so the redirect keeps the Credential. A redirect to another host now gets no Credential, so Bitbucket would answer 401. [Ticket 03](03-confirm-the-diff-redirect-keeps-the-credential.md) holds this live check for a human.
- Proxy support for `https` needs TLS inside the `CONNECT` tunnel, which Zig 0.16 std does not do. No ticket tracks it yet.
