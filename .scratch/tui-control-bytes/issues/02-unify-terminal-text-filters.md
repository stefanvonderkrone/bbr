# Unify the bbr api and TUI terminal text filters

Status: resolved
Blocked by: none

## Problem

bbr has two filters for terminal control bytes:

- `src/terminal_text.zig` filters the text output of `bbr api` (ticket `.scratch/pr-comment-loop/issues/07-text-output-control-bytes.md`). It follows the passes of hunk's `sanitizeTerminalText` in hunk's order. A differential check with 200,000 random strings found no difference from hunk, after the bidi controls were removed from hunk's result.
- `src/tui/terminal_text.zig` filters TUI text where it enters the model (ticket `01-hide-terminal-controls-in-tui-text.md`, ADR 0019). Its rules live in `hiddenLen`. It caps a string sequence at 4096 bytes.

The two filters show different text for the same input. On 2026-12-12 the operator decided to unify them after both pull requests merged.

## Known differences

| Input | `bbr api` | TUI |
| --- | --- | --- |
| A C1 DCS, SOS, PM, or APC string that ends at BEL | The string ends at BEL, as in hunk | The string ends only at ST. Only OSC ends at BEL. |
| A 7-bit OSC inside a C1 SOS string | The 7-bit OSC goes first, so the rest of the SOS shows (`oneend`), as in hunk | One pass |
| A C1 code point inside a string, `"a\x1b]0;x\xc2\x85y\x07b"` | Follows hunk | Ends the string early and shows `a]0;xyb`. The DCS form `"a\x1bPx\xc2\x85y\x1b\\b"` does the same. |
| A string sequence longer than 4096 bytes | No cap | Capped |

## Inputs from review

These inputs come from the CodeRabbit rounds of pull requests 77 and 78. No control byte reaches the terminal for any of them. Only payload text shows.

- The inputs in the table above.
- An OSC that crosses a diff Line break, `\x1b]0;title\npayload\x07suffix`, shows `]0;title` and `payloadsuffix`. The diff parser splits Lines before the filter runs. hunk also filters each fragment of its static pager alone.
- Block-level Markdown reads the filtered text. Before ADR 0019 a sequence at a line start could change how the line parsed. Check that no such case is left.

## Decisions

1. Decided 2026-12-13: only OSC ends at BEL, in 7-bit and C1 form. DCS, SOS, PM, and APC end only at ST. This is hunk's 7-bit rule applied to both forms, and the xterm behavior. hunk lets the C1 forms end at BEL, so bbr differs from hunk there.
2. Decided 2026-12-13: both filters cap a string sequence at 4096 bytes. A longer or unterminated string loses only its introducer. The cap keeps the cost linear: without it, each unterminated introducer scans to the end of the text, as hunk's `[\s\S]*?` does, so many of them cost quadratic time. A real string longer than 4096 bytes, such as an OSC 52 payload, then shows its payload as text.
3. Decided 2026-12-13: keep the per-Line filter in a diff, as in hunk. A sequence that crosses a Line break shows its payload as text, and no control byte reaches the terminal.
4. Decided 2026-12-13: one rule function in `src/terminal_text.zig` in the core module serves both `bbr api` and the TUI.

## Acceptance criteria

- [x] One rule function decides what is hidden, and both `bbr api` and the TUI call it.
- [x] Each input in this ticket has a test in both paths.
- [x] The differential check against hunk runs again. The only differences are the bidi controls, the C1 strings that end at BEL, and strings longer than 4096 bytes.
- [x] A test with 1 MiB of unterminated introducers finishes in linear time in both paths.
- [x] The guard entries `control-bytes-line-filter`, `control-bytes-redaction-placeholder`, and `control-bytes-indented-block` still catch their mutations.

## Completion

`Filter` in `src/terminal_text.zig` is the one rule. It runs the passes of hunk's `sanitizeTerminalText` in hunk's order, and each pass reads the output of the pass before it. It returns each code point that it shows, with its source offset and length. A byte outside valid UTF-8 comes back without a code point, and each path decides how to show it.

