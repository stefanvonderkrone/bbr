# Hide terminal controls in TUI text

Status: resolved
Blocked by: none

## Problem

Text from a File or from Bitbucket can hold terminal control bytes. The TUI must not send them to the terminal. The rule, aligned with hunk's `sanitizeTerminalText`, keeps TAB and LF and hides the rest:

- C0 controls except TAB and LF, and DEL.
- C1 controls, in UTF-8 form and as stray bytes.
- Whole CSI, OSC, DCS, SOS, PM, and APC sequences, in 7-bit and C1 form.
- Bidi controls U+202A to U+202E and U+2066 to U+2069.

## Findings

Every TUI surface paints text through `vaxis.Window.print` with `.wrap = .none`. This includes diff Lines, File paths in the File Tree and in headers, ReviewCard bodies and authors, PullRequest titles and descriptions, branch names, Task text, Overlay rows, Review Search rows and Previews, status messages, and error text. vaxis measures each grapheme with `gwidth`.

- C0, DEL, and C1 controls measure 0 cells, so vaxis skips them. The byte does not reach the terminal. But only the introducer goes. The rest of the sequence stays visible, for example `CLR[2Jafter` and `OSC]0;pwnedafter`.
- Bidi controls are format characters with a neutral East Asian width, so vaxis measures them 1 cell and writes them raw. `bbr local` on a commit with a bidi control in a diff Line and in a File path wrote the bytes `e2 80 ae` three times to the PTY (File Tree, File header, diff Line). The `cell_metrics` adapter also gave them 1 cell, so the cell columns of the Line counted them.
- `vaxis.Window.print` with `.wrap = .word` writes a zero-width control cell raw, and vaxis then writes its grapheme to the terminal. Only a fixed PTY smoke message used `.word`.
- OSC 8 hyperlink destinations from Comment Markdown already rejected C0 and DEL. A C1 ST or a bidi control could still enter the OSC 8 sequence.

Evidence: a PTY capture of `bbr local main feat` with `script`, on a temporary repository whose diff holds `\x1b[2J`, `\x1b]0;pwned\x07`, `\u202e`, `\u009b31m`, DEL, and BEL, and whose File path holds `\u202e`. The capture held no ESC sequence from the File, three `\u202e` bytes, and the visible residue `[2Jafter` and `]0;pwnedafter`.

## Fix

Decision: filter first, like hunk. See ADR-0019.

`src/tui/terminal_text.zig` owns the filter. `sanitize` runs once on each text where the text enters the TUI model. Layout, Markdown, Search, and paint then read only visible text, so no layout code knows about control bytes.

- `hiddenLen` holds the rules. `sanitize`, `Canvas`, and `width` read the rules only through it. A follow-up that unifies the rules with `src/terminal_text.zig` (the `bbr api` filter) changes this one function.
- `sanitize` returns `Sanitized`: the raw text, the visible text, and a sparse offset map. It removes each Hidden Run and replaces each byte that is not valid UTF-8 with U+FFFD. Text with nothing to filter returns the raw slice and allocates nothing.
- The map has one piece for each run of copied bytes and for each U+FFFD. `toSource` and `toVisible` find a piece by binary search. A Hidden Run belongs to the visible byte after it, or to the end of the text. So the source range of a visible range `[a, b)` is `[toSource(a), toSource(b))`, and each LF has one owner. An offset inside a U+FFFD maps to its invalid byte.
- Comment and Draft bodies: `ReviewBody.parse` and `parseWithMentions` take `Sanitized`. Callers sanitize right before they parse. Every Block, Span, and row range is a visible offset. A ReviewCardRow keeps the `Sanitized` body. Paint, Search, and code highlighting read `body.visible`. A yank maps rows back to `body.raw`, so it copies the authored bytes as on `main`.
- Diff Lines: `Session.loadDiff` sanitizes each Line once. `Session.rawText` keeps the authored text of a changed Line for a suggestion seed, an Anchor snapshot, and a yank.
- File content: `file_enrichment.sanitizeBlob` sanitizes each line after the highlighter reads the authored bytes, and moves each highlight span to the visible columns of its line. A line is filtered alone, so a visible File line equals the visible diff Line, and one set of spans fits both. The Review Search source Preview reads the same visible content.
- Drafts, Comment bodies, and External Edit keep the raw text. Only the display filters.
- `Canvas` stays as the backstop. Paint code draws text only through its filtered `print` and `printSegment`. A test paints a diff Line with a syntax span, a Comment card, a Draft card, and the Review Search Preview, all with control bytes, and checks that Canvas skips no Hidden Run.

