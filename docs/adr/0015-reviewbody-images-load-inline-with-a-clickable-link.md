# ReviewBody images load inline with a clickable link

A ReviewBody can hold Markdown images. M23 shows each one as text: `image: `, the alternative text, and the authored destination. M32 asked whether bbr can show the image itself in the terminal. The [M32 spec](../../.scratch/m32-reviewbody-image-rendering-investigation/SPEC.md) holds the questions, and a throwaway prototype on the branch `m32-image-prototype` answered them. The operator made this decision on 2026-12-19 in [ticket 05](../../.scratch/m32-reviewbody-image-rendering-investigation/issues/05-decide-the-reviewbody-image-behavior.md).

## Decision

- bbr always tries to load every image of a ReviewBody and shows it inline in its ReviewCard, below the image text. bbr has no separate image preview Overlay.
- Each image line keeps its text and shows the authored destination as a clickable OSC 8 hyperlink, with or without the image. A reviewer opens an image that bbr cannot load in the browser.
- bbr hides a kramdown attribute list such as `{: data-layout='center' }` that follows an image.
- In a terminal with the kitty graphics protocol, such as Ghostty, bbr places the image directly at its cell. In herdr, bbr also places it directly.
- In tmux, bbr writes kitty Unicode placeholder cells, and only when `allow-passthrough` is on. bbr detects the setting. When it is off, or when tmux hides the outer terminal, bbr shows the text fallback.
- Any failure, and any terminal without a supported protocol, gives the text fallback.

## Rules

- **Credential path rule.** bbr sends the Credential only to `https://bitbucket.org` on port 443, with no query, to one of these paths: `/repo/<hash>/images/<file>` or `/{}/{<uuid>}/images/<file>`, percent-encoded or not. Every other Bitbucket URL, `api.bitbucket.org` included, gets no image request.
- **Redirect rule.** bbr follows each redirect itself, at most 3 hops, and applies the rules at each hop. After an image path hop, it accepts only another image path on `bitbucket.org`, or one storage hop to `bbuseruploads.s3.amazonaws.com`, `bbuseruploads.s3.<region>.amazonaws.com`, or `api.media.atlassian.com`, over https on port 443, with the signed query and no Credential. A redirect to `/account/signin` or `/account/login` on `bitbucket.org`, or to `id.atlassian.com` or `auth.atlassian.com`, ends as `failed`. bbr never keeps a signed URL.
- **External images.** bbr loads an external image only over https, on port 443, from a public host name, with no Credential. An IP literal, `localhost`, a name without a dot, and another port stay blocked. A public name that resolves to a private address still loads. The default of the external-load key is an open question, see below.
- **Escape sequences.** bbr sends the original file bytes. kitty gets only PNG, with `f=100`. In tmux, each kitty sequence and each chunk gets its own passthrough wrapper with `q=2`, and bbr deletes only its own images by id. A placeholder cell carries its row, column, and id-byte diacritics only on the first cell of each image row.
- **Decoding.** bbr decodes no pixels. It checks the header and the file structure with no allocation. The Zig 0.16 flate decoder and zigimg can panic or grow memory without bound on hostile input, so bbr never runs them on an image. On 2026-12-19, the only production caller of `std.compress.flate` decompression is `readArchive` in `src/highlight/user_grammar.zig`. [Its ticket](../../.scratch/user-grammar-archive-decoder-panic/issues/01-stop-the-flate-panic-in-readarchive.md) owns that panic.
- **Redirect transport.** `StdHttpClient` keeps the `Authorization` header when std follows a redirect to another host. The image path must set `redirect_behavior = .unhandled` and follow each hop itself. Moving the Credential into `privileged_headers` is no fix, because Zig 0.16 `sendHead` never writes that field. A loopback server test in `src/http/std_client.zig` enforces the rule, not a `FakeHttpClient` test. [The Credential transport ticket](../../.scratch/credential-transport-hardening/issues/01-port-the-http-credential-fixes-to-main.md) owns the fix for the existing API requests.
- **Limits, cache, and fallback text.** The values are in [ticket 05](../../.scratch/m32-reviewbody-image-rendering-investigation/issues/05-decide-the-reviewbody-image-behavior.md#proposed-values), marked `proposed, operator to confirm`. The cache is memory only, for one Session.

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
- Tests must carry the rules: a loopback server test in `src/http/std_client.zig` proves that a redirect to another host gets no `Authorization` header. A `FakeHttpClient` test counts external requests. A test with a body one byte above the limit proves that the read stops. Tests cover each Credential path form and the near forms that stay blocked.
- `presentation.zig` holds image state only as data. Only `render.zig` and `app.zig` call the vaxis image API.
- In most private Repositories, a reviewer sees the text and the link, not the image.
- Terms: an Image Reference is one `![alt](destination)` span of a ReviewBody. A Bitbucket Host is a host that may get the Credential.

## Open questions

- **External images by default.** The operator decided that bbr always tries to load external public images. The [M32 brief](../../.scratch/m32-reviewbody-image-rendering-investigation/brief.md) records that the user chose "default off" on 2026-10-30, because an external load reveals the reviewer's IP address and can be a tracking pixel. The spec's user story 3 and choice 2 say the same. These sources conflict. The operator must say which one holds before M34 builds the key.
- The tmux zoom freeze on prototype `82e9ca0` has no known cause.
- The proposed values in ticket 05 need the operator's confirmation.

## Reopen conditions

- A Bitbucket change lets an API token open a Comment image, or Bitbucket documents an image API.
- A new target terminal, or a terminal that drops a protocol that this ADR uses.
- A vaxis release with Unicode placeholders or tmux passthrough.
- A Zig release that fixes the flate panic, if bbr then wants to decode pixels.
- The tmux zoom freeze comes back.
