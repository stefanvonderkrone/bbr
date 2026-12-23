# 01: Fetch an image under the Credential and redirect rules

Status: claimed
Blocked by: none
Spec: [M34 spec](../SPEC.md)

## What to build

An image fetch beside `StdHttpClient.send`, under the rules of ADR-0015.
It shares the `Request.credential` rule, `sameOrigin`, and the proxy refusal with `send`.
It does not change what `send` does.
No code calls the fetch until [ticket 02](02-load-images-and-show-png-inline.md).

## Acceptance criteria

- [ ] The outcome is a typed value: loaded, blocked, open in browser, too large, or failed. It holds no URL and no Credential.
- [ ] Only a rule check can build the target of a request.
- [ ] bbr sends the Credential only to the two image path forms on `bitbucket.org`, encoded or not. The near forms send no request.
- [ ] bbr allows one storage hop, only after an image path hop, with no Credential. A sign-in redirect gives open in browser. A fourth redirect fails. A redirect from `https` to `http` fails.
- [ ] The read stops one byte above 10 MiB. A larger `Content-Length` fails before the read. bbr asks for no content encoding and refuses one.
- [ ] External images are off by default. When on, bbr loads them only over `https`, on port 443, from a public host name, and with no Credential, also after a redirect.
- [ ] A proxy that refuses `CONNECT` never receives the Credential.
- [ ] One image takes at most 20 s for all its hops.
- [ ] `[images] allow_external` is a setting with the default `false`, and `README.md` describes it.
- [ ] A test proves that no URL and no Credential reaches a diagnostic record.
- [ ] A test catches each guard mutation of a security rule.
