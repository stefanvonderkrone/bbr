# ReviewBody images load inline with a clickable link

A ReviewBody can hold Markdown images. M23 shows each one as text: `image: `, the alternative text, and the authored destination. M32 asked whether bbr can show the image itself in the terminal. The [M32 spec](../../.scratch/m32-reviewbody-image-rendering-investigation/SPEC.md) holds the questions, and a throwaway prototype on the branch `m32-image-prototype` answered them. The operator made this decision on 2026-12-19 in [ticket 05](../../.scratch/m32-reviewbody-image-rendering-investigation/issues/05-decide-the-reviewbody-image-behavior.md).

## Decision

- bbr always tries to load every Bitbucket-hosted image of a ReviewBody and shows it inline in its ReviewCard, below the image text. bbr has no separate image preview Overlay.
- External images are off by default. The setting `[images] allow_external` turns them on. With it off, an external image shows `[blocked]` and its link.
- bbr shows PNG, JPEG, and GIF. A GIF animates where the terminal supports kitty animation. Else it shows its first frame.
- Each image line keeps its text and shows the authored destination as a clickable OSC 8 hyperlink, with or without the image. A reviewer opens an image that bbr cannot load in the browser.
- bbr hides a kramdown attribute list such as `{: data-layout='center' }` that follows an image.
- In a terminal with the kitty graphics protocol, such as Ghostty, bbr places the image directly at its cell. In herdr, bbr also places it directly.
- In tmux, bbr writes kitty Unicode placeholder cells, and only when `allow-passthrough` is on. bbr detects the setting. When it is off, or when tmux hides the outer terminal, bbr shows the text fallback.
- A sign-in redirect from `bitbucket.org` shows `[open in browser]`, with the clickable link.
- Any other failure, and any terminal without a supported protocol, gives the text fallback.

## Amendment 2026-12-23: SVG