- `bbr api`: `writeLine`, `writeBlock`, `writeFirstLine`, and `writeJoinedLines` print the code points of `Filter`. They delete a byte outside valid UTF-8, as before.
- TUI: `src/tui/terminal_text.zig` reads `Filter` through `Runs`, which joins the shown code points into runs of source bytes. `sanitize`, `width`, and `Canvas.print` read only `Runs`. `hiddenLen` and its byte rules are gone. ADR 0019 now names `Filter`.
- `isPlain` moved to the core module. The TUI uses it as the fast-path check, and a test checks it against `Filter` for every string of one or two bytes, for every 3-byte string with a lead byte from 0xE0 to 0xEF, and for 4-byte strings of a set of edge bytes. The `bbr api` writers do not use it.

### Behavior changes

- `bbr api`: a C1 DCS, SOS, PM, or APC string no longer ends at BEL. A string longer than 4096 bytes loses only its introducer.
- TUI: a C1 code point and another introducer inside a string are payload, as in hunk. So `"a\x1b]0;x\xc2\x85y\x07b"` and `"a\x1bPx\xc2\x85y\x1b\\b"` show `ab`, and `"a\x1b]0;x\x1b]0;y\x07b"` shows `ab`.
- TUI: the cap now counts the whole sequence, from the introducer to the end of the terminator, in source bytes. On `main` it counted 4096 bytes after the introducer.
- TUI: a stray byte from 0x80 to 0x9F is a byte outside valid UTF-8, not a C1 control. `sanitize` shows U+FFFD for it, as for every other such byte. So `"\x9b31m"` shows `\u{fffd}31m`, and a cut scalar `"\xf0\x9f\x98"` shows three U+FFFD. No raw byte reaches the terminal.
- TUI: `Canvas.print` paints U+FFFD for a byte outside valid UTF-8. On `main` it handed the raw byte to vaxis.
- TUI: `Canvas.print` reports overflow only when visible text does not fit, as vaxis does. A Hidden Run past the window edge no longer sets it. No caller reads the flag.

### Linear time

Each pass keeps its last terminator scan for each kind of string: OSC, which BEL also ends, and the other strings. Every introducer before the found terminator shares it, and when a scan finds none, no later introducer of that pass finds one. So the scans of one pass do not overlap. A lookahead that fails drops the scans it made, so a later pass can repeat each scan once. Without the cache, each unterminated introducer scans to the end of the text, as hunk's lazy match does.

Decision 2 says that the cap keeps the cost linear. In the code the cap changes only what shows. A scan reads to the first terminator or to the end of the text, and the cache bounds the cost.

The tests count the code points that the decoder reads, in the thread-local `terminal_text.decoded`. The tests `terminal text: the filter reads 1 MiB of unterminated introducers in linear time` and `terminal text: sanitize and width read 1 MiB of unterminated introducers in linear time` fill 1 MiB with 18 cases, such as `ESC ]`, `U+009D`, `U+009B U+0090`, and `ESC ] U+009D U+009B ESC P`. In four cases, each string passes the cap and all strings share one terminator at the end. Each run must read at most 16 code points per byte. The measured ratio of code points to bytes did not change from 64 KiB to 1 MiB, and the highest was 10.42 per byte, for `U+009B U+0090 U+009D ESC P ESC ] ESC [`.

### Tests

Each input in this ticket has a test in both paths:

