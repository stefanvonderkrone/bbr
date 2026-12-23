# 02: Load images and show PNG inline

Status: ready-for-agent
Blocked by: 01
Spec: [M34 spec](../SPEC.md)

## What to build

bbr loads each Image Reference of the published Session and shows its state.
A PNG shows below its text line in a terminal with the kitty graphics protocol and in herdr.

Most pasted images in a private Repository end with `[open in browser]`.
Build and test that path first. Add the inline PNG after it.

## Order

1. Hide a `{: ... }` attribute list that follows an image.
2. Add the image seam that Presentation calls, with a fake. Add the loader, its limits, and the states.
3. Paint the state after the text and the link.
4. Detect the terminal with the [M32 detection rule](../../m32-reviewbody-image-rendering-investigation/research/terminal-image-protocols.md). tmux gives the text fallback until [ticket 05](05-show-images-in-tmux-with-unicode-placeholders.md).
5. Check the PNG structure and dimensions, then place the PNG.
6. Remove the README sentence that says that `[images] allow_external` has no effect yet.

## Acceptance criteria

Text, state, and link:

- [ ] Each state of the spec has a test that reads the painted text.
- [ ] In every state, and with the image shown, the destination cells carry the authored destination as an OSC 8 hyperlink. The link never holds a redirect target or a signed URL.
- [ ] The link covers each wrapped row of a long destination, at each Reply indentation, and in a collapsed ReviewCard.
- [ ] An encoded `/%7B%7D/%7B<uuid>%7D/images/<file>` destination with empty alternative text keeps its link and shows `[open in browser]` after a sign-in outcome.
- [ ] bbr hides `{: data-layout='center' }` after an image. It does not hide the same text after a word, in inline code, or in a code block. A broken list stays visible.
- [ ] A Search Occurrence and a yank still map to the authored text.

Loader:

- [ ] bbr fetches each image once per Session, also when two Comments hold the same destination.
- [ ] At most 2 fetches run at one time, at most 64 images load per Session, and bbr keeps at most 128 MiB of image bytes. Each limit has a test at the limit and one above it.
- [ ] A fetch is an owned command. Its completion passes the Session Epoch check, and a stale completion frees its bytes.
- [ ] A Session replacement and a quit cancel each fetch and join it.
- [ ] `fetchImage` allocates the body on another thread, so its allocator is safe for threads.
- [ ] A fetch never delays Candidate Session acquisition or File Enrichment.
- [ ] A LocalReview sends no Credential.
- [ ] With `allow_external` off, a fake image source counts no external request.
- [ ] A failure gets one diagnostic record under ADR-0014, with the phase and the status and no URL.
- [ ] A terminal without a supported protocol starts no fetch.

PNG:

- [ ] bbr checks the signature, the chunk lengths, the CRCs, and `IHDR` with no allocation. A truncated PNG gives `failed`. A side above 8192 px, more than 33,177,600 px, or an APNG gives `too large`.
- [ ] bbr sends the original bytes with `f=100` and decodes no PNG.
- [ ] The image uses the card content width and at most 12 rows, keeps its aspect ratio, and never grows above its size. An unknown cell size counts as 8 x 16 px.
- [ ] The image rows count toward the ReviewCard row budget, and a collapsed disclosure crops the image at its footer.
- [ ] An Overlay covers the image, and the image returns after the Overlay closes.
- [ ] bbr frees a terminal image when its rows leave the Buffer, on a Session replacement, and after an External Edit.
- [ ] Only numbers that bbr makes and base64 enter an image escape sequence.
- [ ] bbr turns on only the graphics capability. The detection does not turn on the kitty keyboard protocol, mode 2027, mode 2048, or pixel mouse reports.