- The user asked for SVG on 2026-12-23. bbr also shows an SVG of a ReviewBody inline. It rasterizes the SVG to RGBA and sends the pixels with `f=32`.
- The SVG loads no external reference, runs no script, and reads no system file. A hostile SVG must never stop bbr.
- The Credential, redirect, external image, size, limit, and cache rules below apply to an SVG too.
- The rasterizer choice is open. The [M34 spec](../../.scratch/m34-reviewbody-images/SPEC.md#svg-rasterizer) holds the comparison and the recommendation, and the user decides.

## Rules

- **Credential path rule.** bbr sends the Credential only to `https://bitbucket.org` on port 443, with no query, to one of these paths: `/repo/<hash>/images/<file>` or `/{}/{<uuid>}/images/<file>`, percent-encoded or not. Every other Bitbucket URL, `api.bitbucket.org` included, gets no image request.
- **Redirect rule.** bbr follows each redirect itself, at most 3 hops, and applies the rules at each hop. After an image path hop, it accepts only another image path on `bitbucket.org`, or one storage hop to `bbuseruploads.s3.amazonaws.com`, `bbuseruploads.s3.<region>.amazonaws.com`, or `api.media.atlassian.com`, over https on port 443, with the signed query and no Credential. A redirect to `/account/signin` or `/account/login` on `bitbucket.org`, or to `id.atlassian.com` or `auth.atlassian.com`, ends the acquisition with the state `open in browser`. bbr never keeps a signed URL.
- **External images.** The default is off, because an external load reveals the reviewer's IP address and can be a tracking pixel. With `[images] allow_external` on, bbr loads an external image only over https, on port 443, from a public host name, with no Credential. An IP literal, `localhost`, a name without a dot, and another port stay blocked. A public name that resolves to a private address still loads.
- **Escape sequences.** bbr sends a PNG as its original bytes with `f=100`. It sends a decoded JPEG or GIF frame as RGBA with `f=32`. An animated GIF sends each further frame with `a=f` and starts the loop with `a=a`. The terminal plays it, and bbr has no timer. In tmux, each kitty sequence and each chunk gets its own passthrough wrapper with `q=2`, and bbr deletes only its own images by id. A placeholder cell carries its row, column, and id-byte diacritics only on the first cell of each image row.
- **Decoding.** bbr decodes no PNG. It decodes JPEG and GIF to RGBA in its own process. It checks the header, the dimensions, and the file structure first, with no allocation, and rejects a file above a limit before it decodes. The prototype found that zigimg panics on a truncated JPEG and grows memory without bound on a GIF with many frames (M32 review findings M32P-2 and M32P-3). So each decoder needs fuzz tests and broken-file tests, and a decode must never stop bbr. The Zig 0.16 flate decoder can panic on hostile input, so bbr never runs it on an image. On 2026-12-19, the only production caller of `std.compress.flate` decompression is `readArchive` in `src/highlight/user_grammar.zig`. [Its ticket](../../.scratch/user-grammar-archive-decoder-panic/issues/01-stop-the-flate-panic-in-readarchive.md) owns that panic.
- **Redirect transport.** Zig 0.16 std keeps the `Authorization` header when it follows a redirect to another host. So `StdHttpClient.send` sets `redirect_behavior = .unhandled`, follows each hop itself, and drops the Credential once a hop leaves the origin. The image transport reuses the guards of `send`: the Credential in `Request.credential`, the origin rule, and the proxy refusal. It cannot call `send` as it is, for two reasons. `send` follows each same-origin redirect itself, so the image path cannot check its path rule at each hop or end with `open in browser` at a sign-in redirect. And `send` reads the whole body before it returns, so the image path cannot stop a download at the body limit. So M34 adds a redirect policy hook that decides each hop, and a streaming body limit. Moving the Credential into `privileged_headers` is no fix, because Zig 0.16 `sendHead` never writes that field. A loopback server test in `src/http/std_client.zig` enforces the rule, not a `FakeHttpClient` test. [The Credential transport ticket](../../.scratch/credential-transport-hardening/issues/01-port-the-http-credential-fixes-to-main.md) made this fix for the API requests.
- **Proxy transport.** A Credential request never goes through a plain proxy. When a proxy refuses `CONNECT`, Zig 0.16 std falls back to a plain proxy connection that sends the `https` URL and the `Authorization` header in clear text. The M32 review showed this with a fake proxy test. Since the [Credential transport ticket](../../.scratch/credential-transport-hardening/issues/01-port-the-http-credential-fixes-to-main.md), `StdHttpClient` holds the Credential in `Request.credential` and fails with `InsecureProxy` before it connects when a proxy is set for an `https` request or a Credential request. The image transport must reuse that guard for every Credential request. A fake proxy test that refuses `CONNECT` must prove that the proxy never receives the origin `Authorization` header. The I15 runs used no proxy (`proxy result=direct`), so they do not test this path.
- **Size.** The card content width, at most 12 rows, never upscaled, aspect ratio kept. A collapsed disclosure crops the image at its footer.
- **Limits.** 10 MiB body, 8192 px per side, 33,177,600 px total, 64 images per Session, 20 s per image, 3 redirects, 2 images at a time, and 128 MiB of retained image bytes per Session. A GIF animates only with at most 100 frames and 64 MiB of decoded pixels. Else it shows its first frame.
- **Cache.** Memory only, for one Session. bbr fetches each image once per Session. It frees a terminal image when its rows leave the Buffer, on a Session replacement, and after an External Edit.
- **Fallback text.** The M23 text with its clickable link, then one state: `loading`, `blocked`, `failed`, `too large`, `unsupported`, or `open in browser`.

## Evidence

[Ticket 04](../../.scratch/m32-reviewbody-image-rendering-investigation/issues/04-run-the-prototype-in-each-target-terminal.md#completion) holds the runs, the probe log numbers, and the I13 and I15 checks.

| Terminal | Result |
| --- | --- |
| Ghostty 1.4.0, direct and placeholder | Pass. |
| Apple Terminal | No protocol. Text fallback. |
| tmux 3.7 in Ghostty, direct | Fail. The image draws at the pane-local column in another pane. |
| tmux 3.7 in Ghostty, placeholder, passthrough on | Pass, with one Ghostty freeze after a zoom that did not come back. |
| tmux 3.7 in Ghostty, placeholder, passthrough off | Fail. Empty rows. |
| herdr 0.9.5 in Ghostty, direct and placeholder | Pass. |
| kitty, WezTerm, iTerm2 | Not available. |

The I15 check on one private PullRequest showed that `bitbucket.org` answers the image URL with a `302` to its own `/account/signin/` page when bbr sends the API Credential. So a pasted image in a private Repository does not load, and the clickable link is the only way to see it. [Research Q2](../../.scratch/m32-reviewbody-image-rendering-investigation/research/bitbucket-comment-images.md#q2-credential-redirects-and-expiry) reported the same result before the run. The research on [terminal protocols](../../.scratch/m32-reviewbody-image-rendering-investigation/research/terminal-image-protocols.md) holds the protocol matrix.

## Consequences

- The implementation milestone M34 builds the image path from this ADR. It reads the prototype as a reference and merges none of its commits.
- The [Credential transport ticket](../../.scratch/credential-transport-hardening/issues/01-port-the-http-credential-fixes-to-main.md) built the redirect and proxy guards in `StdHttpClient`. M34 reuses them and adds the redirect policy hook and the streaming body limit.
- Tests must carry the rules: a loopback server test in `src/http/std_client.zig` proves that a redirect to another host gets no `Authorization` header. A `FakeHttpClient` test counts external requests. A test with a body one byte above the limit proves that the read stops. Tests cover each Credential path form and the near forms that stay blocked.
- `presentation.zig` holds image state only as data. Only `render.zig` and `app.zig` call the vaxis image API.
- In most private Repositories, a reviewer sees `[open in browser]` and the link, not the image.
- The Ghostty 1.4.0 release notes list kitty animation (PR #13943), but no M32 run tested it. M34 checks GIF animation with a fixture run in Ghostty, in tmux with placeholders, and in herdr.
- Terms: an Image Reference is one `![alt](destination)` span of a ReviewBody. A Bitbucket Host is a host that may get the Credential.

## Open note

The tmux zoom freeze on prototype `82e9ca0` has no known cause. It did not come back on `8dec106`.

## Reopen conditions

- A Bitbucket change lets an API token open a Comment image, or Bitbucket documents an image API.
- A new target terminal, or a terminal that drops a protocol that this ADR uses.
- A vaxis release with Unicode placeholders or tmux passthrough.
- A Zig release that fixes the flate panic, or a safer JPEG or GIF decoder.
- The tmux zoom freeze comes back.