These short strings are painted as they are and rely on the Canvas backstop and `terminal_text.width`: File paths in the File Tree, the File headers, the Review Search list and headers, and the List Overlays, hunk headers, the PullRequest title and description, branch names, author names in ReviewCard Titles, Draft snapshot rows, Task text, status messages, and error text.

## Type enforcement and its gaps

- `ReviewBody.parse` takes `Sanitized`, so a body cannot reach Markdown and ReviewCard layout without the filter. Zig has no private fields, so code can still build a `Sanitized` value by hand. No production code does.
- A diff Line keeps the `[]const u8` type of the core model `bbr.diff.Line`. A new type there touches the parser, the intra-line diff, the anchor code, and many tests outside the TUI. One entry point, `Session.loadDiff`, covers it, and the test `a loaded Session holds only visible diff Line text and keeps the authored text` checks it. Code that builds a Session without `loadDiff`, as many tests do, gets raw Lines, and the Canvas backstop still filters their paint.
- File content keeps `[]const u8` too. `sanitizeBlob` in `enrichSide` is its one entry point.
- The Review Search Preview parses its body on each frame, as on `main`, so it also sanitizes on each frame. Plain text costs one scan and no allocation there.

## CR LF

CR is a C0 control, so the rules hide it. A CR LF body or File line has a visible text with LF only.

- Paint is the same as on `main`, because vaxis never painted CR.
- A CR LF body does not take the fast path. Its parse allocates the visible text and one map piece for each line.
- Search ranges and columns are visible offsets. A query cannot hold CR, so the matches are the same.
- A yank of a ReviewCard, a Selection, or a diff Line copies the authored bytes, CR included, as on `main`. A yank of a line that only the whole-file view adds copies the visible text without CR.
- A code block in a ReviewCard has no CR in its Segments. The cells are the same.

## Stop rule

From now on this PR fixes only control-byte leaks, crashes, plain-text regressions, and breaks of the map invariants. Every other finding is declined with a link to the follow-up that unifies the TUI filter rules with the `bbr api` filter.

## Performance

`sanitize` checks the whole text with one vector scan first. Plain text keeps the input slice, so parse and projection do the same work as on `main`.

A throwaway benchmark sanitizes, parses, and projects a 32 KiB Comment body at 80 columns. The body repeats a heading, a paragraph with emphasis, a link, and inline code, a fenced code block with a TAB, and a list. `main` parses the raw body. The branch sanitizes first. Each run reports the median of 15 samples. The table shows the median and range of 7 interleaved runs per side, ReleaseFast, Apple M5 Pro, load average about 4. The checksums of the rows match between `main` and the branch for plain text, and both sides allocate 8 times.

| Body | main (µs) | branch (µs) | Change |
| --- | --- | --- | --- |
| 32 KiB, LF | 1602 (1574 to 1636) | 1594 (1573 to 1629) | -0.5% |
| 32 KiB, CR LF | 1521 (1476 to 1630) | 1586 (1552 to 1600) | +4.3% |

The plain-text difference is inside the run-to-run range, so it is no measurable difference. Parse and projection limit both sides at about 20 MB/s. The vector scan reads 32 KiB in a few microseconds. That is an estimate from the scan rate, not a profile. The CR LF body pays for the visible copy and its map. Its rows differ from `main` only by the missing CR.

The earlier rows for Canvas paint and Buffer wrap still hold, because Canvas paint did not change. See the history below and `../text-paint-bench.md`.

