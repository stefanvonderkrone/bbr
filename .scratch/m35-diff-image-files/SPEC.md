# M35 Diff image files

Status: needs-triage
Milestone: M35

The operator asked for this milestone on 2026-12-19.
This spec records the request, the proposed shape, and the open questions.
It is not ready for implementation tickets.
M35 needs M34, the ReviewBody image milestone.
ADR-0015 holds the M32 image decisions that M35 reuses.
ADR-0015 and the M34 section of TODO.md land with the M32 branch.

## Problem Statement

A PullRequest can add, change, or delete an image file.
Today the diff shows such a File as a binary File.
File Enrichment marks the side as `binary`, with its size when the size is known.
The reviewer cannot see the image in bbr.
The reviewer must open the image in another tool to review it.

The operator's projects use JPEG and PNG, and at most WebP.
The operator also wants SVG.

## Solution

bbr shows the image of an image File in the diff, where the terminal can show it.

- A changed image shows the old image and the new image side by side.
- An added image shows only the new image.
- A deleted image shows only the old image.
- Each image keeps a text line with the side, the format, the size in bytes, and the pixel dimensions.
- A terminal without a supported protocol shows the text line and a state, as the M34 fallback text does.

The delivery order is PNG and JPEG first, then WebP, then SVG.
Each later format is its own ticket with its own risk.

## Reuse of the M34 image path

M35 builds no second image path.
It uses the M34 path and the ADR-0015 rules for these parts:

- Placement. Direct placement in terminals with the kitty graphics protocol and in herdr. Unicode placeholders in tmux, only when `allow-passthrough` is on. Fallback text in every other terminal.
- Escape sequences. PNG goes as its original bytes with `f=100`. A decoded JPEG goes as RGBA with `f=32`.
- Decoding. The M34 JPEG decoder, with its header checks, fuzz tests, and broken-file tests. A decode must never stop bbr.
- SVG. The M34 rasterizer, with its child process, limits, font, and hostile-file tests. [M34 ticket 04](../m34-reviewbody-images/issues/04-show-svg-images.md) lands it first, because the user asked for SVG in ReviewBodies on 2026-12-23. The rasterizer choice is still open there.
- Limits. The ADR-0015 limits on body size, pixels per side, and total pixels apply to each side of an image File.
- Cache and free rules. Memory only, for one Session. bbr frees a terminal image when its rows leave the Buffer, on a Session replacement, and after an External Edit.

The ADR-0015 rules for Credentials, redirects, and external images do not apply.
M35 loads no image from a URL.

## Image bytes

bbr already reads the bytes of each side of a File for File Enrichment.
M35 reads the image bytes from the same sources:

- A LocalReview reads the bytes from git objects.
- A Bitbucket PullRequest reads the bytes from the Bitbucket diff or file source that bbr already uses for File bytes.

M35 adds no Credential use.
It sends the Credential only where bbr already sends it for File bytes.

## Formats

| Format | Order | Work | Risk |
| --- | --- | --- | --- |
| PNG | 1 | No decode. Send the bytes with `f=100`. | Low. Header and dimension checks only. |
| JPEG | 1 | Use the M34 decoder. | The M34 decoder risks, which M34 owns. |
| WebP | 2 | Needs a decoder. Lossy WebP is a large decoder. libwebp is a realistic path. | A new C library in the build, with fuzz tests and broken-file tests. |
| SVG | 3 | Use the M34 rasterizer. | The M34 rasterizer risks, which M34 owns. |

WebP and SVG each get a separate ticket.
The WebP ticket records its library choice, the build cost, and the security checks before any code.
The SVG ticket adds no library.

## Open questions

1. Layout at 80 columns. Side by side can make each image too small. Stacked old above new is the alternative. The operator must decide, or a prototype must show the result.
2. Size diff and pixel diff. A size change line or a pixel diff image is out of scope unless the operator wants it.
3. Large files. An image above the ADR-0015 limits shows `too large`. The question is whether the diff needs other limits, for example on the number of image Files in one Review.
4. Git LFS pointers. A File in Git LFS holds a pointer text, not the image. The question is whether bbr shows the pointer text, a state, or fetches the LFS object.

## Out of scope

- Images in ReviewBodies. M34 owns them.
- Formats other than PNG, JPEG, WebP, and SVG, for example GIF in the diff, unless the operator adds them.
- Editing or commenting on an image region.
