# M32 operator script for tickets 03, 04, and 05

This script is the short path through tickets 03, 04, and 05.
The [run guide](run-guide.md) and [ticket 04](../issues/04-run-the-prototype-in-each-target-terminal.md) hold the details.
Only a human runs these steps, because agents must not start bbr.

On 2026-12-16, this Mac had Ghostty, Apple Terminal, tmux 3.7, herdr, and `mkcert`.
It had no kitty, WezTerm, or iTerm2.
Mark each column of a missing terminal `not available`, or install the terminal first.

## Step 0: Prepare (once)

In any terminal:

```sh
cd /Volumes/Work/t3-code/m32-image-prototype   # the Worktree exists. If not: git worktree add /Volumes/Work/t3-code/m32-image-prototype m32-image-prototype
git log -1 --format='%h %s'                     # expect: 8dec106 m32: write placeholder diacritics only on the first cell of a row
/Applications/Ghostty.app/Contents/MacOS/ghostty --version
tmux -V
herdr --version
EV=/Volumes/Work/t3-code/m32-reviewbody-image-rendering-investigation/.scratch/m32-reviewbody-image-rendering-investigation/evidence
```

Record each output under `## Completion` in ticket 04.

## Step 1: Close ticket 03 (Ghostty, about 5 minutes)

Open a new Ghostty window and run:

```sh
cd /Volumes/Work/t3-code/m32-image-prototype
BBR_M32_VARIANT=inline  BBR_M32_PROBE_LOG="$TMPDIR/m32-ghostty-a.log" tools/m32/fixture_review.sh
```

1. Look at the Comment on `src/m32/first.zig` line 3 (R1). Check that the I1 image shows inside the card.
2. Quit with `q`.

```sh
BBR_M32_VARIANT=preview BBR_M32_PROBE_LOG="$TMPDIR/m32-ghostty-b.log" tools/m32/fixture_review.sh
```

3. Move to the R1 card and press `P`. Check that I1 shows in the image preview. Close it with `Esc`. Quit with `q`.
4. Run `python3 tools/m32/summarize.py --terminal ghostty "$TMPDIR/m32-ghostty-a.log"`.
5. Paste the output under `## Completion` in ticket 03, tick the open criterion, and set ticket 03 to `resolved`.

If no image shows, stop. Record what shows and the `detect` line of the summary in ticket 03.

## Step 2: Run each column (ticket 04)

For each column below, run pass A and pass B in a new window of the named terminal.
Replace `<col>` with the slug.

```sh
cd /Volumes/Work/t3-code/m32-image-prototype
BBR_M32_VARIANT=inline  BBR_M32_PROBE_LOG="$TMPDIR/m32-<col>-a.log" tools/m32/fixture_review.sh   # pass A: R1 to R12 and line 70
BBR_M32_VARIANT=preview BBR_M32_PROBE_LOG="$TMPDIR/m32-<col>-b.log" tools/m32/fixture_review.sh   # pass B: R1, R4, R7, R8, R9
python3 tools/m32/summarize.py --terminal <col> "$TMPDIR/m32-<col>-a.log"
python3 tools/m32/summarize.py --terminal <col> "$TMPDIR/m32-<col>-b.log"
```

Take each screenshot from a second terminal with `screencapture -i -o -w "$EV/<col>-<situation>-<a|b>.png"`, then click the bbr window.
For R5, R7, R8, R9, and R11, take one `-before` and one `-after` file.

| Column | Terminal | Extra steps |
| --- | --- | --- |
| `ghostty` | Ghostty | Also run pass A with `BBR_M32_PROTOCOL=none`. Expect only the M23 text and no acquisition line. |
| `apple-terminal` | Terminal.app | Expect only the M23 text and no acquisition line. |
| `tmux-ghostty` | Ghostty, inside `tmux -L m32 -f /dev/null new-session -s m32` | Split the window side by side (`Ctrl-b %`). Run bbr in the right pane with `BBR_M32_TMUX_IMAGES=1`. Run once after `tmux -L m32 set -g allow-passthrough on` and once after `... off`. Also run pass A without `BBR_M32_TMUX_IMAGES`. Mark the cells `U=1`, scroll, resize, Overlay, and selected path `not tested`. Record whether the image leaks into the left pane. End with `tmux -L m32 kill-server`. |
| `herdr-ghostty` | herdr inside Ghostty | First run `echo "$HERDR_ENV $TERM_PROGRAM"` in a herdr pane and record it. Record whether `terminal.kitty_graphics` is on. Open a herdr popup over an image and close it (R9). Scroll and resize (R7, R8). |
| `kitty`, `wezterm`, `iterm2`, `tmux-iterm2`, `herdr-kitty` | not installed | Write `not available` in the column, or install the terminal and follow ticket 04. |

