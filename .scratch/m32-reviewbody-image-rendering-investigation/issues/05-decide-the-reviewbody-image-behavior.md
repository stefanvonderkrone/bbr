# 05: Decide the ReviewBody image behavior

Status: resolved
Blocked by: 04
Spec: [M32 spec](../SPEC.md)

## What to build

A human compares Variant A, the inline image, with Variant B, the image preview Overlay.
The human uses the screenshots and measurements from ticket 04.
The human records one decision and the values that the implementation needs.
This is a decision checkpoint, so an agent cannot close it.

## Steps

1. Read the research notes from tickets 01 and 02 and the evidence from ticket 04.
2. Look at the screenshots of each situation for both variants.
3. Pick one decision:
   inline image, image preview, both, text fallback only, or no change.
4. For each target terminal, decide if bbr shows images there or uses the fallback text.
   A terminal with stale images or broken scroll in ticket 04 can get the fallback text.
5. Decide the values in the list under "Acceptance criteria".
6. Review each choice in the "Choices this spec records" section of the spec.
   Keep it or change it, and give the reason.
7. Record the answers under `## Answer` in this ticket.

## Inputs

- The screenshots, `summarize` output, and matrix columns of ticket 04.
- The research notes of tickets 01 and 02, and the prototype at `da08e54` that ticket 03 names.

### Decode facts

The M32 review and the hardened prototype give these facts for the PNG path and the type limits.

Safe on Zig 0.16:

- bbr checks the header and the file structure with no allocation, as `m32.admit` does.
- Then bbr sends the original bytes to the terminal, and the terminal decodes them.
- kitty gets PNG with `f=100`. iTerm2 gets PNG, JPEG, or GIF.

Unsafe on Zig 0.16, because the decoders panic or allocate without a bound (M32P-1, M32P-2, M32P-3, X-3):

- zigimg or std flate on a PNG. A 141-byte PNG with valid chunk CRCs and a short deflate stream panics std flate with `integer overflow` (M32P-1).
- zigimg on a JPEG. A 762-byte truncated JPEG with `FF D9` at the end panics zigimg with `index out of bounds` at `jpeg/Scan.zig:58` (M32P-2).
- zigimg on a GIF. A 6,920-byte GIF with 300 frames grows the RSS from 13 MB to 326 MB (M32P-3).

A panic in `ReleaseSafe` stops bbr, and any Comment author can supply the bytes.
So the "decode with `zigimg`" PNG path in the acceptance criteria is unsafe for untrusted images.

Not proved: whether a hostile image can crash the terminal itself.
The prototype sends the original bytes, so the terminal decoder sees the hostile input.

### Bitbucket image facts

Ticket 04, I15 runs 1 to 4, observed one private PullRequest on 2026-12-19:

- A pasted image in a private Repository does not load with the API Credential. `bitbucket.org` redirects the request to its web sign-in page.
- So the product shows the fallback text for a Bitbucket-hosted image in a private Repository. A different authentication path would be needed to show it. That path is out of scope for M32, because bbr must not use a browser session cookie.
- Only external public images, with the external-load key on, and images in public Repositories can load. The public Repository case is not tested.
- The observed URL form is `/{}/{<repository-uuid>}/images/<file>`, with a kramdown attribute list after the image. The product must recognize this form and hide the list.

### Terminal facts

Ticket 04 also found:

- In tmux, only kitty Unicode placeholders keep an image inside its pane.
- With `allow-passthrough off`, placeholder rows stay empty. The product must detect this and show the fallback text.
- A zoom in tmux froze Ghostty once on `82e9ca0`. It did not happen again on `8dec106`. The cause is open.

## Acceptance criteria

- [x] `## Answer` names one decision and gives the reason from the evidence.
- [x] `## Answer` names, for each matrix column, whether bbr shows images or the fallback text.
- [x] For inline images, `## Answer` names the maximum rows, the upscale rule, and the aspect ratio rule. Proposed, operator to confirm.
- [x] `## Answer` names the behavior at each Reply indentation and in a collapsed ReviewCard disclosure. Proposed, operator to confirm.
- [x] `## Answer` names the Action and keys for the image preview, if Variant B stays. Variant B does not stay.
- [x] `## Answer` names the PNG path: decode with `zigimg`, or `f=100`. Proposed, operator to confirm.
- [x] `## Answer` names the final byte, dimension, type, and concurrency limits, and a memory budget. Proposed, operator to confirm.
- [x] `## Answer` names the cache lifetime and when bbr frees a terminal image. Proposed, operator to confirm.
- [x] `## Answer` names the final fallback text for each state. Proposed, operator to confirm.
- [x] `## Answer` keeps or changes each recorded choice of the spec, with a reason. Proposed, operator to confirm.
- [x] `python3 tools/check_agent_docs.py` passes.

