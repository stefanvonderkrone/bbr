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
| 4 | [04 SVG](issues/04-show-svg-images.md) | An SVG shows inline. |
| 5 | [05 tmux](issues/05-show-images-in-tmux-with-unicode-placeholders.md) | Images show in tmux when `allow-passthrough` is on. |
| 6 | [06 GIF animation](issues/06-animate-a-gif-with-kitty-animation.md) | A GIF plays where the terminal supports kitty animation. |
| Check | [07 Live check](issues/07-check-images-in-the-live-environment.md) | A human checks the images in real terminals and on a real PullRequest. |

Slice 4 needs the `f=32` path and the scale step of slice 3.
Slice 5 needs only slice 2, so it can land before slices 3 and 4.

## Ownership

| Part | Owner |
| --- | --- |
| URL, redirect, and host rules | `src/http/image.zig`. It does no I/O. |
| Fetch, body limit, time limit, proxy refusal | `StdHttpClient.fetchImage` in `src/http/std_client.zig` |
| Setting | `images_allow_external` in `src/tui/config.zig` |
| Image state of a Session, queue, limits, cache | `src/tui/presentation.zig`, as data and owned commands under ADR-0012 |
| vaxis image API and escape sequences | `src/tui/render.zig` and `src/tui/app.zig` only |
| JPEG and GIF decoder | One module in the executable, because the core module has no C code |
| SVG rasterizer | One module in the executable that starts the child process. M35 calls the same module. |

## States

Each fetch outcome and each later check gives exactly one state.

| Source | State |
| --- | --- |
| Queued or in flight | `loading` |
| `blocked`: a refused URL, or an external URL with `allow_external` off | `blocked` |
| `open_in_browser`: a sign-in redirect | `open in browser` |
| `too_large`: a body above 10 MiB. Also a side, pixel, or Session limit. | `too large` |
| `failed`: transport, status, redirect, or time limit. Also a broken file. | `failed` |
| A type that is not PNG, JPEG, GIF, or SVG. A relative reference. Also JPEG and GIF before slice 3, and SVG before slice 4. | `unsupported` |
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
- It decodes baseline and progressive JPEG, and it gives one GIF frame at a time. So one library serves slices 3 and 6.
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

## SVG rasterizer

The user asked for SVG on 2026-12-23. The choice below is a recommendation, and open question 3 asks for the approval.
bbr adds no dependency before the answer.

### Why SVG is harder

A JPEG header names the size, so bbr knows the work before the decode.
A small SVG can ask for any amount of work, because an element can use another element many times.
A limit on bytes or elements does not limit that work. None of the libraries below has a time limit or a cancel call.
A thread that renders cannot be stopped from outside. Only the end of a process stops a render for certain.

### Comparison

A probe on 2026-12-23 ran on macOS arm64, with a small C program that links each library and is stripped.
The versions are resvg `d08bae0` (0.51.0), PlutoSVG `fd8a080` (0.0.8), LunaSVG `470e78e` (3.5.0), and NanoSVG `239e102`.
The probe did not run LunaSVG or NanoSVG. Their rows come from the sources.