## Tests

- `terminal_text.zig`: the rule table, `sanitize` cases with invalid UTF-8 and unterminated sequences, the identity map without allocation, the ownership of a Hidden Run, and a random test that checks that the map is monotonic, that `toSource` and `toVisible` agree, that each LF has one owner, and that the fast-path check agrees with the slow path.
- `render.zig`: the review paths test above, a path with a bidi control through the backstop, a TAB after a removed OSC with no frame scratch, the CodeRabbit inputs from rounds 1 to 6, and the 600-case seeded property test. The last two use one oracle: the rows, the Segment text, and the widest row of the sanitized text equal those of the same text without its Hidden Runs, and the rows map onto the raw text as they cover the plain text. A prose LF belongs to exactly one row.
- Cost: the projection of a 32 KiB code line measures each byte at most 4 times, also with 32 KiB of Hidden Runs, and a body of 4096 Hidden Run words or lines after a hard break allocates linear memory.
- Plain text: the visible text is the raw slice, and each row indexes the raw bytes. Every test from `main` passes, with expectations moved to visible offsets only where the input holds CR, VT, or FF.

## Follow-up: unify the filter rules

These inputs wait for the follow-up that unifies the TUI rules with `src/terminal_text.zig`. No control byte reaches the terminal for them.

- A C1 code point inside a string sequence ends the string early, so part of the payload shows. `"a\x1b]0;x\xc2\x85y\x07b"` shows `a]0;xyb`. The DCS form `"a\x1bPx\xc2\x85y\x1b\\b"` behaves the same way.

## Known limits

- U+200E, U+200F, and U+061C are not hidden. The operator rule names only the bidi embedding, override, and isolate controls.
- A collapsed ReviewCard and the Review Search Preview project the whole Comment body before they cut it to the shown rows. This was so before this branch.
- A string sequence that runs past an LF in a diff Line or a File line hides only its introducer, because each line is filtered alone. In a body, the whole sequence goes, LF included.
- File Read Receipts hash the authored Line text through `Session.raw_lines`, so a stored receipt for a CR LF File stays valid after the diff lines are filtered.
- A mention label must hold nothing the filter removes, because it reaches layout and Search without `sanitize`.
- Out of scope under the stop rule, from the redesign review: `resolveMentions` looks for `@{` in the raw body, so a control byte inside `@{` hides a mention from resolution. `sanitizeBlob` writes highlight spans through `@constCast`, which is safe for the current highlighters only. Filtered blobs keep the authored copy of each changed line in the arena, and the cache counts the visible size. The Review Search Preview sanitizes each frame, so a CR LF body allocates per frame. Paths and hunk headers on the Canvas backstop measure their sequences but paint them hidden.

## History

The first design kept each control sequence in the text as a Hidden Run of zero cells, and layout, Markdown, Search, and paint stepped over Hidden Runs. Six review rounds found edge cases in that code: rows split by a run, an LF with two owners, a run that opened a Markdown link, quadratic projection, and quadratic row joins. On 2026-12-13 the operator chose to filter first. The Hidden Run layout code, `hidden_run.zig`, `Measurement.hidden`, `Boundaries`, and `nextVisibleTab` are gone. Every input from those rounds stays as a regression case.

Earlier paint benchmarks, `main` against the Hidden Run branch, ReleaseFast, 5 rounds: `cell_width_ascii_1m` -0.6%, `visual_rows_terminal_wide_50000` +1.0%, `frame_paint_1000_rows` +0.3%, and `text_paint_ascii_1000_rows` -23.7%. Code layout moved these numbers, so read them as no regression.

## Acceptance criteria

- [x] No TUI surface writes a C0 control other than TAB or LF, DEL, a C1 control, an escape sequence, or a listed bidi control to the terminal.
- [x] Layout, Markdown, and Search read only visible text.
- [x] Source text keeps every byte.
- [x] Plain text takes the fast path and lays out as on `main`.
- [x] `zig build test` passes.
