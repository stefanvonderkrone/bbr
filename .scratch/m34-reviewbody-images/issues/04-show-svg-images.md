# 04: Show SVG images

Status: needs-info
Blocked by: 03
Spec: [M34 spec](../SPEC.md)

## What to build

bbr rasterizes an SVG of a ReviewBody to RGBA and shows it on the same `f=32` path as a JPEG.
The spec section "SVG rasterizer" names the recommended rasterizer, the evidence, and the rejected options.
[M35](../../m35-diff-image-files/SPEC.md) reuses the rasterizer for SVG Files in the diff, so its interface takes bytes and a size and knows no ReviewBody.

## Needed answer

The user must choose the rasterizer and the child process, open question 3 of the spec.
Set this ticket to ready-for-agent after the answer.

## Limits

The spec section "SVG limits" holds the values.

## Acceptance criteria

Isolation:

- [ ] A child process does the render. It starts with an empty environment, reads the SVG on its standard input, and writes only pixels or an error code.
- [ ] The child reads no setting and no Credential, opens no file, and makes no connection.
- [ ] A panic, an abort, a stack overflow, a memory limit, and a time limit in the child each give `failed`, and bbr goes on. A test forces each one.
- [ ] bbr kills the child at the time limit, on a Session replacement, and on a quit, and waits for its exit. No child stays.
- [ ] bbr checks the length of the pixels that the child returns against the size that it asked for.

Content:

- [ ] An `http`, `https`, `file`, or relative reference loads nothing. A test counts the connections and proves that a file on disk does not appear in the pixels.
- [ ] A `data:` URL that holds another SVG draws nothing. A `data:` URL with a raster image also draws nothing in this slice.
- [ ] A script, an event attribute, and an animation have no effect.
- [ ] An XML entity cannot read a file and cannot expand without a limit.
- [ ] A compressed SVG (SVGZ) shows `unsupported`.
- [ ] Text renders with one font that is part of the bbr binary. The rasterizer reads no system font. The font licence is in `THIRD_PARTY_NOTICES`.

Limits:

- [ ] Each limit of the spec has a test at the limit and one above it.
- [ ] bbr passes the placement size to the rasterizer, so an SVG never renders at its own claimed size.
- [ ] An SVG with no size and no `viewBox`, a zero size, and a size that is not finite each give a state and no crash.

Tests and build:

- [ ] Fixtures cover paths, gradients, a `<style>` element, a clip path, a mask, a filter, text, and `use`.
- [ ] Hostile fixtures cover deep nesting, `use` that multiplies, reference loops, nested masks and markers, a long CSS selector, many `tref` copies, and many opacity layers.
- [ ] Each prefix of each small fixture, and a fixed-seed mutation test, gives an image or an error. A fuzz target covers the rasterizer.
- [ ] A developer without a Rust toolchain can still run `zig build` and `zig build test`.
- [ ] The 4 CI targets and the release builds link the same pinned rasterizer version, and a hash check guards each file.
