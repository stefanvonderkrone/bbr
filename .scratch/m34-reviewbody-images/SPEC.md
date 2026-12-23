# M34 ReviewBody images

Status: claimed
Milestone: M34

[ADR-0015](../../docs/adr/0015-reviewbody-images-load-inline-with-a-clickable-link.md) holds the decision and the rules.
This spec orders the work, names the tests, and records the choices that the ADR leaves open.
Where this spec and the ADR differ, the ADR is right.
The [M32 spec](../m32-reviewbody-image-rendering-investigation/SPEC.md) holds the evidence and the image set I1 to I15.
The prototype branch `m32-image-prototype` is a reference. M34 merges none of its commits.

## Problem statement

Reviewers paste screenshots into Comments.
bbr shows each one as text, so the reviewer opens a browser to see it.
A Comment author chooses the image URL, so the load must not leak the Credential, reach a private host, use memory without a limit, or stop bbr.

## Solution

bbr loads each Image Reference of a ReviewBody and shows the image below its text line.
Each image line keeps its text and its clickable link in every state.

The I15 check showed that `bitbucket.org` answers the API Credential with a sign-in redirect for a private Repository.
So most pasted images show `[open in browser]`.
The text line, its state, and its link are the main path, and they get the strongest tests.
The inline image is the second path.

## Slices

Each slice is one PR and one ticket. Each slice leaves bbr correct when the next one never lands.

| Slice | Ticket | Result for the reviewer |
| --- | --- | --- |
| 1 | [01 Image transport](issues/01-fetch-an-image-under-the-credential-and-redirect-rules.md) | None. No code calls the fetch yet. |
| 2 | [02 Loader and PNG](issues/02-load-images-and-show-png-inline.md) | Each image line has a state and a link. A PNG shows inline in a terminal with the kitty graphics protocol and in herdr. |
| 3 | [03 JPEG and GIF](issues/03-decode-jpeg-and-the-first-gif-frame.md) | A JPEG and the first frame of a GIF show inline. |
| 4 | [04 tmux](issues/04-show-images-in-tmux-with-unicode-placeholders.md) | Images show in tmux when `allow-passthrough` is on. |
| 5 | [05 GIF animation](issues/05-animate-a-gif-with-kitty-animation.md) | A GIF plays where the terminal supports kitty animation. |
| Check | [06 Live check](issues/06-check-images-in-the-live-environment.md) | A human checks the images in real terminals and on a real PullRequest. |

Slices 3 and 4 both need slice 2 and do not need each other.

## Ownership

| Part | Owner |
| --- | --- |
| URL, redirect, and host rules | `src/http/image.zig`. It does no I/O. |
| Fetch, body limit, time limit, proxy refusal | `StdHttpClient.fetchImage` in `src/http/std_client.zig` |
| Setting | `images_allow_external` in `src/tui/config.zig` |
| Image state of a Session, queue, limits, cache | `src/tui/presentation.zig`, as data and owned commands under ADR-0012 |
| vaxis image API and escape sequences | `src/tui/render.zig` and `src/tui/app.zig` only |
| JPEG and GIF decoder | One module in the executable, because the core module has no C code |

## States

Each fetch outcome and each later check gives exactly one state.

| Source | State |
| --- | --- |
| Queued or in flight | `loading` |
| `blocked`: a refused URL, or an external URL with `allow_external` off | `blocked` |
| `open_in_browser`: a sign-in redirect | `open in browser` |
| `too_large`: a body above 10 MiB. Also a side, pixel, or Session limit. | `too large` |
| `failed`: transport, status, redirect, or time limit. Also a broken file. | `failed` |
| A type that is not PNG, JPEG, or GIF. A relative reference. Also JPEG and GIF before slice 3. | `unsupported` |
| A terminal without a supported protocol | The M23 text and the link. `blocked` still shows, because that check needs no request. |

A terminal without a supported protocol loads no image, because the reviewer could not see it.
So it never shows `loading`, `failed`, or `open in browser`.

`too large` for the 65th image of a Session, and for an image above the retained byte limit, is a default. See open question 2.

## Decoder decision

### Requirement

A decode must never stop bbr. A Zig panic or a C memory error stops the process, and any Comment author can supply the bytes.
The prototype showed two failures of zigimg, the decoder that vaxis brings:

- A 762-byte truncated JPEG panics with `index out of bounds` (M32P-2).
- A 6,920-byte GIF with 300 frames grows the memory from 13 MB to 326 MB (M32P-3).

### Choice