| Input | `bbr api` | TUI |
| --- | --- | --- |
| A C1 string that ends at BEL | `rule_cases` in `bbr api blocks show what the rule cases show` | `rule_cases` in `sanitize, width, and print show what the rule cases show` |
| A 7-bit OSC inside a C1 SOS string | `rule_cases` | `rule_cases`, and the Markdown test |
| A C1 code point inside a string | `rule_cases` | `rule_cases`, and the Markdown test |
| A string longer than 4096 bytes | `rule_cases` | `rule_cases` |
| An OSC across a diff Line break | `rule_cases`: a block deletes the whole sequence | `a diff filters each Line alone, so an OSC across a Line break shows its payload` in `session.zig`, and `rule_cases` for a body |
| Block-level Markdown | `rule_cases`: the filtered text keeps each line start | `a control sequence at a line start leaves block-level Markdown as without it` in `review_body.zig` |

`rule_cases` in `src/terminal_text.zig` is one table that both paths read. It holds no byte outside valid UTF-8, where the paths differ. All new test names start with `terminal text:`, so `zig build test-terminal-text` runs them.

Proof that the tests fail before the change: the TUI inputs and the `bbr api` inputs ran on `main` (`ed820105`). 4 of 23 TUI inputs failed: the two C1 code points inside a string, the OSC inside an OSC, and the string of 4097 bytes, which `main` hid whole. 5 of 14 `bbr api` inputs failed: the four C1 strings that end at BEL and the string longer than 4096 bytes. The other inputs already gave the decided result on `main` in that path.

### Differential check against hunk

The check of ticket 07 ran again with a new generator. It builds 200,000 random strings from the alphabet of ticket 07. One string in 200 also holds runs of 5,000 `x`, so some strings pass the cap. It compares `writeBlock` and `writeLine` with hunk's `sanitizeTerminalText` and `sanitizeTerminalLine`, after it deletes the bidi controls from hunk's result. It also compares with a copy of hunk's passes in which only `0x9D` of the C1 strings ends at BEL.

| Seed | Outputs | Same as hunk | C1 string at BEL | Longer than 4096 | Other |
| --- | --- | --- | --- | --- | --- |
| 777 | 400,000 | 349,695 | 50,221 | 84 | 0 |
| 12345 | 400,000 | 349,270 | 50,730 | 0 | 0 |

A difference counts as "C1 string at BEL" when the output equals the copy with the BEL rule. It counts as "longer than 4096" when the input holds a run of 4,097 `x` and the filter with no cap equals that copy. With no cap, the filter equalled the copy with the BEL rule for every output. Together with the bidi controls, these are the only differences.

Two mutations showed that the check sees a change: when C1 OSC did not end at BEL, 17,566 outputs had no explanation. When the cache skipped its position check, the filter did not stop.

### Guard mutations

`tools/check_guard_mutations.py` has three new entries. `control-bytes-line-filter` moved to the new `writeLine`.

- `control-bytes-string-cap`: the cap compares with `maxInt(usize)`.
- `control-bytes-bel-ends-only-osc`: C1 DCS, SOS, PM, and APC end at BEL.
- `control-bytes-terminator-cache`: the cache never gives a found terminator again, so strings that share one terminator cost quadratic time.

`python3 tools/check_guard_mutations.py --only ID --jobs 1` reports `caught` for all six `control-bytes-*` entries.

### Performance

A throwaway benchmark painted 1000 rows of 160 columns through `Canvas.print`, three ASCII Segments per row. It also sanitized three 32 KiB texts: ASCII with LF, a Markdown body with LF, and the same body with CR LF. It ran ReleaseFast on an Apple M5 Pro and reported the median of 31 samples. The table shows three interleaved runs per side.

| Benchmark | `main` (µs) | branch (µs) |
| --- | --- | --- |
| Paint, ASCII, 1000 rows | 1470, 1478, 1523 | 1452, 1462, 1455 |
| `sanitize`, 32 KiB ASCII | 1.0, 1.0, 1.0 | 1.0, 1.0, 1.0 |
| `sanitize`, 32 KiB body, LF | 1.0, 1.0, 1.0 | 1.0, 1.0, 1.0 |
| `sanitize`, 32 KiB body, CR LF | 67.3, 73.6, 73.1 | 51.5, 53.5, 52.1 |