For each column, write in ticket 04:

- the summaries of pass A and pass B,
- the filled matrix column in `research/terminal-image-protocols.md`, with each cell that differs from ticket 02 marked,
- how readable each image is at 12 rows. If another value is clearly better, rerun R1 to R4 with `BBR_M32_MAX_ROWS=<value>` and record it,
- each stale image copy, each image over a border, a rail, the Anchor Indicator, or the status, and any flicker,
- the startup delay,
- whether images return after an External Edit (`r`, then `Ctrl-e` in the Composer),
- the `event=proxy` line. It must say `result=direct`.

## Step 2b: Placeholder runs (ticket 04)

The prototype at `82e9ca0` draws kitty Unicode placeholders.
`BBR_M32_PLACEMENT=placeholder` is the default in tmux. `BBR_M32_PLACEMENT=direct` brings back the old path.
Each run writes its own log. Then run `python3 tools/m32/summarize.py --terminal <col> <log>`.
The `detect` line and each `one placement` line must say `placement=placeholder`.

**tmux in Ghostty, passthrough on.** In a new Ghostty window:

```sh
tmux -L m32 -f /dev/null new-session -s m32
```

In tmux, press `Ctrl-b %` to split side by side. Stay in the right pane and run:

```sh
tmux -L m32 set -g allow-passthrough on
cd /Volumes/Work/t3-code/m32-image-prototype
BBR_M32_TMUX_IMAGES=1 BBR_M32_PROBE_LOG="$TMPDIR/m32-tmux-ph-a.log" tools/m32/fixture_review.sh
BBR_M32_TMUX_IMAGES=1 BBR_M32_VARIANT=preview BBR_M32_PROBE_LOG="$TMPDIR/m32-tmux-ph-b.log" tools/m32/fixture_review.sh
```

Check and record:

1. Each image shows only in the right pane, inside its card.
2. Scroll with `Ctrl-e` and `Ctrl-y`. The image moves with the card and is cut at the pane top and bottom.
3. Collapse and expand R5 with `Enter`. A collapsed card shows only the rows above the footer.
4. Open `?` over an image and close it. The image hides and returns.
5. Resize the pane with `tmux -L m32 resize-pane -t m32:0.1 -L 10` from the left pane. The image keeps its rows and columns, and no stale copy stays.
6. Zoom with `Ctrl-b z`, then zoom back. Open a new tmux window with `Ctrl-b c`, go back with `Ctrl-b n`. The image returns.
7. Variant B: press `P` on R1. The preview shows I1 in the right pane only.

**Zoom check (check 6) and the A/B run.** Do this in a fresh Ghostty window and a fresh tmux server, because a freeze can lose the window.
Before the zoom, note the Ghostty process id with `pgrep -x ghostty` in another terminal (Terminal.app works).

1. Run pass A with the default (`BBR_M32_DIACRITICS=first`) and log `$TMPDIR/m32-tmux-ph-zoom-first.log`. Press `Ctrl-b z`, then `Ctrl-b z` again. Record whether the window stays responsive.
2. Only if step 1 passes: kill the server with `tmux -L m32 kill-server`, start a new one, and run pass A with `BBR_M32_DIACRITICS=all` and log `$TMPDIR/m32-tmux-ph-zoom-all.log`. Press `Ctrl-b z`.
3. If a window freezes, run these commands from Terminal.app before you close it, and keep the files out of the repository:

```sh
ps -M -p <ghostty-pid> | sort -k4 -nr | head -5
sample <ghostty-pid> 3 -file "$TMPDIR/ghostty-freeze.txt"
grep -n 'clearGrapheme\|io-reader' "$TMPDIR/ghostty-freeze.txt" | head
tmux -L m32 list-clients
```

A thread at about 100% CPU in `clearGrapheme` confirms the Ghostty grapheme hang.
If step 1 freezes too, the cause is not the grapheme count. Report the `sample` output.

**tmux in Ghostty, passthrough off.** Run `tmux -L m32 set -g allow-passthrough off`, then pass A with `BBR_M32_PROBE_LOG="$TMPDIR/m32-tmux-ph-off.log"`.
The terminal gets no image data. Record what the placeholder cells show. Then run `tmux -L m32 kill-server`.

**Plain Ghostty with placeholders.** In a new Ghostty window, without tmux:

