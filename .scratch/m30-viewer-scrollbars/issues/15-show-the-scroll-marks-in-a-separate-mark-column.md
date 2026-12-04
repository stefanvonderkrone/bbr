# 15: Show the Scroll Marks in a separate mark column

Status: claimed
Claimed by: worktree m30-viewer-scrollbars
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

- [ ] At 80 × 24, `layouts.panes` gives `diff_body` 48 columns.
  It gives `mark_column` the rect at x 78, with width 1 and height 22.
  A test in `src/tui/layouts.zig` checks both rects.
- [ ] These existing tests change with the new Slot:
  - "the Panes touch with no gap and a 28-cell Sidebar" in `src/tui/layouts.zig` checks the new `diff_body` width and `mark_column`.
  - "View Pane geometry keeps the cells of the previous formulas" in `src/tui/frame.zig` adds the `mark_column` rect.
  - "M30 scrollbar the layout rects do not depend on the scroll numbers or the Scroll Marks" covers `mark_column`.
    Its `Scroll.marks` fixture goes away with `Scroll.marks`.
- [ ] A render test paints each mark kind in the column.
  It checks that the track shows only the border glyph and the thumb.
- [ ] A render test puts a mark beside a thumb cell.
  It checks the mark style in the column and the whole thumb in the track.
- [ ] A render test checks that a rule row without a mark runs through the column into the border.
- [ ] A `frame.hitTest` test maps each column cell to the track cell of the same row while a thumb shows.
  Without a thumb, the test maps each column cell to the DiffPane row.
- [ ] A Presentation test presses a column cell and drags. The scroll matches a press and a drag on the track cell beside it.
- [ ] `layouts.Scroll.marks` and `view.Scrollbar.marks` do not exist.
- [ ] The `comptime` Theme check names the base background for every Scroll Mark style.
- [ ] `docs/rules/tui-paint.md`, the Scroll Mark entry in `src/tui/GLOSSARY.md`, the M30 SPEC, and `TODO.md` describe the column. Each changed rule names its enforcing test.
- [ ] A live check runs on a large local Review at 30 and 80 rows.
  It shows the marks in the column beside the thumb.
- [ ] `zig build test`, `zig fmt --check src build.zig tests`, and `python3 tools/check_agent_docs.py` pass.

## Comments

### 2026-12-03 review fix

The review split each sentence over 20 words. The criteria now name the three existing tests that change.
