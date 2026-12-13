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

`src/tui/terminal_text.zig` owns a Hidden Run: the byte run at a position that the TUI never shows. Paint (`Canvas.print`, `Canvas.printSegment`) and measurement (`terminal_text.width`, `Canvas.textWidth`, and the `terminal_cell_metrics` adapter) skip the same Hidden Runs. So Buffer wrap, cursor columns, search cells, and paint agree.

- Paint functions in `render.zig`, `app.zig`, and `view_paint.zig` take a `terminal_text.Canvas`, not a `vaxis.Window`. A Canvas paints text only through its filtered `print` and `printSegment`. A raw vaxis print needs `canvas.window`, an explicit unwrap that a reviewer sees. The app wraps `vx.window()` once per frame. `Canvas.writeCell` still writes any cell. Its callers pass fixed glyphs or cells that they read back.
- `terminal_text.Options` has no wrap field. Every TUI text paints one row, so a `.word` or `.grapheme` wrap cannot write a control cell.
- Each Segment is read alone. The diff Line painter and the Review Search source Preview move each syntax span and match edge to the end of a Hidden Run with `Boundaries.snap`, so a Segment never cuts a run. Buffer Search and ReviewCard search and syntax cells move a match edge the same way. The Preview's horizontal scroll skips a Hidden Run without counting it.
- Text that holds no hidden code point keeps the single vaxis measurement call. See Performance.
- An unterminated sequence hides only its introducer, like hunk. A string sequence ends its search at the next introducer or after 4096 bytes, so a Line of introducers costs linear time.
- A raw `0x9c` byte does not end a string sequence, because valid UTF-8 uses it as a continuation byte. Only `ESC \` and the UTF-8 C1 ST do.
- An OSC 8 destination that is invalid UTF-8 or holds a Hidden Run gets no hyperlink.

The filter is display-only. Diff Line text, Comment bodies, Draft bodies, Comment anchors, and Review Search byte offsets keep every byte.

A type enforces the filter, not a line check. A free measurement call such as `vaxis.gwidth.gwidth` is still possible. It cannot write a byte to the terminal, and the render tests catch a column that it moves.

## Performance

`Canvas.print` walks graphemes like `vaxis.Window.print` and checks only the first byte of each grapheme, so plain text pays no extra scan. Measurement keeps the single vaxis call for text without a hidden code point. The check looks for the C1 and bidi code points, not their lead bytes, so curly quotes, dashes, and other UTF-8 stay on that path. The cell metrics adapter checks the first byte before it calls the Hidden Run parser, and it inlines the grapheme iterator as `main` did.

Medians of interleaved runs, ReleaseFast, Apple M5 Pro. Each run reports the median of its samples. Checksums match between `main` and this branch.

| Benchmark | main (µs) | branch (µs) | Change |
| --- | --- | --- | --- |
| cell_width_ascii_1m | 21.5 | 21.4 | -0.6% |
| visual_rows_terminal_wide_50000 | 836.2 | 844.8 | +1.0% |
| visual_rows_terminal_narrow_50000 | 1760.4 | 1794.3 | +1.9% |
| visual_rows_terminal_side_by_side_50000 | 1825.2 | 1796.9 | -1.6% |
| visual_rows_terminal_unicode_50000 | 72328.2 | 72722.8 | +0.5% |
| frame_paint_1000_rows | 1837.4 | 1842.6 | +0.3% |
| bench-buffer-search `painting`, 200 frames per sample | 5088.9 | 5013.6 | -1.5% |
| bench-buffer-search `input_body_painting`, 200 frames | 15462.6 | 15072.2 | -2.5% |
| bench-buffer-search `input_many_input_body_painting`, 200 frames | 14715.0 | 14402.6 | -2.1% |
| text_paint_ascii_1000_rows | 934.5 | 713.3 | -23.7% |
| text_paint_unicode_1000_rows | 790.8 | 593.8 | -24.9% |
| text_paint_quotes_1000_rows | 731.5 | 557.7 | -23.8% |

The first six rows use `bbr-bench` as committed, with 5 rounds. The `bench-buffer-search` rows use `--final-evidence` with 4 rounds. Their paint callback was edited to draw 200 frames per sample, because one frame is too short to measure. The `text_paint_*` rows use the throwaway benchmark in `../text-paint-bench.md`, with 5 rounds.

Code layout moves these numbers. Adding the throwaway benchmark to the branch binary alone moved `visual_rows_terminal_wide_50000` by +17%, and `main.zig` and `frame.zig` were unchanged. A profile put that time in `frame.owner`. So read the `text_paint_*` gain as "no regression", not as a 24% speedup.

## Known limits

- Block-level Markdown, such as list markers, headings, and table pipes, still reads the bytes of a Hidden Run. A run at a line start can change how its line parses, and a `|` inside an OSC splits a table cell. A run between two emphasis delimiters, as in `*\x1b[0m*b*\x1b[0m*`, splits one delimiter run into two. No control byte reaches the terminal.
- In prose, Hidden Runs that stand alone as words between spaces stay separate Segments. A full row can then hold many zero-cell Segments, and Buffer Search costs the number of ranges times the number of Segments on that row. Code lines and runs inside one word do not have this cost.
- A collapsed ReviewCard and the Review Search Preview project the whole Comment body before they cut it to the shown rows. This was so before this branch, and this branch does not change it.
- U+200E, U+200F, and U+061C are not hidden. The operator rule names only the bidi embedding, override, and isolate controls.

## PR review fixes

- A Hidden Run at the end of a full row kept the row open at the end of its token, so a paragraph join could not take its LF. The row now closes at the token end. In code, a hidden tail reaches up to the line break, so the LF closes the row.
- `src/tui/hidden_run.zig` holds the Hidden Run parser without paint code. Inline Markdown parsing uses it, so a CSI `[` no longer opens a link label.
- Inline Markdown skips Hidden Runs in its main scan, in link labels, in inline code, and in bare URLs. It checks for a run only at a character start, so the 0x9b second byte of `Л` is not a C1 CSI. Emphasis flanking looks past a run to the visible neighbor.
- Inline Markdown checks for a run only at ESC, a C1 code point, or a bidi control. CR, FF, other C0 controls, and DEL stay plain bytes, so text without ESC, C1, or bidi controls parses exactly as on `main`. A test walks 2000 random inputs of such text with Markdown syntax, `Л`, CR LF, and invalid bytes, and finds no run.
- Link destinations keep a run whole, and a bare URL looks past a run to the visible byte before it.
- A space follows visible text only, so a row that holds only Hidden Runs takes no space. Such a row joins the row before it when it closes, once per row, so many hidden words after a hard break cost linear memory. A test bounds the allocated bytes. A paragraph join first closes such a row, so its LF has one owner. A hidden tail in a code line resets at the line break.
- A property test projects 600 random bodies at widths 1 to 8 with a fixed seed. The bodies mix prose and code, CSI, OSC with BEL and with ST, C1 CSI, and bidi runs, runs at word starts, inside words, at word ends, and in pairs, the letter `Л`, emphasis and inline code, TABs, and LFs. The test checks that the row count and the widest row equal those of the same text without the runs, that every hidden byte belongs to exactly one row, that a visible byte keeps its rows and gains no extra one, and that each prose LF belongs to exactly one row. A Markdown delimiter next to a run can join the run's row, and a code TAB wider than the row spans rows as on `main`.

- `addToken` kept trailing Hidden Runs on a full row by measuring the whole rest of the token after every unit. That cost quadratic time. It now scans only on a full row, stops at the first visible unit, and remembers a hidden tail once it finds one. Measurement calls for one 32 KiB fenced code line at width 40, counted with a test adapter:

  | Line | Before | After |
  | --- | --- | --- |
  | 32,768 visible bytes | 536,920,064 | 33,587 |
  | 40 visible bytes, then 32,768 hidden bytes | 538,231,644 | 65,577 |

  The test `ReviewCard projection measures a long code block in linear time` bounds the calls at 4 per byte for 4096-byte lines. It fails before the fix.
- Consecutive Hidden Runs in one token become one ReviewCard Segment. Before, each run was its own zero-cell Segment, so a full row could hold thousands of them, and each Buffer Search range walks every Segment of its row. The same test bounds the Segments per row.

- The diff painter's no-memory fallback finds TAB stops with `terminal_text.nextVisibleTab`, so a TAB inside an OSC payload no longer splits the run.
- Only OSC ends at BEL, in both the 7-bit and the C1 form. DCS, SOS, PM, and APC end only at ST. hunk lets the C1 forms end at BEL, and this branch does not follow it there.
- `CellMetrics.Measurement` has a `hidden` flag. ReviewCard projection keeps a hidden run at zero cells, so code TAB stops and wrap match the paint. Prose word splitting keeps a hidden run in one word.
- The External Edit PTY smoke check paints its two sentences on two rows, so a narrow terminal still shows the quit key.

## Acceptance criteria

- [x] No TUI surface writes a C0 control other than TAB or LF, DEL, a C1 control, an escape sequence, or a listed bidi control to the terminal.
- [x] Measurement and paint skip the same bytes.
- [x] Source text keeps every byte.
- [x] A test fails before the change and passes after it.
- [x] `zig build test` passes.