## Answer

### Operator decisions (2026-12-19)

1. Decision: option 1b. bbr always tries to show each image, inline in its ReviewCard (Variant A). Every image line shows its authored link as a clickable OSC 8 hyperlink, with or without the image.
   Reason: I15 showed that a pasted image in a private Repository never loads with the API Credential. The link lets the reviewer open it in the browser. The inline image worked in Ghostty, tmux with placeholders, and herdr.
2. Loading: bbr loads a Bitbucket image with the Credential under the strict path and redirect rules. It also loads external public https images by default, with no Credential, from a public host name on port 443 only.
3. Terminals:

   | Column | Result |
   | --- | --- |
   | Ghostty, kitty, other kitty-protocol terminals | Images, direct placement. |
   | tmux | Images through kitty Unicode placeholders, only when `allow-passthrough` is on. Else the fallback text. |
   | herdr | Images, direct placement. |
   | Apple Terminal, WezTerm without placeholders, iTerm2, any terminal without kitty | Fallback text. |

4. Any failure gives the fallback text. The `{: ... }` attribute list after an image is hidden.
5. Ticket 04 is closed on the current evidence.

### Proposed values

Each item is `proposed, operator to confirm`. The values come from the prototype and ticket 04.

- Size: the card content width, at most 12 rows, never upscaled, aspect ratio kept. Unknown cell size: assume 8 x 16 px.
- Reply indentation: the image uses the content width at that depth. Collapsed disclosure: the image counts toward the row budget and is cropped at the footer.
- Preview: none. Variant B is dropped, so no Action and no keys.
- PNG path: `f=100`, the original bytes. bbr decodes no pixels. kitty gets PNG only, so JPEG and GIF show `unsupported`.
- Limits: 10 MiB body, 8192 px per side, 33,177,600 px total, 1 frame, 64 images per Session, 20 s per image, 3 redirects.
- Concurrency: 2 images at a time.
- Memory budget: 128 MiB of retained image bytes per Session. The fixture runs peaked at 0.4 MB.
- Cache: memory only, for one Session. bbr fetches each image once per Session. It frees a terminal image when its rows leave the Buffer, on a Session replacement, and after an External Edit.
- Fallback text: the M23 text, then one state: `loading`, `blocked`, `failed`, `too large`, `unsupported`, or `sign-in` for a sign-in redirect.
- Spec choices:
  1. Prototype location: keep. It worked.
  2. `[images] allow_external` default `false`: change to `true` per the operator. This is an open question, see below.
  3. Host list and image path: change. The path rule has two forms, `/repo/<hash>/images/<file>` and `/{}/{<uuid>}/images/<file>`.
  4. Redirects: keep.
  5. Storage hosts: keep, with the list `bbuseruploads.s3.amazonaws.com`, its regional form, and `api.media.atlassian.com`. No run reached a storage host.
  6. LocalReview: keep.
  7. Starting limits: keep, and add the frame, entry, retained-byte, and time limits.
  8. Types: change to PNG only on kitty.
  9. Cache: keep.
  10. Inline size: keep.
  11. Fallback state: keep, and add `sign-in`.
  12. ADR number: keep, ADR-0015.
  13. Relative references: keep the fallback.

### Open question

The operator's external-by-default decision conflicts with three earlier sources: the [brief](../brief.md) records that the user chose "default off" on 2026-10-30, because an external load reveals the reviewer's IP address and can be a tracking pixel. User story 3 and choice 2 of the [spec](../SPEC.md) say the same. No ADR records the default. The operator must say which choice holds before the implementation builds the key.

## Comments

On 2026-11-02, the M32 prototype alignment run added the `## Inputs` section with the decode facts.
The facts come from the M32 review findings M32P-1, M32P-2, M32P-3, and X-3, and from the prototype at `da08e54`.
The status stays `ready-for-human`, because only the human makes this decision.

On 2026-12-16, the merge run added the [operator script](../evidence/operator-script.md).
Its step 5 lists each line that `## Answer` needs.

On 2026-12-19, the operator decided option 1b and asked the agent to propose the other values. The ticket is resolved for the operator's decisions. The proposed values and the open question stay for the operator to confirm.
