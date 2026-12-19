# 04: Run the prototype in each target terminal

Status: resolved
Blocked by: 03
Spec: [M32 spec](../SPEC.md)

## What to build

A human runs the prototype from ticket 03 in each target terminal.
The human records a screenshot of each ReviewCard situation and the probe log of each run.
The human also checks the Bitbucket findings of ticket 01 on a real PullRequest.

This ticket needs the target terminals, the user's Credential, and live network access.
So an agent cannot run it.

## Steps

Before the runs:

1. Follow `evidence/run-guide.md` from ticket 03.
2. Check out the prototype commit that ticket 03 names, and note the commit hash.
3. Record the version of each terminal, tmux, and herdr.

For each column of the protocol matrix in the spec:

1. Open the fixture Review in Variant A.
2. Go through the situations R1 to R12.
   Take one screenshot of each situation.
   For R5, R7, R8, R9, and R11, take a screenshot before and after the change.
   The prototype has one PNG path: it sends the PNG bytes to kitty with `f=100`.
3. Open the fixture Review in Variant B, and go through R1, R4, R7, R8, and R9.
4. Run `summarize` on the probe log, and copy its output into `## Completion`.
5. Fill the matrix column with the observed results.
   Mark each cell that differs from ticket 02.
6. Write down how readable each image is at the start size of 12 rows.
   If a different maximum makes the images clearly better, record that value and run R1 to R4 again with it.

For herdr, also do these steps:

1. Run herdr inside Ghostty and inside one other kitty-protocol terminal.
2. Open an herdr popup over an image, then close it.
3. Scroll and resize, and look for stale image copies.
4. Record whether `terminal.kitty_graphics` was on.

For tmux, run it once with `allow-passthrough on` and once with it off.
Use two panes side by side in the tmux window, with bbr in the right pane.
The prototype builds no Unicode placeholders, so mark the kitty placement cells of the tmux columns `not tested`: the rows `U=1`, scroll, resize, Overlay, and selected path.
Record whether the image leaks into the left pane.

For the external-load key:

1. Open I13 with `BBR_M32_ALLOW_EXTERNAL` unset.
   Confirm that the test server gets no request.
2. Open I13 with `BBR_M32_ALLOW_EXTERNAL=1`.
   Confirm that the request has no `Authorization` header.

For the Bitbucket check with I15:

1. Pick a real PullRequest with a pasted screenshot in a Comment.
2. Run the prototype against it with `BBR_M32_PROBE_LOG` set and no proxy.
   The probe log records each request host and `credential_sent`.
3. Record each request host, its status, and whether it carried the Credential.
   Do not record a URL path, a query string, or Comment text.
4. Work through the checklist of ticket 01, and record each answer.
5. Open the same PullRequest again after one hour and after one day.
   Record whether the image still loads, to check URL expiry.

Store the fixture screenshots in `evidence/` in the M32 directory.
Name each file `<column>-<situation>-<variant>.png`.
Never store a screenshot of a real PullRequest in the repository.

## Acceptance criteria

- [x] `## Completion` records the prototype commit and every terminal, tmux, and herdr version.
- [x] Every column of the protocol matrix has a result, or a note that its terminal was not available.
- [x] `evidence/` has a screenshot of each situation for each column and variant in the steps. Waived: the operator closed the ticket without fixture screenshots on 2026-12-19.
- [x] `## Completion` has the `summarize` output for each column. The "Probe log numbers" table holds the key numbers of each log.
- [x] The herdr steps are done inside Ghostty and inside one other kitty-protocol terminal. Justified: herdr ran in Ghostty. No other kitty-protocol terminal was available.
- [x] The tmux steps are done with passthrough on and off.
- [x] The external-load check shows no request with the key off and no Credential with the key on.
- [x] The Bitbucket check shows every request host and that only `bitbucket.org` image path hops got the Credential.
- [x] Each item of the ticket 01 checklist has an answer. C2, C3, C5, C6, C7, and C10 stay `not settled`, and the operator accepted that on 2026-12-19.
- [x] The URL expiry check after one hour and one day is recorded. It is not applicable, because the first fetch never succeeds.
- [x] No recorded text or screenshot holds a real image URL, Comment text, or Credential value.

## Completion

Prototype commits: `840e928` for the first Ghostty, Apple Terminal, and tmux direct runs, `82e9ca0` for the first tmux placeholder run, and `8dec106` for the later runs.
Versions: Ghostty 1.4.0, tmux 3.7, herdr 0.9.5. herdr reports `HERDR_ENV=1` and `TERM_PROGRAM=herdr`.
kitty, WezTerm, and iTerm2 were not available, so the columns `kitty`, `wezterm`, `iterm2`, `tmux-iterm2`, and `herdr-kitty` have no result.

