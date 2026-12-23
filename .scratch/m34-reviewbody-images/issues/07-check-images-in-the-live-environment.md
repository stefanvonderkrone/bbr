# 07: Check images in the live environment

Status: ready-for-human
Blocked by: 04, 06
Spec: [M34 spec](../SPEC.md)

## What to build

A human checks the images in real terminals and on a real PullRequest.
The check needs the Credential, a live Bitbucket, and the terminals, so an agent cannot run it.
Steps 1 to 3 can run after ticket 02 lands. Step 4 needs tickets 03 and 04, step 5 needs ticket 05, and step 6 needs ticket 06.

Record only states, terminal versions, and yes or no results.
Never record a URL path, a query, Comment text, or a Repository name, because this repository is public.

## Steps

1. Private Repository. Open a PullRequest with a pasted screenshot in Ghostty.
   Make sure that the line shows `[open in browser]`, that no `{: ... }` text shows, and that a click opens the image in the browser.
2. Public Repository, if one is available. Open a PullRequest with a pasted PNG.
   Make sure that the image shows inline. No M32 run reached a storage host, so a failure here can be a storage host that ADR-0015 does not list.
3. External image. With no setting, make sure that the line shows `[blocked]`. With `[images] allow_external = true`, make sure that a PNG loads.
   Scroll, resize, open and close an Overlay, collapse and expand the card, and run an External Edit. Look for stale image parts. Remove the setting after the check.
   Open the PullRequest once with the network off. Make sure that each image shows `[failed]` after at most 20 s, because no loopback test covers a slow name lookup or a slow TLS handshake.
4. JPEG, GIF, and SVG. Repeat step 3 with a JPEG, a GIF, and an SVG that has text.
5. tmux in Ghostty with two panes. Check once with `allow-passthrough` on and once with it off. Zoom and unzoom the pane ten times, because one M32 run froze after a zoom.
   herdr in Ghostty. Repeat the scroll, the resize, and the Overlay.
6. GIF animation. Run the fixture in Ghostty, in tmux, and in herdr. Record which ones animate.
7. Apple Terminal. Make sure that the text and the link show, with no image bytes on the screen.

## Acceptance criteria

- [ ] Each step has a result under `## Completion`, with the bbr commit and the terminal versions.
- [ ] Each failure has its own ticket.
