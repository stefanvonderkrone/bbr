# Unify the bbr api and TUI terminal text filters

Status: needs-triage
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

## Questions for triage

1. BEL rule: should only OSC end at BEL (the TUI rule, and the ECMA-48 and xterm behavior), or every string as in hunk? The recommendation is: only OSC.
2. Cap: should both filters cap a string sequence at 4096 bytes? hunk has no cap.
3. Decided 2026-12-13: keep the per-Line filter in a diff, as in hunk. A sequence that crosses a Line break shows its payload as text, and no control byte reaches the terminal.
4. Decided 2026-12-13: one rule function in `src/terminal_text.zig` in the core module serves both `bbr api` and the TUI.

## Acceptance criteria

- [ ] One rule function decides what is hidden, and both `bbr api` and the TUI call it.
- [ ] Each input in this ticket has a test in both paths.
- [ ] The differential check against hunk runs again and records every intended difference.
- [ ] The guard entries `control-bytes-line-filter`, `control-bytes-redaction-placeholder`, and `control-bytes-indented-block` still catch their mutations.