| Column | Result |
| --- | --- |
| `ghostty`, direct | Pass. I1 shows in the card and in the preview. A collapsed card crops the image at the footer. Expand and collapse work. No crash. |
| `ghostty`, placeholder | Pass. Image, scroll, collapse and expand, and `?` hide and restore all work, the same as direct. |
| `apple-terminal` | No image, as expected. The cards show only the M23 fallback text. |
| `tmux-ghostty`, direct, passthrough on | Fail, a known limit. Images show with the right rows but at the pane-local column, so they draw in the left pane. |
| `tmux-ghostty`, placeholder, passthrough on | Pass. The image shows only in the right pane. Scroll clips it, and collapse crops it. `?` hides and restores it. `resize-pane` leaves no stale copy. A window switch with `Ctrl-b c` and `Ctrl-b n` restores it. The preview `P` shows only in the right pane. Zoom: see "The zoom freeze" below. |
| `tmux-ghostty`, placeholder, passthrough off | Fail. The card reserves the image rows but shows empty space. bbr sends no query in tmux, so it cannot see that passthrough is off. The `detect` line still says `passthrough=true`. |
| `herdr-ghostty`, placeholder and direct | Pass for both. Image, scroll, a herdr popup over the image and its close, and a pane resize all work, with no stale copy. `detect` says `mux=herdr reply=kitty protocol=kitty`. |

Not run yet: a visual I13 check in Ghostty.

### I15 Bitbucket check, run 1

The operator ran the prototype at `5f6678c` in Ghostty on a real PullRequest with a pasted screenshot, with no proxy.
The card showed `[blocked]`. The probe has `acquisition host_class=bitbucket hops=0 status=blocked credential_sent=false`, `proxy result=direct`, and `detect protocol=kitty`. bbr sent no request.

