# 01: Fetch an image under the Credential and redirect rules

Status: resolved
Blocked by: none
Spec: [M34 spec](../SPEC.md)

## What to build

An image fetch beside `StdHttpClient.send`, under the rules of ADR-0015.
It shares the `Request.credential` rule, `sameOrigin`, and the proxy refusal with `send`.
It does not change what `send` does.
No code calls the fetch until [ticket 02](02-load-images-and-show-png-inline.md).

## Acceptance criteria

- [x] The outcome is a typed value: loaded, blocked, open in browser, too large, or failed. It holds no URL and no Credential.
- [x] Only a rule check can build the target of a request.
- [x] bbr sends the Credential only to the two image path forms on `bitbucket.org`, encoded or not. The near forms send no request.
- [x] bbr allows one storage hop, only after an image path hop, with no Credential. A sign-in redirect gives open in browser. A fourth redirect fails. A redirect from `https` to `http` fails.
- [x] The read stops one byte above 10 MiB. A larger `Content-Length` fails before the read. bbr asks for no content encoding and refuses one.
- [x] External images are off by default. When on, bbr loads them only over `https`, on port 443, from a public host name, and with no Credential, also after a redirect.
- [x] A proxy that refuses `CONNECT` never receives the Credential.
- [x] One image takes at most 20 s for all its hops.
- [x] `[images] allow_external` is a setting with the default `false`, and `README.md` describes it.
- [x] A test proves that no URL and no Credential reaches a diagnostic record.
- [x] A test catches each guard mutation of a security rule.

## Completion

`src/http/image.zig` holds the rules, and `StdHttpClient.fetchImage` holds the fetch.
`send` and `fetchImage` open each hop through `openHop`, so the origin rule and the proxy refusal have one owner.

The rules are stricter than the text of ADR-0015 in these cases:

- Every `*.bitbucket.org` host gets no request, also with `allow_external` on.
- An external host that redirects to a Bitbucket Host gives `failed`.
- A host name that ends in `localhost`, `local`, or `internal` is not public.
- A `%25` in a path segment is refused, because a server could decode it twice.
- After a storage hop, bbr follows no redirect.

A loopback test cannot cover TLS or port 443. [Ticket 07](07-check-images-in-the-live-environment.md) covers the real path.