| | [resvg](https://github.com/linebender/resvg) | [LunaSVG](https://github.com/sammycage/lunasvg) | [PlutoSVG](https://github.com/sammycage/plutosvg) | [NanoSVG](https://github.com/memononen/nanosvg) |
| --- | --- | --- | --- | --- |
| Language | Rust, with a C API | C++ and C | C | C, one header each for the parser and the rasterizer |
| Licence | Apache-2.0 or MIT. Its 61 crates have permissive licences, and the notices must list each one. | MIT | MIT | zlib |
| Program size | 1.2 MB without text. 2.7 MB with text and one 186 KB font. | Not measured. The two static libraries have 0.7 MB. | 0.24 MB | Not measured |
| Build | Needs Rust 1.89 or prebuilt libraries. | C++, which the RE2 wrapper already needs | C only | C only |
| Coverage | Static SVG: CSS, text, masks, markers, patterns, and filters | Most of static SVG 1.1 with CSS and text, but no filters | No text, CSS, clip paths, masks, markers, or filters | Paths with flat or gradient fills. No text. |
| Memory safety | `resvg` and `usvg` forbid `unsafe` code. Some dependencies have it. | Hand-written. [13 CVEs](https://app.opencve.io/cve/?vendor=sammycage) for LunaSVG and PlutoSVG, up to LunaSVG 3.0.1. | Hand-written. One of the 13 CVEs. | Hand-written. [CVE-2019-1000032](https://0day.work/cve-2019-1000032-memory-corruption-in-nanosvg/). The README says that nobody actively maintains it. |
| File reads | An `image` reference reads a local file by default. A Rust caller can replace the resolver. The C API cannot. | An `image` reference reads a local file (`svgelement.cpp`). | The probe did not test each path. | None found |

### Probe results

| Input | resvg | PlutoSVG |
| --- | --- | --- |
| `<text>` | Draws with the font that the probe gave it | Draws nothing |
| `<style>` with `fill:none` | Correct | Ignores the style and fills the shape black |
| `use` in 9 levels of 10 | Error after 60 ms, 89 MB | No end after 20 s |
| A path with a very small dash | Skips it | No end after 20 s |
| 200,000 nested groups | Error, with a depth limit of 256 | Ends, draws nothing |
| 250 nested opacity groups, 800 x 400 px | 0.3 s, 315 MB | Ends, draws nothing |
| 40,000 opacity layers, 800 x 400 px, 2.1 MB of SVG | No end after 20 s | 3.5 s |
| 40,000 randomly changed copies of two small files | No panic. 4,055 rendered, and the rest gave an error. | Not run |

[resvg issue 1233](https://github.com/linebender/resvg/issues/1233) is open. It lists SVGs of 433 to 5,456 bytes that take 30 to 70 s and up to 1.3 GiB.
resvg also had panics on hostile files in 2026, for example [1042](https://github.com/linebender/resvg/issues/1042) and [1190](https://github.com/linebender/resvg/issues/1190).

### Recommendation

Use resvg, in a child process.

- resvg covers the SVGs that design tools and diagram tools write. PlutoSVG and NanoSVG draw text as nothing, and a wrong picture is worse than a link.
- LunaSVG is the second choice. It builds with `zig build` alone, but it has no filters and a longer list of memory defects. In a child process, a memory defect can still run code.
- The child process gives the time limit and contains each panic, abort, and stack overflow. A limit check before the render cannot do that. Issue 1233 shows small files that pass such checks.
- The child is the bbr binary itself, started with an internal argument. So a release still holds one binary. The child handles this argument before it reads the environment, a setting, or the Credential.
- A small Rust wrapper of our own has one C function. It uses the Rust API and not the resvg C API, because only the Rust API can replace the reference resolver. The wrapper turns off `system-fonts`, `memmap-fonts`, `svgz`, and `raster-images`, and refuses every `image` reference, `data:` URLs included.
- An own workflow builds the wrapper with a locked `Cargo.lock` for the 4 targets. `build.zig.zon` pins each archive by hash. So `zig build` needs no Rust. The cost is a second release step for each resvg update.

ADR-0015 says that bbr decodes JPEG and GIF in its own process. It says nothing about SVG, so this needs an answer but contradicts no rule.
When the user approves the child process, the JPEG and GIF decode of slice 3 can use it too. That would need a change of ADR-0015.

### Text

The rasterizer reads no system font, because font files are system files and differ between machines.
bbr embeds one sans-serif font with an open licence, for example DejaVu Sans or Noto Sans, and maps every family name to it.
So text shows, but its shape and width can differ from the author's font. A character that the font does not have does not show correctly.
Without an embedded font, text would disappear, and the reviewer would see a wrong picture with no sign of it.

### SVG limits

These values are proposals. Ticket 04 sets them.

| Limit | Value | Above it |
| --- | --- | --- |
| Input | 1 MiB | `too large` |
| Elements | 20,000 | `too large` |
| Nesting | 256 | `too large` |
| Output | The placement size, and never above the ADR-0015 pixel limits | bbr scales down |
| Memory of the child | 256 MiB, counted by the allocator of the wrapper | `failed` |
| Time of the child | 2 s | `failed` |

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
- No test needs a Credential or starts bbr. Ticket 07 holds every check that needs a real terminal or Bitbucket.

## Out of scope

- Image Files in the diff. M35 owns them.
- WebP, Sixel, and the iTerm2 protocol.
- A disk cache, a browser session cookie, and an image request to `api.bitbucket.org`.
- The page and body caps of API requests. [Credential transport ticket 02](../credential-transport-hardening/issues/02-follow-next-links-only-on-the-api-origin.md) owns them and can use the capped reader of slice 1.

## Open questions for the user

1. Can bbr vendor Wuffs `v0.4.0-alpha.13`, one generated C file of 3.8 MB, for JPEG and GIF? The recommended answer is yes. The alternatives are a child process, which changes ADR-0015, or no JPEG and no GIF. Ticket 03 waits for the answer.
2. Which state does an image above the Session limits show, such as the 65th image? ADR-0015 names the limits but no state. The default is `too large`.
3. Can bbr use resvg for SVG, in a child process, with prebuilt libraries that a separate workflow makes? The recommended answer is yes. It adds about 2.7 MB to the binary and Rust to the release chain. The alternatives are LunaSVG in a child process, which needs no Rust and has no filters, or the text and the link only. Ticket 04 waits for the answer.
