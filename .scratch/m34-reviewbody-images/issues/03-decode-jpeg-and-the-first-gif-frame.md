# 03: Decode JPEG and the first GIF frame

Status: needs-info
Blocked by: 02
Spec: [M34 spec](../SPEC.md)

## What to build

bbr decodes a JPEG and the first frame of a GIF to RGBA and sends the pixels with `f=32`.
The spec section "Decoder decision" names the decoder, the evidence, and the rejected options.

## Needed answer

The user must approve the vendored Wuffs file, open question 1 of the spec.
Set this ticket to ready-for-agent after the answer.

## Acceptance criteria

- [ ] `vendors/wuffs` holds the pinned C file, its SHA-256, its version, and its licence. A test fails when the file changes. `THIRD_PARTY_NOTICES` holds the licence.
- [ ] The build compiles only the modules `BASE`, `GIF`, and `JPEG`. The core module stays free of C code.
- [ ] One Zig module wraps the decoder. It takes bytes and limits, and returns pixels or a typed error. No C type leaves it.
- [ ] bbr reads the dimensions and checks each limit before it allocates. The work buffer has its own limit.
- [ ] The decode runs outside the paint path, and a replaced Session frees its memory.
- [ ] bbr scales the pixels down to the size of the placement before it keeps or sends them. It never scales up.
- [ ] A GIF with 300 frames decodes only its first frame.
- [ ] Fixtures cover baseline and progressive JPEG, gray, CMYK, an interlaced GIF, a transparent GIF, and a first frame smaller than the canvas.
- [ ] Each prefix of each small fixture, and the two hostile prototype files `jpeg-truncated-scan.jpg` and `gif-300-frames.gif`, gives a typed error or an image, and never a crash.
- [ ] A `std.testing.fuzz` test covers each decoder. A fixed-seed mutation test runs in `zig build test`.
- [ ] A test proves that an allocation failure at each allocation gives an error and no leak.
- [ ] No production code calls a zigimg decoder or a `std.compress.flate` decoder on an image.
