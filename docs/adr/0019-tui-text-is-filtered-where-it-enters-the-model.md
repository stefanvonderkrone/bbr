# TUI text is filtered where it enters the model

Text from a File or from Bitbucket can hold terminal control bytes: escape sequences, C0 and C1 controls, and bidi controls. The TUI must not send them to the terminal. The first fix kept each control sequence in the text as a Hidden Run of zero cells. Layout, Markdown, Search, and paint each had to step over Hidden Runs. Six review rounds found new edge cases in that code: a run that splits a row, a run that owns an LF twice, a run that opens a Markdown link, a run that makes projection quadratic. Each case was a place where layout saw a byte that it must not count. hunk filters text with `sanitizeTerminalText` where the text enters its model, and its layout never sees a control byte. bbr does the same.

## Decision

- `terminal_text.sanitize` in `src/tui/terminal_text.zig` filters a text once, where it enters the TUI model. It removes each Hidden Run and replaces each byte that is not valid UTF-8 with U+FFFD. `Canvas` also paints U+FFFD for such a byte. It returns a `Sanitized` value: the raw text, the visible text, and a sparse offset map.
- `Filter` in `src/terminal_text.zig` holds the filter rules for the TUI and for `bbr api`. `sanitize`, `Canvas`, and `width` read the rules only through it. Two fast paths must agree with it: `isPlain` and `Filter.takePlain`. Tests check that text for which `isPlain` holds passes `Filter` unchanged, for every string of one or two bytes and every 3-byte string with a lead byte from 0xE0 to 0xEF, and that `next` with the fast path gives what the passes give, for random text. Ticket `.scratch/tui-control-bytes/issues/02-unify-terminal-text-filters.md` moved the rules there from `hiddenLen` on 2026-12-13.
- Text with nothing to filter returns the raw slice as the visible text and allocates nothing. Plain text costs one vector scan.
- The map has one piece for each run of copied bytes and for each U+FFFD. `toSource` and `toVisible` find a piece by binary search. A Hidden Run belongs to the visible byte after it, or to the end of the text. So the source range of a visible range `[a, b)` is `[toSource(a), toSource(b))`, adjacent ranges meet with no gap and no overlap, and each LF has one owner.
- `ReviewBody.parse` takes a `Sanitized` value, not a byte slice. Every Block, Span, and ReviewCard row range is a visible offset. A ReviewCardRow keeps the `Sanitized` body, so a yank maps rows back to the authored bytes.
- A Session sanitizes each diff Line when it loads the diff. `Session.rawText` keeps the authored text of a changed Line for a suggestion seed, an Anchor snapshot, and a yank.
- File Enrichment sanitizes File content line by line after the highlighter reads the authored bytes. Each highlight span moves to the visible columns of its line. A line is filtered alone, so a visible File line equals the visible diff Line, and the spans fit both.
- Drafts, Comment bodies, and External Edit keep the raw text. Only the display model filters.
- `Canvas` stays as a backstop. It paints and measures without Hidden Runs. Short strings, such as paths, titles, branch names, and status text, rely on it. A test counts the Hidden Runs that Canvas skips and checks that the review paths hand it none.

## Consequences

- review_card.zig and review_body.zig are the code of `main` plus the `Sanitized` input. Markdown never steps over a control byte.
- A ReviewCard projection of a text with Hidden Runs equals the projection of the same text without them, row for row. A seeded property test checks this for 600 bodies.
- CR is a C0 control, so a CR LF body has a visible text with LF only and does not take the fast path. Search ranges and columns are visible offsets. A yank copies the authored bytes, CR included, as on `main`.
- A visible File line from the whole-file view has no raw text. A yank of such a line copies the visible text.
- `ReviewBody.parse` takes the type, but code can still build a `Sanitized` value by hand, because Zig has no private fields. A diff Line keeps the `[]const u8` type of the core model. One entry point, `Session.loadDiff`, and a test cover it.