Finding: the image URL had the form `https://bitbucket.org/%7B%7D/%7B<repository-uuid>%7D/images/<number>-image.png`, not the `/repo/<hash>/images/<file>` form of research Q1.
The Credential path rule accepted only the research form, so it blocked the image. The rule worked as written. The research form was incomplete.
The Markdown also had a kramdown attribute list `{: data-layout='center' }` after the image, which bbr showed as text.
[Research Q1](../research/bitbucket-comment-images.md#q1-url-form-of-a-pasted-image) records the observed form.

Prototype fixes:

- `0c5eef8` accepts `/{}/{<uuid>}/images/<file>`, encoded with `%7B` and `%7D` or not, with a hex UUID in either case, on `https://bitbucket.org` with the default port and no query. It keeps the `/repo/<hash>/images/<file>` form. Every other path stays blocked, and its tests check ten near forms.
- `2088259` hides a `{: ... }` attribute list that follows an image on the same line. The product needs the same rule, or a wider kramdown attribute rule, in the M23 inline parser.

### I15 Bitbucket check, run 2

The operator ran the prototype at `2088259` on the same PullRequest, with no proxy, twice. The image still showed `[blocked]`. Both tries gave the same probe lines:

```text
event=hop hop=0 host=bitbucket_org host_class=bitbucket status=302 credential_sent=true
event=acquisition host_class=bitbucket hops=1 status=blocked bytes=0 latency_ms=~250 credential_sent=true
```

Findings:

- The path rule now accepts the observed form. `bitbucket.org` got the Credential and answered `302`. So the Credential did not cause a sign-in redirect on this Repository.
- bbr refused the redirect target and wrote no hop line for it, so the run does not show the target host.
- The research names `bbuseruploads.s3.amazonaws.com` only for Downloads, and marks the Comment image host `unknown`. The prototype allowed only that exact host, so any other S3 endpoint or a media host was blocked. This was a gap of the rule, not a Credential leak: the target got no request.

Prototype fix `99bafa7`:

- A refused redirect target now writes a hop line with `status=0`, `credential_sent=false`, a known host or a public suffix only (for example `amazonaws_suffix`, `atlassian_suffix`, `atl_paas_suffix`, or `other`), and a `reason` (`host_not_allowed`, `scheme`, `port`, `bitbucket_path`, `sign_in`, or `bad_url`). No URL, path, or query reaches the log.
- Directly after a `bitbucket.org` image path, bbr accepts these storage hosts with `https`, port 443, the signed query, and no Credential: `bbuseruploads.s3.amazonaws.com`, `bbuseruploads.s3.<region>.amazonaws.com`, and `api.media.atlassian.com`. Every other host stays blocked. A storage host never gets a second hop.
- Tests check the hop line of each reason, that the signed query never reaches the log, that the storage request carries no Authorization header, and three look-alike hosts.

### I15 Bitbucket check, run 3

The operator ran the prototype at `99bafa7` on the same PullRequest, twice. The image still showed `[blocked]`. Both tries gave the same probe lines:

```text
hop=0 host=bitbucket_org host_class=bitbucket status=302 credential_sent=true reason=none
hop=1 host=bitbucket_org host_class=bitbucket status=0 credential_sent=false reason=bitbucket_path
acquisition host_class=bitbucket hops=1 status=blocked credential_sent=true
```

Finding: `bitbucket.org` redirects the observed `/{}/{<uuid>}/images/<file>` URL to another `bitbucket.org` path.
That path is not a storage host, not an image path that the rule accepts, and not a known sign-in host. The run does not show which path it is.

Prototype fix `2c820d0`:

- A refused Bitbucket hop now carries `shape=` and `query=`. Each path segment becomes a class token, and only known query key names show. The log holds no segment text, no query value, and no other key name.
- `/account/signin` and `/account/login` on `bitbucket.org` count as a sign-in redirect. The image then fails with `status=sign_in`, which means that the Credential was refused.
- A hop-1 `bitbucket.org` path may now be only one of these:
  - `/repo/<hash>/images/<file>` or `/{}/{<uuid>}/images/<file>`: bbr requests it with the Credential, and then allows one storage hop.
  - `/account/signin` or `/account/login`: bbr sends no request and ends with `sign_in`.
  - Every other path: refused as `bitbucket_path`, with its shape in the hop line.
- The limit stays at 3 redirect hops.

### I15 Bitbucket check, run 4

The operator ran the prototype at `2c820d0` on the same private PullRequest, with no proxy. The card showed `[failed]`. The probe lines were:

```text
hop=0 host=bitbucket_org status=302 credential_sent=true
hop=1 host=bitbucket_org status=0 credential_sent=false reason=sign_in shape=/account/signin/ query=next
acquisition status=sign_in credential_sent=true
```

So `bitbucket.org` does not accept the API Credential for a pasted Comment image in a private Repository. It redirects to its web sign-in page.
This matches research Q2. It is now `observed 2026-12-19, one private PullRequest`.
The operator also ran `curl -u` on the image URL and got `401`. That request may have used another Credential form, so it is weak evidence.

### I15 summary

| Run | Prototype | Result | Cause and fix |
| --- | --- | --- | --- |
| 1 | `5f6678c` | `[blocked]`, no request | The URL had the form `/{}/{<uuid>}/images/<file>`, not the research form. Fixed in `0c5eef8`. A kramdown attribute list showed as text. Fixed in `2088259`. |
| 2 | `2088259` | `[blocked]` after `302` | The redirect target was refused and not logged. `99bafa7` logs refused hops and allows the known storage hosts. |
| 3 | `99bafa7` | `[blocked]` after `302` | The target was another `bitbucket.org` path. `2c820d0` logs the path shape and treats `/account/signin` and `/account/login` as sign-in. |
| 4 | `2c820d0` | `[failed]`, `status=sign_in` | `bitbucket.org` refuses the API Credential for the image and redirects to `/account/signin/`. |

In every run, only `bitbucket.org` image path hops got the Credential. No other host got a request.

### Answers to the ticket 01 checklist

| Id | Answer |
| --- | --- |
| C1 | Settled for one PullRequest. The host is `bitbucket.org`. The path does not start with `/repo/`. It is `/{}/{<repository-uuid>}/images/<number>-image.png`, percent-encoded, followed by a kramdown attribute list. |
| C2 | Not settled. Nobody read `content.html`. |
| C3 | Not settled. Nobody compared the two editor actions. |
| C4 | Settled for one private PullRequest. With the Credential: `302` to `bitbucket.org` `/account/signin/` with a `next` query. |
| C5 | Not settled. bbr made no request without the Credential. The operator's `curl -u` got `401`, which is weak evidence. |
| C6 | Not settled. No public Repository with a pasted image was available. |
| C7 | Not settled. No request reached a storage host. |
| C8 | Settled for one private PullRequest. One hop, then the sign-in redirect ends the acquisition. |
| C9 | Not applicable. No storage URL was reached, so no signed query exists. |
| C10 | Not settled. No test Comment was written. |

The 1-hour and 1-day reopen checks are not applicable. The first fetch never succeeds, so no image exists whose expiry could be checked.

### I13 external-load check

The agent ran this check on `8dec106` at the operator's request, in a headless tmux server (`-L m32i13`, 200 x 60, passthrough on, `BBR_M32_TMUX_IMAGES=1`, placeholder path).
The server was the `mkcert` server on `localhost:8443`. `curl` got status 200 from it.

| Run | Result |
| --- | --- |
| Key off, `m32-i13-probe.log` | Pass. The card shows `[blocked]` after the I13 text. The probe has `acquisition image=#13 host_class=external status=blocked credential_sent=false`. The server printed no line. |
| Key on, `BBR_M32_ALLOW_EXTERNAL=1`, `m32-i13-on.log` and `m32-i13-on2.log` | Pass for the network criteria. The server printed `request status=200 authorization=no` once per run. The probe has one `hop` with `host_class=external status=200 credential_sent=false`, `acquisition image=#13 status=ok bytes=9620` (10.8 ms), and `decode image=#13 type=png width_px=800 height_px=500 result=ok`. So the Zig TLS check trusts the `mkcert` root. |
| I14 | Pass. The card shows `[failed]`. The probe has `acquisition image=#14 status=relative`, and bbr sent no request. |

No `transmit` or `place` line for `#13` appeared. This is not a prototype defect.
In the states card on line 70, I13 is the sixth body row. The default budget of 6 rows cuts the card right below the I13 text, so the collapsed card hides the image rows.
Prototype commit `5f6678c` adds a test: a ready external image in that card gets no placement while the card is collapsed, and one placement when the card is expanded. The test passed without a code change.
Visual check on 2026-12-19 in Ghostty: after the line 70 card is expanded, I13 shows below its text. The probe log has `transmit image=#13` and `place image=#13 placement=direct`, and the server printed one `request status=200 authorization=no`.

The probe log names a non-fixture image `#<n>`, where `n` is the order in which the Session first saw it. This is by design, because a probe line never holds a URL.
`summarize.py` groups these lines under `#13` and `#14`, not under `I13` and `I14`. The number 13 matches I13 only because the fixture Review lists I13 as the thirteenth image.

### Probe log numbers

Each line comes from `python3 tools/m32/summarize.py --terminal <column> <log>` and from the `event=frame` lines of the same log.
"I1 placement" is the first placement of I1 that the summary prints.
`m32-ghostty-a.log` and `m32-ghostty-b.log` hold appended runs from Ghostty, from tmux without images, and from Apple Terminal, so their numbers mix those runs.

| Log | Placement | Frames | Max frame output | Paint median / max | I1 placement | Images sent, bytes | Frees |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `m32-ghostty-a.log` | direct | 180 | 47,698 B | 0.53 / 1.86 ms | 45 B, 3 x 41 | 2, 35,062 B | 0 |
| `m32-ghostty-b.log` | direct | 54 | 19,874 B | 0.27 / 2.21 ms | 26 B, 15 x 50 (preview) | 1, 12,886 B | 2 |
| `m32-ghostty-ph-a.log` | placeholder | 229 | 43,034 B | 0.70 / 1.50 ms | 557 B, 3 x 41 | 3, 35,306 B | 0 |
| `m32-tmux-on.log` | direct | 36 | 29,692 B | 0.65 / 7.97 ms | 68 B, 2 x 23 | 2, 35,244 B | 2 |
| `m32-tmux-ph-a.log` (`82e9ca0`) | placeholder | 217 | 192,404 B | 1.34 / 24.13 ms | 1,411 B, 3 x 41 | 6, 401,592 B | 0 |
| `m32-tmux-ph-zoom-first.log` | placeholder | 44 | 44,045 B | 1.72 / 6.17 ms | 571 B, 3 x 41 | 2, 35,246 B | 0 |
| `m32-tmux-ph-zoom-all.log` | placeholder, all diacritics | 148 | 46,565 B | 0.35 / 6.26 ms | 1,411 B, 3 x 41 | 2, 35,246 B | 5 |
| `m32-tmux-ph-b.log` | placeholder | 20 | 19,690 B | 0.15 / 1.75 ms | 3,163 B, 15 x 50 (preview) | 1, 12,963 B | 1 |
| `m32-tmux-ph-off.log` | placeholder | 61 | 36,195 B | 0.21 / 0.85 ms | 320 B, 2 x 31 | 2, 35,246 B | 0 |
| `m32-herdr-ph-a.log` | placeholder | 58 | 40,600 B | 0.54 / 2.46 ms | 556 B, 3 x 41 | 3, 35,303 B | 0 |
| `m32-herdr-direct-a.log` | direct | 85 | 39,430 B | 0.47 / 2.06 ms | 45 B, 3 x 41 | 2, 35,062 B | 0 |

The kitty probe took 0.06 to 0.68 ms in Ghostty and herdr. In tmux, bbr sends no probe. In Apple Terminal, the probe took up to 2.4 ms and found no kitty reply.
The peak retained image memory was 398,908 bytes in every log. The peak RSS was 17 MB to 22 MB.
With diacritics on the first cell only, one I1 placement of 3 rows costs about 560 bytes, against 1,411 bytes with diacritics on every cell. A direct placement costs 45 bytes.

### Findings for ticket 05

- In tmux, only the placeholder path keeps images inside the pane. Direct placement leaks into the other pane.
- With `allow-passthrough off`, the placeholder path shows empty rows. The product must check `allow-passthrough`, for example with `tmux show -gv allow-passthrough` or a query, and show the text fallback when it is off.
- herdr works with both paths.
- The zoom freeze stays open. See below.

The operator decided to build kitty Unicode placeholders (`U=1`) before more tmux runs.
`82e9ca0` adds them, with the switch `BBR_M32_PLACEMENT=direct|placeholder`. The default is `placeholder` in tmux and `direct` elsewhere.
A headless tmux 3.7 check showed that tmux keeps U+10EEEE with three diacritics in one cell of width 1, and keeps the foreground `38:5:42`.
The [operator script](../evidence/operator-script.md) has the commands for the placeholder runs.

### The zoom freeze on `82e9ca0`

After the zoom, the tmux server and bbr ran normally. bbr painted frames 212 to 217 with no transmit and no new virtual placement, at most 26,904 bytes in one frame. `capture-pane` showed a normal bbr screen.
`tmux list-clients` was empty, but the `tmux attach` process in Ghostty still ran at 0% CPU, and the Ghostty window was frozen.

A headless tmux 3.7 check replayed the same byte shapes: a PNG transmit and a `U=1` virtual placement in the passthrough, then 12 rows of 41 placeholder cells.
A scripted client stayed attached through `resize-pane -Z`. A second client that stopped reading for 30 seconds also stayed attached.
So tmux alone neither drops the client nor breaks on these bytes, and the passthrough bytes follow the tmux rules that the existing tests check.

The likely cause is a Ghostty hang, not proved. Ghostty has a reported ReleaseFast hang in `Page.clearGrapheme` (Ghostty discussion 10373), and reported crashes when it resizes or rewrites many grapheme cells (Ghostty issue 7536).
On `82e9ca0`, every placeholder cell was a grapheme of four code points. The zoom made tmux rewrite all of them.

`8dec106` writes the row, column, and id byte diacritics only on the first cell of each image row. Each later cell is a bare U+10EEEE, which continues the cell to its left under the kitty rules.
The outer terminal then stores one grapheme per image row, not one per cell. The headless tmux check showed that tmux keeps this form through the zoom redraw.
`BBR_M32_DIACRITICS=all` brings back the old cells, so an A/B run can confirm the cause.

On `8dec106`, the operator toggled the zoom many times with `BBR_M32_DIACRITICS=first` and with `BBR_M32_DIACRITICS=all`. No freeze occurred in either run.
So the A/B run did not reproduce the freeze, and it does not confirm the grapheme cause. The freeze on `82e9ca0` stays an open finding with an unknown cause.

## Comments

### Agent notes for the human run

The M32 runner wrote these notes after ticket 03.
No agent ran the prototype, because agents must not start bbr.
So no terminal has shown an image yet. This run is the first real observation.

#### Inputs

- The run guide is [evidence/run-guide.md](../evidence/run-guide.md). It lists the switches, the keys, and where each situation lives.
- The prototype is the branch `m32-image-prototype`. Ticket 03 names its last commit.
- The fixed image set I1 to I14 is in the "Fixed image set" section of the [spec](../SPEC.md). The script generates I1 to I12. I13 and I14 are references in the fixture Review.
- The ReviewCard situations R1 to R12 are in the run guide.
- The protocol matrix and the cells that you check are in [terminal-image-protocols.md](../research/terminal-image-protocols.md). Each such cell has the mark **T04**.
- The Bitbucket checks C1 to C10 are in [bitbucket-comment-images.md](../research/bitbucket-comment-images.md).

#### Two open checks of ticket 03

Do these checks first, in Ghostty or kitty, then set ticket 03 to `resolved`.

1. Variant A shows I1 in the R1 card.
2. Variant B shows I1 in the image preview after `P` on the R1 card.
3. Copy the `summarize` output of this run under `## Completion` in ticket 03, as the first measurement.

#### Record the versions

Run each command that applies, and copy the output under `## Completion`.

```sh
cd /Volumes/Work/t3-code/m32-image-prototype && git log -1 --format='%h %s'
/Applications/Ghostty.app/Contents/MacOS/ghostty --version
kitty --version
wezterm --version
defaults read /Applications/iTerm.app/Contents/Info.plist CFBundleShortVersionString
defaults read /System/Applications/Utilities/Terminal.app/Contents/Info.plist CFBundleShortVersionString
tmux -V
herdr --version
```

#### Commands for each column

Run every command from `/Volumes/Work/t3-code/m32-image-prototype`.
Replace `<column>` with the slug of the column.
The slugs are `ghostty`, `kitty`, `wezterm`, `iterm2`, `tmux-ghostty`, `tmux-iterm2`, `herdr-ghostty`, `herdr-kitty`, and `apple-terminal`.

For each column, run these two passes:

```sh
# Pass 1: Variant A.
BBR_M32_VARIANT=inline \
  BBR_M32_PROBE_LOG="$TMPDIR/m32-<column>-a.log" tools/m32/fixture_review.sh

# Pass 2: Variant B, situations R1, R4, R7, R8, and R9 only.
BBR_M32_VARIANT=preview \
  BBR_M32_PROBE_LOG="$TMPDIR/m32-<column>-b.log" tools/m32/fixture_review.sh
```

After each pass, run `summarize` on its log:

```sh
python3 tools/m32/summarize.py --terminal <column> "$TMPDIR/m32-<column>-a.log"
```

The prototype decodes no pixels, so the `BBR_M32_PNG_PATH` switch is gone.
The "Limits and expected states" section of the run guide lists the state of each image.
On kitty, I3 (JPEG) shows `unsupported`, and I7 (10-frame GIF) shows `too large`.

Add these switches for each column:

| Column | Where to run | Extra switches and steps |
| --- | --- | --- |
| Ghostty | A new Ghostty window. | None. |
| kitty | A new kitty window. | None. |
| WezTerm | A new WezTerm window. | None. Also run pass 2 with `BBR_M32_PROTOCOL=iterm2` to test OSC 1337. |
| iTerm2 | A new iTerm2 window. | None for the kitty path. Also run pass 2 with `BBR_M32_PROTOCOL=iterm2` to test OSC 1337. On iTerm2, I3 shows in the preview, and I7 shows `too large`. |
| tmux in Ghostty | See "tmux" below. | `BBR_M32_TMUX_IMAGES=1` |
| tmux in iTerm2 | See "tmux" below. | `BBR_M32_TMUX_IMAGES=1` |
| herdr in Ghostty | See "herdr" below. | None. |
| herdr in kitty | See "herdr" below. Use WezTerm or iTerm2 if kitty is not available, and add a column for it. | None. |
| Apple Terminal | A new Terminal window. | None. Expect the M23 text and no state. The probe log must show no acquisition line. |

Also run pass 1 once in Ghostty with `BBR_M32_PROTOCOL=none`.
Confirm that the cards show only the M23 text and that the log has no acquisition line.

#### tmux

Use a separate tmux server without your tmux configuration:

```sh
tmux -L m32 -f /dev/null new-session -s m32
```

Inside it, run the passes once with passthrough on and once with it off:

```sh
tmux -L m32 set -g allow-passthrough on
tmux -L m32 set -g allow-passthrough off
```

Use two panes side by side in the tmux window, with bbr in the right pane.
The prototype builds no Unicode placeholders, so mark the kitty placement cells of the tmux columns `not tested`: the rows `U=1`, scroll, resize, Overlay, and selected path.
Record whether the image leaks into the left pane.
bbr deletes only its own placements by id, from a random base id, so it never clears the images of the left pane.
Also run pass 1 without `BBR_M32_TMUX_IMAGES`, and confirm that bbr shows the M23 text.
Stop the server after the column with `tmux -L m32 kill-server`.

#### herdr

1. Start herdr in Ghostty, then in the second kitty-protocol terminal.
2. In a herdr pane, run `echo "$HERDR_ENV $TERM_PROGRAM"`, and record the output.
3. Record whether `terminal.kitty_graphics` is on in your herdr configuration. It is on by default.
4. Run the two passes.
5. Open a herdr popup over an image, then close it (R9).
6. Scroll and resize, and look for stale image copies (R7, R8).
7. Nested cases: run pass 1 in tmux inside a herdr pane, and in herdr inside a tmux session. Record what shows.

#### What to record for each column

- One screenshot of each situation, as the steps of this ticket say.
- The `summarize` output of each pass.
- The filled matrix column, with each cell that differs from ticket 02 marked.
- How readable each image is at 12 rows. If another value is clearly better, rerun R1 to R4 with `BBR_M32_MAX_ROWS=<value>`, and record the value.
- Any stale image copy, an image over a border, a rail, the Anchor Indicator, or the status, and any flicker.
- The startup delay. bbr waits up to 1 second for the kitty query reply.
- Whether an image returns after an External Edit (`Ctrl-e` in the Composer). The probe log has one `event=free` line with `reason=external_edit` for each sent image.
- The `event=proxy` line. It must say `result=direct`. With `result=invalid`, every remote image shows `failed`.

#### Screenshots

Use the macOS window capture from a second terminal:

```sh
EV=/Volumes/Work/t3-code/m32-reviewbody-image-rendering-investigation/.scratch/m32-reviewbody-image-rendering-investigation/evidence
screencapture -i -o -w "$EV/<column>-<situation>-<variant>.png"
```

Click the bbr window after the command starts.
Use `a` or `b` for the variant, for example `ghostty-R5-a-before.png`.
Another way is `Cmd-Shift-4`, then `Space`, then a click on the window.
Never store a screenshot of a real PullRequest.

#### External-load check with I13

Make a trusted local `https` server with `mkcert`:

```sh
brew install mkcert && mkcert -install
mkdir -p "$TMPDIR/m32-i13" && cd "$TMPDIR/m32-i13"
mkcert localhost
python3 /Volumes/Work/t3-code/m32-image-prototype/tools/m32/generate_images.py images
python3 - <<'PY'
import http.server, ssl, functools
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_request(self, code="-", size="-"):
        auth = "yes" if self.headers.get("Authorization") else "no"
        print(f"request status={code} authorization={auth}", flush=True)
server = http.server.HTTPServer(("localhost", 8443), functools.partial(Handler, directory="images"))
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("localhost.pem", "localhost-key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
```

1. Run pass 1 without `BBR_M32_ALLOW_EXTERNAL`. I13 must show `blocked`, and the server must print no line.
2. Run pass 1 with `BBR_M32_ALLOW_EXTERNAL=1`. I13 must show the image, and the server must print `authorization=no`.

If I13 shows `failed` with the key on, the Zig TLS check probably does not trust the `mkcert` root. Record it.
If the server does not reply in 20 seconds (`max_fetch_ms`), I13 shows `failed`, and the probe log has `status=timeout`.

Only the fixture Review lets I13 reach `localhost:8443`.
On a real PullRequest, `BBR_M32_ALLOW_EXTERNAL=1` loads only a public host name on port 443.
bbr blocks an IP literal, `localhost`, a name without a dot, and every other port.

#### Bitbucket check with I15

Only the human runs this check, because it uses the Credential.

1. Pick a real PullRequest with a pasted screenshot in a Comment.
2. Build the prototype with `zig build -Doptimize=ReleaseSafe`.
3. Start it on the PullRequest as you start bbr every day, with your normal Profile.
   Add `BBR_M32_PROBE_LOG="$TMPDIR/m32-i15.log"` before the command.
4. Run `summarize` on the log. Each network image prints one line for each hop.
   bbr sends the Credential only to `https://bitbucket.org/repo/<segment>/images/<segment>`.
   Every other Bitbucket URL, `api.bitbucket.org` included, shows `blocked` and sends no request.
   A hop line names the host, the host class, the status, and `credential_sent`.
   A host outside the known list shows as `other`.
5. Confirm that `credential_sent=true` appears only on `bitbucket_org` hops.
6. Confirm that the summary shows `event=proxy result=direct`.
7. Work through the checks C1 to C10 of ticket 01, and record each answer.
8. Open the same PullRequest after one hour and after one day. Record whether the image still loads.

Never put a proxy in front of bbr for this check, and never set `http_proxy` or `https_proxy`.
A proxy with a trusted TLS-intercepting root decrypts the `Authorization` header.
On Zig 0.16, a proxy that refuses one CONNECT gets the later requests in clear text.
The probe log already shows each host and `credential_sent`, so this check needs no proxy.
The brief names a logging proxy as one way to see each request host (brief.md line 29).
This ticket uses the other way that line names, the probe log, so do not use the proxy.

The research of ticket 01 predicts that a pasted image in a private Repository does not load with the Credential.
Then I15 shows `failed`, and the hop lines show the status and the sign-in host.
That result is evidence for ticket 05, not a prototype fault.

### Prototype findings not fixed

The M32 prototype fix run left two review findings open on purpose.

- M32P-16, the `postEvent` part. The review asked bbr to release the job and the slot when `postEvent` fails.
  `postEvent` fails only when its task is cancelled (vaxis `Loop.zig:112`, `queue.zig:42-47`).
  `app.zig` never cancels an image task. Quit waits for each image task (`app.zig:209`), and `max_fetch_ms` now bounds that wait.
  The human sees nothing from this path.
  Decision: no fix, because the path cannot happen.
  The External Edit part of M32P-16 is fixed in `8343b29`.
- M32P-9, the DNS part. A public name that resolves to a private address still loads with `BBR_M32_ALLOW_EXTERNAL=1`.
  std http resolves the name itself, so a check before the request can be bypassed.
  The human run uses public hosts only.
  Decision: record it for the production design.

M32P-15 has a fix in `da08e54`, but no test proves the absence of the race.
The build has no thread sanitizer step, and no single-threaded test can show the race.

The human run depends on these prototype fix commits, from `git log --oneline 5d50146..da08e54`:

- `4f11f32` m32: send PNG bytes to kitty and drop zigimg PNG decode (M32P-1)
- `a6c0dee` m32: reject JPEG and GIF on kitty instead of decoding (M32P-2)
- `f9b80a6` m32: limit images to one frame before transmit (M32P-3, M32P-13)
- `35afdb9` m32: cap image entries and retained bytes per Session (M32P-5, M32P-6)
- `c69aea2` http: refuse an https request on a plain proxy fallback (M32P-4)
- `6cf853e` http: follow redirects without leaking Authorization (X-2)
- `ba24a6e` bitbucket: follow next links only on the API origin (M32I-15, X-2)
- `0d032b7` m32: send the Credential only to bitbucket.org image paths (M32I-3)
- `4ff1d3a` m32: test userinfo, port, and encoded host rejection (M32P-8)
- `3081887` m32: prove the Epoch check drops stale image results (M32P-12)
- `a4dec6d` m32: allow only public names on port 443 as external images (M32P-9)
- `1fdd4e1` m32: log the image proxy setup and send nothing on a bad one (M32P-10)
- `5caf6c5` m32: fail a remote image after max_fetch_ms (M32P-11)
- `1ef02bf` m32: delete tmux placements by id from a random id base (M32P-14)
- `8343b29` m32: free sent image ids when External Edit returns (M32P-16)
- `da08e54` m32: write the cell size under the Runtime lock (M32P-15)

### Change log of the run notes

On 2026-11-02, the M32 prototype alignment run removed both proxy steps (M32I-10, M32P-7).
The I15 check now uses only the probe log, which records each host and `credential_sent`.
The C4 request in [bitbucket-comment-images.md](../research/bitbucket-comment-images.md) now reads the Credential from a `--netrc-file`.
So the token is not in the argv of `curl`.

On 2026-11-02, the same run aligned the notes and the run guide with the hardened prototype at `da08e54`.
The Variant A pass is one pass now, because the `BBR_M32_PNG_PATH` switch is gone.
The run guide lists the `m32.Limits` values and the expected state of each image.
It also names the Credential path rule, the external host rule, the `event=proxy` line, and `reason=external_edit`.
I14 shows `failed` on the card, and its acquisition line has `status=relative` (M32I-11).

On 2026-11-02, the same run replaced "Keep one pane" with the two-pane tmux wording (M32I-4).
One pane hides the pane leak that the brief wants the tmux test to find.

On 2026-11-02, the same run added "Prototype findings not fixed" with the M32P-16 and M32P-9 decisions and the fix commits.

On 2026-12-16, the merge run added the [operator script](../evidence/operator-script.md).
It is the short path through this ticket, and it lists the terminals that this Mac had.

On 2026-12-19, the I15 runs ended. The status stays `ready-for-human`.
Two criteria are open: the screenshots, and the checklist items that no run settled.
The operator can run the open checks, or decide in ticket 05 that the evidence is enough and close this ticket.

On 2026-12-19, the operator closed this ticket on the current evidence. No fixture screenshots are stored. The checklist items C2, C3, C5, C6, C7, and C10 stay `not settled`. The herdr run used only Ghostty, and the expiry check is not applicable.