```sh
cd /Volumes/Work/t3-code/m32-image-prototype
BBR_M32_PLACEMENT=placeholder BBR_M32_PROBE_LOG="$TMPDIR/m32-ghostty-ph-a.log" tools/m32/fixture_review.sh
BBR_M32_PLACEMENT=placeholder BBR_M32_VARIANT=preview BBR_M32_PROBE_LOG="$TMPDIR/m32-ghostty-ph-b.log" tools/m32/fixture_review.sh
```

Check the same items 1 to 4 and 7. Compare them with the direct path of step 1.

**herdr in Ghostty.** Start herdr in Ghostty. In a herdr pane, run `echo "$HERDR_ENV $TERM_PROGRAM"` and record the output. Then:

```sh
cd /Volumes/Work/t3-code/m32-image-prototype
BBR_M32_PLACEMENT=placeholder BBR_M32_PROBE_LOG="$TMPDIR/m32-herdr-ph-a.log" tools/m32/fixture_review.sh
BBR_M32_PLACEMENT=direct BBR_M32_PROBE_LOG="$TMPDIR/m32-herdr-direct-a.log" tools/m32/fixture_review.sh
```

For each run, open a herdr popup over an image and close it, scroll, and resize the herdr pane. Record any stale image copy.

Write each result into the `## Completion` table of ticket 04. Take the screenshots as in step 2, with the column slugs `tmux-ghostty-ph`, `ghostty-ph`, and `herdr-ghostty-ph`.

## Step 3: External-load check with I13 (ticket 04)

Terminal 1, the local server:

```sh
mkcert -install
mkdir -p "$TMPDIR/m32-i13" && cd "$TMPDIR/m32-i13" && mkcert localhost
python3 /Volumes/Work/t3-code/m32-image-prototype/tools/m32/generate_images.py images
```

Then start the Python server from the section "External-load check with I13" in ticket 04.

Terminal 2, Ghostty, from the prototype Worktree:

1. Run pass A without `BBR_M32_ALLOW_EXTERNAL`. I13 on line 70 must show `blocked`. Terminal 1 must print no line.
2. Run pass A with `BBR_M32_ALLOW_EXTERNAL=1`. I13 must show the image. Terminal 1 must print `authorization=no`.

Record both results. If I13 shows `failed` with the key on, record it as a TLS trust result.

## Step 4: Bitbucket check with I15 (ticket 04, uses your Credential)

1. Pick a PullRequest that has a pasted screenshot in a Comment.
2. In the prototype Worktree, run `zig build -Doptimize=ReleaseSafe`.
3. Start `zig-out/bin/bbr` on that PullRequest as every day, with `BBR_M32_PROBE_LOG="$TMPDIR/m32-i15.log"` before the command. Set no `http_proxy` or `https_proxy`.
4. Run `python3 tools/m32/summarize.py --terminal i15 "$TMPDIR/m32-i15.log"`.
5. Check that `credential_sent=true` shows only on `bitbucket_org` hops, and that the summary has `event=proxy result=direct`.
6. Answer C1 to C10 of `research/bitbucket-comment-images.md` in ticket 04.
7. Open the same PullRequest after one hour and after one day. Record whether the image still loads.

Record only hosts, host classes, statuses, and `credential_sent`.
Never record a URL path, a query string, Comment text, a PullRequest id, or a screenshot of a real PullRequest.

Then tick the criteria in ticket 04 and set it to `resolved`.

## Step 5: Decide (ticket 05, about 30 minutes)

Read ticket 04 and the screenshots in `evidence/`. Then write `## Answer` in ticket 05 with these lines:

1. Decision: inline image, image preview, both, text fallback only, or no change. Give the reason from the evidence.
2. Per column: images or fallback text.
3. If inline: maximum rows, the upscale rule, and the aspect ratio rule.
4. Behavior at each Reply indentation and in a collapsed ReviewCard disclosure.
5. If the preview stays: its Action name and keys (the prototype uses `P`, then `Esc`, `q`, or `P`).
6. PNG path. The decode facts in ticket 05 show that the `zigimg` path can panic bbr, so the agent default is `f=100`.
7. Limits: bytes, dimensions, types, concurrency, and the memory budget. The prototype defaults are in the run guide.
8. Cache lifetime and when bbr frees a terminal image.
9. Fallback text for each state: `loading`, `blocked`, `failed`, `too large`, and `unsupported`.
10. Keep or change each item of "Choices this spec records" in the spec, with a reason.

Set ticket 05 to `resolved`, and set ticket 06 to `ready-for-agent` again if it changed.
An agent then writes ADR-0015 from ticket 06.