Plain text takes the `isPlain` vector scan on both sides, so paint and plain `sanitize` show no measurable difference. The 1.0 µs for 32 KiB is the vector scan alone. The CR LF body leaves the fast path. A first version that sent each byte through the four passes took about 242 µs. `Filter.takePlain` now hands on each run of printable ASCII, TAB, and LF at once. Between two calls no pass holds a partial sequence, so this is safe.

### Checks

- `zig build test` passes.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py` passes.

### Review

OCR round 1 found no control byte that reaches the terminal. These findings were fixed:

- The linear-time tests did not cover strings that share one far terminator. Four cases and the guard `control-bytes-terminator-cache` cover them now.
- A failed lookahead can repeat a scan, so the budget of 8 code points per byte had little margin. Two more patterns run, and the budget is 16.
- No test compared `isPlain` with `Filter` on arbitrary input. A new test does.
- Doc comments in `src/api/output.zig`, ADR 0019, and this ticket named old types or claimed too much.

Declined: a scan that finds no terminator reads to the end of the text, while `main` stopped after 4096 bytes. The cost stays linear in the text, and only the short strings that Canvas paints raw see it. A bounded scan needs a resumable frontier in each cache.

OCR round 2 found no defect in the code. Two test and doc gaps were fixed:

- The Markdown test now holds a 7-bit OSC inside a C1 SOS string, as the Tests table says.
- A new test compares `Filter.next` with the passes alone, and `takePlain` with `next` byte by byte, on 20,000 random strings. ADR 0019 now says what the tests of the fast paths check.

OCR round 3 found no defect in the code. The `isPlain` test did not reach the 3-byte bidi controls other than U+202E and U+2069. It now checks every 3-byte string with a lead byte from 0xE0 to 0xEF. The Linear time section now says that the cache, not the cap, bounds the cost. Declined: `sanitize` and `Runs.init` both run `isPlain` on text that is not plain. The second scan is linear and off the plain path.

### CodeRabbit on PR 80

- Paint of a long line: `Runs.next` decoded the whole visible run before `Canvas.print` checked the column edge, so a paint of CR and 300,000 `界` read 300,001 code points on each frame. `main` stopped at the edge. `Canvas.print` now asks `Runs` for 256 bytes at a time and holds the last grapheme of each chunk, so a grapheme that crosses a chunk edge stays whole. A Segment of up to 4096 bytes still takes the `isPlain` fast path, because a first version without it painted 1000 ASCII rows in about 2046 µs against 1470 µs on `main`. A longer Segment skips the scan of the whole text. The test `print decodes a long line only up to the column edge` allows 1024 code points for a row of 80 columns. A seeded test checks that chunked paint equals vaxis paint of the visible text, with marks, joiners, flags, and long lines across chunk edges.
- A mark after a byte outside valid UTF-8: `"\xff\u{0301}b"` paints `\u{fffd}` and `b` directly, while `sanitize` gives `\u{fffd}\u{0301}b`. Declined. A cell holds a slice of the painted text, and `Canvas` has no memory for the cluster U+FFFD U+0301, which is not in the source. The columns and `width` agree, and only the mark goes. A Hidden Run splits a grapheme on `Canvas` the same way, as on `main`. The test `print gives an invalid byte before a mark the columns of sanitize` pins this.
- Paint after this fix, three interleaved runs per side, median of 31 samples. The load of the machine was higher than for the table above, so both sides are slower there.

  | Benchmark | `main` (µs) | branch (µs) |
  | --- | --- | --- |
  | Paint, ASCII, 1000 rows | 1935, 2065, 1935 | 1944, 1936, 1954 |
  | Paint, SGR then ASCII, 1000 rows | 1989, 1979, 1979 | 1987, 2009, 2004 |
  | `sanitize`, 32 KiB body, CR LF | 67.0, 66.9, 73.3 | 56.5, 56.5, 56.5 |

- Shared fixtures: done. `rule_cases` replaced the TUI table and three `bbr api` tables.