Use the JPEG and GIF decoders of [Wuffs](https://github.com/google/wuffs), vendored as one generated C file with a pinned SHA-256, as `vendors/sqlite` holds SQLite.
Compile only the modules `BASE`, `GIF`, and `JPEG`.

Reasons:

- The Wuffs compiler refuses code that it cannot prove free of buffer overflow, integer overflow, and null dereference. A broken file gives a returned status.
- Wuffs cannot allocate. bbr reads the dimensions first, checks its limits, and then allocates the pixel buffer and the work buffer. So bbr enforces the memory limit itself.
- It decodes baseline and progressive JPEG, and it gives one GIF frame at a time. So one library serves slices 3 and 5.
- Its GIF decoder has shipped in Chrome since version 93.
- It decodes in the bbr process, as ADR-0015 says.
- Its licence is Apache-2.0 or MIT.

### Evidence from a probe

On 2026-12-23, a throwaway C program decoded with Wuffs `v0.4.0-alpha.13`, file `release/c/wuffs-v0.4.c`, SHA-256 `5b2475dcc2488cace29dc9e62d94b509c2176b8a5e0529387c8c4d369784ad6b`.

| Input | Result |
| --- | --- |
| The JPEG of M32P-2 | Status `#jpeg: bad SOS marker`. No crash. |
| The GIF of M32P-3, first frame only | Decoded. Peak memory of the process 5.1 MB. |
| 255,763 decodes of truncated and randomly changed files, built with the address and undefined behavior sanitizers of clang. The sources were the two files above, one baseline JPEG, and two progressive JPEGs. | No report and no crash. |
| A JPEG of 6000 x 4000 px | 155 ms. Peak memory 133 MB. |

The compiled code of the three modules has about 206 KB.
This probe does not replace the fuzz tests of slice 3.

### Rejected options

| Option | Reason |
| --- | --- |
| zigimg behind a pre-validator | A panic can come from any Huffman code in the scan data. A validator that rules out each one has to decode the whole scan, so it is a second JPEG decoder. |
| An own decoder in Zig | A GIF decoder is small. A progressive JPEG decoder is not, and each missed check is a panic. |
| `stb_image` or libjpeg-turbo | Hand-written C. A decoder defect that fuzzing missed stops bbr. |
| A child process that decodes | It contains every crash, but ADR-0015 says that bbr decodes in its own process. It needs a user decision. |

### Risk

Wuffs has a JPEG decoder only since 0.4, and 0.4 has only alpha releases. The latest stable version, 0.3, has none.
The API can change between versions, but bbr pins one file. Open question 1 asks for the approval.

## Memory

A decoded image at the pixel limit has 126.6 MiB of RGBA, so one image almost fills the 128 MiB of a Session.
As base64, it is about 169 MiB of terminal output for at most 12 rows.
So slice 3 scales a decoded frame down to the pixel size of its largest placement before bbr keeps or sends it.
bbr never scales up. A PNG stays as its original bytes, because bbr decodes no PNG.
The 128 MiB limit counts every image byte that bbr keeps: the PNG bytes, the scaled frames, and the encoded bytes that a resize needs.

## Test plan

- Each rule of ADR-0015 has a test that fails when the rule goes away.
- Transport rules use loopback servers. A `FakeHttpClient` cannot see what `std.http` sends.
- Loader, state, limit, and cache tests drive Presentation with a fake image source. They need no network and no terminal.
- Paint tests read the cells and the hyperlink of a `vaxis.Screen` and the bytes of the escape sequences.
- A guard mutation exists only for a security rule, because each entry costs CI time.
- No test needs a Credential or starts bbr. Ticket 06 holds every check that needs a real terminal or Bitbucket.

## Out of scope

- Image Files in the diff. M35 owns them.
- WebP, SVG, Sixel, and the iTerm2 protocol.
- A disk cache, a browser session cookie, and an image request to `api.bitbucket.org`.
- The page and body caps of API requests. [Credential transport ticket 02](../credential-transport-hardening/issues/02-follow-next-links-only-on-the-api-origin.md) owns them and can use the capped reader of slice 1.

## Open questions for the user

1. Can bbr vendor Wuffs `v0.4.0-alpha.13`, one generated C file of 3.8 MB, for JPEG and GIF? The recommended answer is yes. The alternatives are a child process, which changes ADR-0015, or no JPEG and no GIF. Ticket 03 waits for the answer.
2. Which state does an image above the Session limits show, such as the 65th image? ADR-0015 names the limits but no state. The default is `too large`.
