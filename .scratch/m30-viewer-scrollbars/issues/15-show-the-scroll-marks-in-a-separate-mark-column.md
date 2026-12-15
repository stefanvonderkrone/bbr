# 15: Show the Scroll Marks in a separate mark column

Status: resolved
Blocked by: 08
Spec: [M30 spec](../SPEC.md)
Source: [ticket 08, decision](08-decide-on-a-separate-mark-column.md#decision)

## Problem

The DiffPane Scroll Marks sit in the scroll bar track in the right border.
A Scroll Mark on a thumb cell takes the thumb style.
So the user cannot easily read the thumb and the mark kind together.
A File header mark `━` in the border also crowds the border on a PullRequest with many Files.
In ticket 08, the user selected a separate mark column.
The column costs one DiffPane content column.

## Current code

- `layouts.panes` in `src/tui/layouts.zig` declares the DiffPane as a horizontal flow of two Slots.
  The Slots are `version_marker`, one cell wide, and `diff_body`.
  The scroll bar sits in the right border through `bar(params.diff_scroll, .border, diff_stroke)`.
- `layouts.Scroll.marks` carries the Scroll Marks. `layouts.bar` copies them into `view.Scrollbar.marks`.
- `drawReview` in `src/tui/render.zig` solves `layouts.panes` to get the height of the `diff` track.
  It then calls `scroll_marks.project` with `frame.row_marks` and the Buffer Search hits, and it puts the result in `diff_scroll.marks`.
- `drawScrollbar` in `src/tui/view_paint.zig` paints each track cell.
  A thumb cell with a mark gets the mark glyph in the thumb style.
  A cell off the thumb with a mark gets the mark glyph in `Theme.scrollMarkStyle`.
- `Theme.scrollMarkStyle` in `src/tui/theme.zig` gives every mark the `pane_border` background.
  The `comptime` block after `theme.value` checks that background.
- `frame.paneRects` in `src/tui/frame.zig` gives `diff_content` from the `diff_body` Slot and `diff_track` from the `diff` track.
  Presentation reads `diff_content.width` for the wrap width and the card width.
- `frame.hitTest` maps a `diff_track` cell to `.scroll_bar` while the bar shows a thumb.
  It maps a `version_marker` cell to the DiffPane row, as a `diff_content` cell.
- `joinSectionRules` in `src/tui/render.zig` joins a File header row and a section row into the right border.
  `drawVersionMarkerColumn` copies the body cell of such a row, so the rule runs through the marker column.

## Proposal

### Where the column sits

- `layouts.PaneSlot` gets a new Slot, `mark_column`.
- The DiffPane flow becomes `version_marker`, `diff_body`, `mark_column`.
  `mark_column` is one cell wide.
  So the column is the last content column, directly left of the border track.
- The column has the same rows as the track and as `diff_body`. Track cell `n` is beside column cell `n`.
- `frame.PaneRects` gets `mark_column`, and `frame.paneRects` fills it from the solved tree.
- `diff_body` loses one column. Presentation reads `diff_content.width`, so the wrap width and the card width follow without other change.
- The tree always declares the column. No config key turns it off.
  So the rects do not depend on the Scroll Marks, and hit testing and paint use the same geometry.

### Which marks move

- All five `view.ScrollMark` kinds move to the column.
  The kinds are the Buffer Search hit, the Draft, the unresolved Thread, the resolved Thread, and the File header.
- The projection does not change.
  `drawReview` calls `scroll_marks.project` with the height of the column, which equals the track height.
- The priority does not change. A column cell shows its mark of the highest priority.
- A new painter in `src/tui/view_paint.zig` paints the column, such as `view_paint.drawMarkColumn`.
  The rule "only `view_paint.zig` paints scroll bars" covers it.
  `tools/check_box_glyphs.py` keeps `◆` and `━` out of `render.zig` and `app.zig`.
- A column cell with a mark shows the mark glyph in `Theme.scrollMarkStyle`.
- A File header row and a section row can have a column cell without a mark.
  That cell shows the body cell to its left.
  So a rule runs through the column to the border, as through the marker column.
  On every other row, the cell takes the background of the body cell to its left.
- A column cell with a mark on a rule row shows the mark. The rule then has a one-cell gap.

### What the track keeps

- The track keeps the border glyph and the thumb only. It shows no Scroll Mark.
- `layouts.Scroll.marks` and `view.Scrollbar.marks` then have no caller.
  Delete both, and delete the mark branch and its assertion in `drawScrollbar`.
- The rule "A Scroll Mark on a thumb cell keeps its glyph in the thumb style" goes away.
  Its test in `src/tui/view_paint.zig` goes away with it.
  That test is "M30 scrollbar a Scroll Mark under the thumb keeps its glyph in the thumb style".

### The thumb

- The thumb does not change. `view.thumb` gives its cells, and the track paints it.
- A column cell beside a thumb cell keeps its own mark style.
  So the user sees the thumb and the mark kind in the same row.

### Theme

- A column cell is DiffPane content, so its background is the Theme base background, not the `pane_border` background.
- `Theme.scrollMarkStyle` changes its background to the base background.
- The `comptime` check after `theme.value` changes from the `pane_border` background to the base background.
  The foreground checks stay. Every kind except the File header differs from both Pane border foregrounds.
- Check the File header mark against the base background in every built-in Theme.
  If `pane_border.fg` is too weak there, pick another foreground and add it to the check.

### Narrow widths

- The column is one cell at every width where the DiffPane has content.
- The flow must give `version_marker` and `mark_column` their cell before `diff_body`.
  So `diff_body` loses its cells first at a narrow width.
- Check the `view` flow at widths 1, 40, and 80.
  Use the test "every layout places each of its Slots" in `src/tui/layouts.zig`.
  At a DiffPane content width below 3, `diff_body` can have no cell. That is the same limit as today, one column earlier.

### Mouse hit areas

- `frame.hitTest` maps a `mark_column` cell to `.scroll_bar = .{ .bar = .diff_pane, .cell = row - diff_track.y }` while the DiffPane bar shows a thumb.
  So a press on a mark starts a Scroll Drag, as a press on the track cell beside it.
  The press keeps the M30 press design. It does not open the item of the mark.
- Without a thumb, every row fits and the column shows no mark.
  Then a `mark_column` cell maps to the DiffPane row, as a `version_marker` cell does.
- The column is not a new `frame.ScrollBar` arm, because it has no thumb and no own numbers.
  `frame.scrollTarget` stays the only source of the numbers.
- The wheel over the column scrolls the DiffPane, as over the body.

## Acceptance criteria

- [x] At 80 × 24, `layouts.panes` gives `diff_body` 48 columns.
  It gives `mark_column` the rect at x 78, with width 1 and height 22.
  A test in `src/tui/layouts.zig` checks both rects.
- [x] These existing tests change with the new Slot:
  - "the Panes touch with no gap and a 28-cell Sidebar" in `src/tui/layouts.zig` checks the new `diff_body` width and `mark_column`.
  - "View Pane geometry keeps the cells of the previous formulas" in `src/tui/frame.zig` adds the `mark_column` rect.
  - "M30 scrollbar the layout rects do not depend on the scroll numbers or the Scroll Marks" covers `mark_column`.
    Its `Scroll.marks` fixture goes away with `Scroll.marks`.
- [x] A render test paints each mark kind in the column.
  It checks that the track shows only the border glyph and the thumb.
- [x] A render test puts a mark beside a thumb cell.
  It checks the mark style in the column and the whole thumb in the track.
- [x] A render test checks that a rule row without a mark runs through the column into the border.
- [x] A `frame.hitTest` test maps each column cell to the track cell of the same row while a thumb shows.
  Without a thumb, the test maps each column cell to the DiffPane row.
- [x] A Presentation test presses a column cell and drags. The scroll matches a press and a drag on the track cell beside it.
- [x] `layouts.Scroll.marks` and `view.Scrollbar.marks` do not exist.
- [x] The `comptime` Theme check names the base background for every Scroll Mark style.
- [x] `docs/rules/tui-paint.md`, the Scroll Mark entry in `src/tui/GLOSSARY.md`, the M30 SPEC, and `TODO.md` describe the column. Each changed rule names its enforcing test.
- [x] A live check runs on a large local Review at 30 and 80 rows.
  It shows the marks in the column beside the thumb.
- [x] `zig build test`, `zig fmt --check src build.zig tests`, and `python3 tools/check_agent_docs.py` pass.

## Completion

The Scroll Marks now show in a one-cell mark column directly left of the DiffPane border track.
The track shows only the border glyph and the thumb.

### Change summary

- `layouts.PaneSlot` has `mark_column`. The DiffPane flow is `version_marker`, `diff_body`, `mark_column`.
- `frame.PaneRects.mark_column` holds the column rect.
- `view_paint.drawMarkColumn` paints the marks only while the DiffPane bar shows a thumb.
- `layouts.Scroll.marks` and `view.Scrollbar.marks` are deleted. `drawScrollbar` paints only the thumb.
- `drawColumnBase` in `src/tui/render.zig` paints the cells of both side columns without a mark.
  A rule row copies the body cell beside it only when that cell holds the rule glyph `─`.
  Every other cell takes only the background of the body cell.
- `Theme.scrollMarkStyle` and `checkScrollMarks` use `context.bg`, the Theme base background.
- `frame.hitTest` maps a column cell to the DiffPane track cell of the same row while a thumb shows.
  Without a thumb, it maps the cell to the DiffPane row.
- The `tools/check_box_glyphs.py` message names `view_paint.drawMarkColumn` as the fix.
- The paint and state rules, the glossary, the README, the M30 spec, and `TODO.md` describe the column.

### Decisions that differ from the proposal

- Wheel. A column cell hits as a track cell, and `applyMouseWheel` ignored every track hit.
  So `applyMouseWheel` now scrolls the DiffPane for a `.diff_pane` hit inside the mark column.
  The wheel over a track still does nothing, as the README says.
- File header mark. Every built-in Theme gives `pane_border` the same background as `context`.
  The mark uses `pane_border.fg` without dim. So it shows at least the contrast of the border, and its foreground stays.
- `diff_body` lost one column. So four width-sensitive tests changed:
  - "M21 kernel File-header navigation matches row order at boundaries and inside wrapped Lines" in `src/tui/presentation.zig` uses 44 columns, not 43.
  - "M23 links search navigates reference uses across resize and disclosure as project behavior" in `src/tui/presentation.zig` uses 41 columns, not 40.
  - "ReviewCard wide grapheme keeps the DiffPane right border" in `src/tui/render.zig` uses 60 columns, not 59.
    Its border assertion reads the cell at `right - 2`, not `right - 1`. The mark column is between the card and the border.
  - "M20 hardening renders zero narrow ordinary and wide DiffPane geometry" in `src/tui/selected_version_hardening_test.zig` stops its column loop at `mark_column.x`, not at 80.
- The test "M30 scrollbar the layout rects do not depend on the scroll numbers or the Scroll Marks" has the new name "M30 scrollbar the layout rects do not depend on the scroll numbers".
- The test "M30 scrollbar a section rule join leaves a Scroll Mark alone" became "M30 scrollbar a rule row without a mark runs through the mark column into the border".
- In `src/tui/view_paint.zig`, a column test replaces the three track mark tests.
  Its name is "M30 scrollbar a Scroll Mark column paints each kind on the base background and keeps unmarked cells".

### Tests

The implementer wrote each test before its code and saw it fail.
The missing Slot and rects failed to compile.
The wheel, mark glyph, mark style, and Theme background tests failed their assertions.

- `src/tui/layouts.zig`: "the Panes touch with no gap and a 28-cell Sidebar", "M30 scrollbar the mark column takes one cell before the DiffPane body", and "every layout places each of its Slots".
- `src/tui/frame.zig`: "View Pane geometry keeps the cells of the previous formulas" and "M30 scrollbar a track without a thumb or under an Overlay has no scroll bar target".
- `src/tui/presentation.zig`: "M30 scrollbar a press and a drag on a mark column cell scroll as on the track cell beside it".
  "M30 scrollbar a press on an Outdated Scroll Mark shows its row and keeps the section closed" also presses the column cell.
- `src/tui/render.zig`: "M30 scrollbar the mark column paints each Scroll Mark kind and the track only the border and the thumb", "M30 scrollbar a mark beside a thumb cell keeps its style and the track keeps the whole thumb", and "M30 scrollbar a rule row without a mark runs through the mark column into the border".
- `src/tui/theme.zig`: "M30 scrollbar Scroll Marks use the DiffPane content base background instead of the Pane border background".

### Live check

- Binary `bbr 2026.12.4-0+gd3d3e5e66a8a`, tmux 3.7 with mouse input on, at 120 × 30 and 160 × 80.
- A local Review of a temporary Repository with 40 changed Files, through `bbr local main feature`.
  A private `HOME` and private XDG directories kept the operator state unchanged.
- At both sizes, the column showed `━` File marks and the track showed `│` with the `┃` thumb.
- After a Buffer Search, `◆` showed in bold accent on the base background, beside a `┃` thumb cell.
- A File header rule row without a mark joined the border as `┤`.
- A press and a drag on a column cell gave the same thumb row as on the track.

### Checks

- `zsh zt.sh` (`zig build test`): exit 0.
- `zig fmt --check src build.zig tests`: exit 0.
- `python3 tools/check_agent_docs.py`: exit 0.
- `python3 tools/check_doc_symbols.py .`: exit 0.
- `python3 tools/check_diagnostics.py`: exit 0.
- `python3 tools/check_task_spawns.py`: exit 0.

### Review

The runner reviewed the implementer diff against this ticket and the paint and state rules.
It renamed two test locals from `track` to `column`, because they hold the column rect.
Ticket 10 stays open, and its overlap note stays true. The press path did not change.

### Commits

- `ed97f3b2` scratch: claim ticket 15 for the mark column
- `e8f6aba9` tui: add the DiffPane mark column Slot
- `d3d3e5e6` tui: paint the Scroll Marks in the mark column
- `ffaf42b2` docs: describe the DiffPane mark column
- `ce788c78` tui: copy only the rule glyph into the mark column
- `a9b211ca` docs: align the M30 spec and rules with the mark column

## Comments

### 2026-12-03 review fix

The review split each sentence over 20 words. The criteria now name the three existing tests that change.

### 2026-12-04 OCR review fix

The OCR review found one medium defect and four low defects.

1. A File header row with a long path repeated a path character in the mark column.
   The column now copies only the rule glyph `─`. Every other cell is blank with the body background.
   The rule-row test adds a long path case. It failed before the fix with `h` in the column cell.
2. The state rule names the wheel test.
3. Two paint rule sentences of 22 words are split.
4. The Completion lists every test that the narrower DiffPane body changed.
5. The M30 spec sections describe the mark column, not the old track marks.
