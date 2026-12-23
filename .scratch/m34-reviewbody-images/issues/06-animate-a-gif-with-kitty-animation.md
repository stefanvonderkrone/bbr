# 06: Animate a GIF with kitty animation

Status: ready-for-agent
Blocked by: 03, 05
Spec: [M34 spec](../SPEC.md)

## What to build

bbr sends each further GIF frame with `a=f` and starts the loop with `a=a`.
The terminal plays the animation, and bbr has no timer.

## Notes

- The Ghostty 1.4.0 release notes list kitty animation, but no M32 run tested it.
- iTerm2 supports the kitty graphics protocol without animation. A terminal can accept `a=f` and still show only the first frame.
- An agent must not start bbr. So the agent makes the fixture and the byte tests, and [ticket 07](07-check-images-in-the-live-environment.md) holds the runs in Ghostty, tmux, and herdr.

## Acceptance criteria

- [ ] A GIF with at most 100 frames and at most 64 MiB of decoded pixels animates. Tests cover 100 and 101 frames, and both sides of the pixel limit. Above a limit, bbr shows the first frame.
- [ ] bbr counts the frames and the pixels before it decodes a second frame.
- [ ] Each frame shows the correct pixels after the GIF disposal and transparency rules.
- [ ] The delay of each frame and the loop count reach the terminal. A delay of 0 gets a fixed minimum.
- [ ] A terminal without animation shows the first frame and no error text.
- [ ] In tmux, each frame chunk has its own passthrough wrapper.
- [ ] A broken frame after the first one leaves the first frame visible.
- [ ] A small fixture lets a human check the escape sequences in Ghostty, tmux, and herdr without a Credential.
