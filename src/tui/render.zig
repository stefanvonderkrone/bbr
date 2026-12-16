//! Renderer — projects a `Buffer` onto vaxis Panes: a file Sidebar on the left
//! and the unified DiffPane on the right. Pure drawing; it mutates no state and
//! reads `Nav` for scroll/cursor. Diff lines get full-width neutral/green/red
//! bands (via `Theme`) so changes read as color across the pane.
//!
//! Cell text is *borrowed* by vaxis until the frame is rendered. Line body text
//! borrows the raw diff (long-lived); the only text we synthesize per frame is
//! dynamic labels, so `draw` takes a `scratch` allocator that must outlive the
//! render/read that follows (a per-frame arena, reset after render). Gutters use
//! stack formatting but write static digit glyphs into vaxis cells.

const std = @import("std");
const vaxis = @import("vaxis");
const terminal_text = @import("terminal_text.zig");
const Canvas = terminal_text.Canvas;
const bbr = @import("bbr");

const Theme = @import("theme.zig").Theme;
const Nav = @import("nav.zig").Nav;
const presentation = @import("presentation.zig");
const ReviewProjection = presentation.ReviewProjection;
const Buffer = buffer_mod.Buffer;
const Row = buffer_mod.Row;
const LineRow = buffer_mod.LineRow;
const LinePair = buffer_mod.LinePair;
const Section = buffer_mod.Section;
const FileStatus = bbr.diff.FileStatus;
const Thread = bbr.review.Thread;
const Draft = bbr.review.Draft;
const list_overlay_mod = @import("list_overlay.zig");
const ListOverlay = list_overlay_mod.ListOverlay;
const ThemeId = @import("theme_id.zig").ThemeId;
const keymap = @import("keymap.zig");
const buffer_mod = @import("buffer.zig");
const layouts = @import("layouts.zig");
const view_paint = @import("view_paint.zig");
const view_mod = @import("view.zig");
const help_mod = @import("help.zig");
const browser = @import("browser.zig");
const comment_overview = @import("comment_overview.zig");
const scroll_marks = @import("scroll_marks.zig");
const frame_mod = @import("frame.zig");

pub const sidebar_width: u16 = 28;

/// Draw one frame. `selected_file` indexes `diff.files` for sidebar highlight;
/// `threads` and `drafts` feed the per-file comment / pending-draft counts.
pub fn draw(
    scratch: std.mem.Allocator,
    win: Canvas,
    diff: bbr.diff.Diff,
    buf: Buffer,
    theme: Theme,
    nav: Nav,
    selected_file: usize,
    threads: []const Thread,
    drafts: []const Draft,
) void {
    const sb_w = @min(sidebar_width, win.width);
    // +1 leaves a one-column divider gutter between the panes.
    const pane_x = @min(sb_w + 1, win.width);
    drawProjected(scratch, win, diff, buf, theme, nav, selected_file, threads, drafts, .{
        .sidebar = .{ .x = 0, .y = 0, .width = sb_w, .height = win.height },
        .diff = .{ .x = pane_x, .y = 0, .width = win.width - pane_x, .height = win.height },
        .sidebar_content = .{ .x = 0, .y = 0, .width = sb_w, .height = win.height },
        .diff_content = .{ .x = pane_x, .y = 0, .width = win.width - pane_x, .height = win.height },
        .sidebar_track = .{},
        .diff_track = .{},
    });
}

fn drawProjected(
    scratch: std.mem.Allocator,
    win: Canvas,
    diff: bbr.diff.Diff,
    buf: Buffer,
    theme: Theme,
    nav: Nav,
    selected_file: usize,
    threads: []const Thread,
    drafts: []const Draft,
    panes: @import("frame.zig").PaneRects,
) void {
    win.clear();
    const sidebar = win.child(.{ .x_off = panes.sidebar.x, .y_off = panes.sidebar.y, .width = panes.sidebar.width, .height = panes.sidebar.height });
    const pane = win.child(.{ .x_off = panes.diff.x, .y_off = panes.diff.y, .width = panes.diff.width, .height = panes.diff.height });
    drawSidebar(scratch, sidebar, diff, theme, selected_file, threads, drafts);
    drawPane(scratch, pane, buf, theme, nav);
}

/// Render the immutable snapshot exposed by Presentation. The terminal adapter
/// selects only the sidebar focus; it cannot reach the owned mutable review.
pub fn drawReview(
    scratch: std.mem.Allocator,
    win: Canvas,
    review: ReviewProjection,
    theme: Theme,
    selected_file: usize,
) void {
    _ = selected_file;
    win.clear();
    const frame = review.frame;
    const panes = view_paint.paint(layouts.PaneSlot, layouts.panes, layouts.Panes{
        .sidebar_focused = frame.focus == .sidebar,
        .sidebar_scroll = paneScroll(frame, .sidebar),
        .diff_scroll = paneScroll(frame, .diff_pane),
    }, win, theme);
    const cursor = frame.navigation.cursor;
    const buffer_index = if (cursor < frame.visual_rows.len) frame.visual_rows[cursor].buffer_index else 0;
    const path = if (frame.buffer.fileIndexForRow(buffer_index)) |index|
        frame.buffer.rows[frame.buffer.fileHeaderRow(index).?].file_header.path
    else
        "Diff";
    drawDiffPaneTitle(scratch, win, frame, path, review.preferences.scope, theme);
    const sidebar = childRect(win, panes.get(.sidebar).content);
    const diff_pane = childRect(win, panes.get(.diff_body).content);
    var diff_theme = theme;
    diff_theme.section_rule = if (frame.focus == .diff) theme.pane_border_focused else theme.pane_border;
    drawFileTree(sidebar, review.frame.file_tree, .diff_pane, theme);
    drawVisualPane(scratch, diff_pane, review.frame.buffer, review.frame.visual_rows, diff_theme, review.frame.navigation);
    drawCodeHighlights(diff_pane, review.frame, theme);
    drawSearchRanges(diff_pane, review.frame, theme);
    drawVersionMarkerColumn(childRect(win, panes.get(.version_marker).content), diff_pane, review.frame.buffer, review.frame.visual_rows, review.frame.navigation, diff_theme);
    const column = panes.get(.mark_column).content;
    drawColumnBase(childRect(win, column), diff_pane, diff_pane.width -| 1, frame.visual_rows, frame.navigation);
    const scroll = frame_mod.scrollState(frame, .diff_pane).?;
    if (scroll.thumb() != null) {
        const hits = if (frame.buffer_search_ranges) frame.search_ranges else &.{};
        const marks = scroll_marks.project(scratch, column.height, scroll.total, frame.row_marks, hits) catch |err| switch (err) {
            error.OutOfMemory => &.{},
        };
        view_paint.drawMarkColumn(win, column, marks, theme);
    }
    joinSectionRules(win, panes.get(.diff).border, panes.get(.diff).content, review.frame.visual_rows, review.frame.navigation);
}

/// Render the Comment Overview in the Main Pane. view_paint.zig paints the
/// Panes, the Title, the rule, and the scroll bars. This paints only content.
pub fn drawCommentOverview(scratch: std.mem.Allocator, win: Canvas, review: ReviewProjection, theme: Theme) void {
    win.clear();
    const frame = review.frame;
    const overview = frame.overview;
    const title = std.fmt.allocPrint(scratch, "Comment Overview {d}/{d}", .{ overview.listing.matches, overview.listing.records }) catch |err| switch (err) {
        error.OutOfMemory => "Comment Overview",
    };
    const rects = view_paint.paint(layouts.OverviewPaneSlot, layouts.commentOverviewPanes, layouts.OverviewPanes{
        .sidebar_focused = frame.focus == .sidebar,
        .sidebar_scroll = paneScroll(frame, .sidebar),
        .title = title,
        .entries_scroll = paneScroll(frame, .comment_overview_entries),
    }, win, theme);
    drawFileTree(childRect(win, rects.get(.sidebar).content), frame.file_tree, .comment_overview, theme);
    drawOverviewFilter(scratch, childRect(win, rects.get(.filter).content), &overview, theme);
    drawOverviewEntries(scratch, childRect(win, rects.get(.entries).content), &overview, theme);
}

/// Give every cell of a whole frame on an RGB background the fixed
/// foreground of `theme`. A paint path composes a fixed band background
/// after it styles a part, so only the finished frame shows every pair.
pub fn resolveFrame(win: Canvas, theme: Theme) void {
    if (!theme.fixed_band_foregrounds) return;
    for (0..win.height) |row| for (0..win.width) |col| {
        var cell = win.readCell(@intCast(col), @intCast(row)) orelse continue;
        cell.style = theme.resolveStyle(cell.style);
        win.writeCell(@intCast(col), @intCast(row), cell);
    };
}

const OverviewPart = @import("theme.zig").OverviewPart;
const OverviewText = struct { text: []const u8, part: OverviewPart };

const OverviewChip = struct { text: []const u8, active: bool };

/// The File Tree Filter chip, then the toggle and order chips. Without a
/// File Tree Filter, the first chip is empty and takes no cells.
fn overviewChips(scratch: std.mem.Allocator, overview: *const comment_overview.Frame) [5]OverviewChip {
    const state = overview.state;
    const directory = if (state.file_tree_filter) |filter| filter == .directory else false;
    const filter: []const u8 = if (overview.filter_path.len == 0)
        ""
    else
        std.fmt.allocPrint(scratch, "in {s}{s}", .{ overview.filter_path, if (directory) "/" else "" }) catch |err| switch (err) {
            error.OutOfMemory => "in …",
        };
    return .{
        .{ .text = filter, .active = true },
        .{ .text = "u unresolved", .active = state.unresolved_only },
        .{ .text = "d drafts", .active = state.drafts_only },
        .{ .text = "a mine", .active = state.mine_only },
        .{ .text = switch (state.order) {
            .review => "o review order",
            .newest_first => "o newest first",
        }, .active = false },
    };
}

const overview_chip_gap: usize = 2;

/// The query on the left and the chips on the right. Chips that do not fit
/// drop from the end, as a repel without wrap shrinks its last children.
/// An open query that does not fit loses its start, so its end and the
/// cursor cell stay in view.
fn drawOverviewFilter(scratch: std.mem.Allocator, win: Canvas, overview: *const comment_overview.Frame, theme: Theme) void {
    if (win.height == 0) return;
    const metrics = overview.cell_metrics;
    var query = overview.state.query();
    const cursor: []const u8 = if (overview.query_input) "▏" else "";
    var texts = [_]OverviewText{
        .{ .text = "/", .part = .query },
        .{ .text = query, .part = .query },
        .{ .text = cursor, .part = .query },
        .{ .text = if (query.len == 0) "filter" else "", .part = .placeholder },
    };
    var query_width: usize = 0;
    for (texts) |text| query_width += metrics.width(text.text);
    if (overview.query_input) {
        while (query_width > win.width and query.len > 0) {
            const measured = metrics.next(query);
            query = query[measured.byte_len..];
            query_width -|= measured.cell_width;
        }
        texts[1].text = query;
    }

    const all_chips = overviewChips(scratch, overview);
    const chips = if (all_chips[0].text.len == 0) all_chips[1..] else all_chips[0..];
    var shown: usize = chips.len;
    var chips_width: usize = 0;
    while (true) : (shown -= 1) {
        chips_width = 0;
        for (chips[0..shown]) |chip| chips_width += metrics.width(chip.text) + overview_chip_gap;
        if (shown == 0 or query_width + chips_width <= win.width) break;
    }
    drawOverviewLine(win.child(.{ .width = @intCast(win.width - @min(chips_width, win.width)) }), 0, &texts, .comment, false, false, metrics, theme);
    var col: usize = win.width - @min(chips_width, win.width);
    for (chips[0..shown]) |chip| {
        col += overview_chip_gap;
        const style = theme.overviewStyle(if (chip.active) .chip_active else .chip, .comment);
        _ = win.printSegment(.{ .text = chip.text, .style = style }, .{ .col_offset = @intCast(col) });
        col += metrics.width(chip.text);
    }
}

fn drawOverviewEntries(scratch: std.mem.Allocator, win: Canvas, overview: *const comment_overview.Frame, theme: Theme) void {
    const metrics = overview.cell_metrics;
    const entries = overview.listing.entries;
    const message: ?[]const u8 = if (overview.records.len == 0)
        "No Comments or Drafts in this Review"
    else if (entries.len == 0)
        "No entry matches the filters"
    else
        null;
    if (message) |text| {
        if (win.height > 0) drawOverviewLine(win, 0, &.{.{ .text = text, .part = .message }}, .comment, false, false, metrics, theme);
        return;
    }
    var row: u16 = 0;
    while (row < win.height) : (row += 1) {
        const index = overview.state.scroll + row;
        if (index >= entries.len) break;
        const entry = entries[index];
        if (entry.record >= overview.records.len) continue;
        const record = overview.records[entry.record];
        const root = record.parent == null;
        const texts = [_]OverviewText{
            .{ .text = overview_indent[0 .. 2 * @min(record.depth, max_overview_depth)], .part = .excerpt },
            .{ .text = if (root and record.resolved) "✓ " else "", .part = .resolved },
            .{ .text = record.author, .part = .author },
            .{ .text = if (root) "  " else "", .part = .scope },
            .{ .text = if (root) overviewScopeLabel(scratch, record, metrics) else "", .part = .scope },
            .{ .text = "  ", .part = .excerpt },
            .{ .text = record.excerpt, .part = .excerpt },
        };
        drawOverviewLine(win, row, &texts, record.role, entry.context, overview.selected == index, metrics, theme);
    }
}

const max_overview_depth: usize = 8;
const overview_indent = " " ** (2 * max_overview_depth);
const max_overview_path_cells: usize = 40;

/// `Review`, the File path, or the path with its Lines, then the side and
/// the ScopeState.
fn overviewScopeLabel(scratch: std.mem.Allocator, record: comment_overview.Record, metrics: @import("cell_metrics.zig").CellMetrics) []const u8 {
    const state: []const u8 = if (record.scope_state) |scope_state| switch (scope_state) {
        .current => "",
        .moved => " (moved)",
        .outdated => " (outdated)",
    } else " (unavailable)";
    return switch (record.scope) {
        .review => std.fmt.allocPrint(scratch, "Review{s}", .{state}),
        .file => |file| std.fmt.allocPrint(scratch, "{s}{s}", .{ overviewPath(scratch, file.path, metrics), state }),
        .@"inline" => |anchor| blk: {
            const path = overviewPath(scratch, anchor.path, metrics);
            const side: []const u8 = if (anchor.to == null and anchor.from != null) " old" else "";
            const bottom = anchor.line() orelse 0;
            const top = anchor.top() orelse bottom;
            break :blk if (top == bottom)
                std.fmt.allocPrint(scratch, "{s}:L{d}{s}{s}", .{ path, bottom, side, state })
            else
                std.fmt.allocPrint(scratch, "{s}:L{d}-L{d}{s}{s}", .{ path, top, bottom, side, state });
        },
    } catch |err| switch (err) {
        error.OutOfMemory => "",
    };
}

/// A path longer than 40 cells loses its start, and `…` takes its first cell.
fn overviewPath(scratch: std.mem.Allocator, path: []const u8, metrics: @import("cell_metrics.zig").CellMetrics) []const u8 {
    var width = metrics.width(path);
    if (width <= max_overview_path_cells) return path;
    var rest = path;
    while (width > max_overview_path_cells - 1 and rest.len > 0) {
        const measured = metrics.next(rest);
        rest = rest[measured.byte_len..];
        width -|= measured.cell_width;
    }
    return std.fmt.allocPrint(scratch, "…{s}", .{rest}) catch |err| switch (err) {
        error.OutOfMemory => rest,
    };
}

/// Paint `texts` from the left of `row`. A row that does not fit stops one
/// cell early, and `…` takes the last cell. The selected entry paints the
/// cursor band across the row, and a context entry paints every part dim.
fn drawOverviewLine(win: Canvas, row: u16, texts: []const OverviewText, role: @import("review_card.zig").CardRole, context: bool, selected: bool, metrics: @import("cell_metrics.zig").CellMetrics, theme: Theme) void {
    if (win.width == 0) return;
    const bg = if (selected) theme.cursorBg(theme.context.bg) else theme.context.bg;
    fillRow(win, row, .{ .fg = theme.context.fg, .bg = bg });
    var total: usize = 0;
    for (texts) |text| total += metrics.width(text.text);
    const cut = total > win.width;
    const budget: usize = if (cut) win.width - 1 else win.width;
    var col: usize = 0;
    var last: vaxis.Style = .{ .fg = theme.context.fg, .bg = bg };
    for (texts) |text| {
        if (text.text.len == 0) continue;
        var style = theme.overviewStyle(if (context) .context else text.part, role);
        style.bg = bg;
        last = style;
        var len: usize = 0;
        var width: usize = 0;
        while (len < text.text.len) {
            const measured = metrics.next(text.text[len..]);
            if (col + width + measured.cell_width > budget) break;
            len += measured.byte_len;
            width += measured.cell_width;
        }
        if (len > 0) _ = win.printSegment(.{ .text = text.text[0..len], .style = style }, .{ .row_offset = row, .col_offset = @intCast(col) });
        col += width;
        if (len < text.text.len) break;
    }
    if (cut) win.writeCell(win.width - 1, row, .{ .char = .{ .grapheme = "…", .width = 1 }, .style = last });
}

fn paneScroll(frame: frame_mod.Projection, bar: frame_mod.ScrollBar) layouts.Scroll {
    const state = frame_mod.scrollState(frame, bar).?;
    return .{ .total = state.total, .offset = state.offset };
}

fn drawCodeHighlights(win: Canvas, frame: @import("frame.zig").Projection, theme: Theme) void {
    const first = @min(frame.navigation.scroll, frame.visual_rows.len);
    const last = @min(first +| win.height, frame.visual_rows.len);
    for (frame.visual_rows[first..last], first..) |visual, index| {
        const card = switch (frame.buffer.rows[visual.buffer_index]) {
            .comment, .draft => |value| value,
            else => continue,
        };
        if (card.part != .code_body and card.part != .suggestion_body) continue;
        for (frame.code_highlights) |view| {
            if (std.meta.eql(view.owner, card.owner) and view.block == card.block_ordinal and std.mem.eql(u8, view.body, card.body.visible)) {
                drawReviewCardSyntax(win, @intCast(index - first), card, view.spans, theme);
                break;
            }
        }
    }
}

fn drawReviewCardSyntax(win: Canvas, row: u16, card: buffer_mod.ReviewCardRow, spans: []const @import("code_highlighting.zig").SourceSpan, theme: Theme) void {
    drawReviewCardSyntaxAt(win, row, card, card.contentColumn(), spans, theme);
}

fn drawReviewCardSyntaxAt(win: Canvas, row: u16, card: buffer_mod.ReviewCardRow, start_column: usize, spans: []const @import("code_highlighting.zig").SourceSpan, theme: Theme) void {
    var col = start_column;
    for (card.segments) |segment| {
        if (segment.authored) for (spans) |span| {
            const start = @max(segment.source.start, span.source.start);
            const end = @min(segment.source.end, span.source.end);
            if (start >= end) continue;
            const fg = theme.captureColor(span.capture) orelse continue;
            const cells = mappedSegmentCells(segment, segment.source, start, end) orelse continue;
            const cell_start = col + cells.start;
            const width = cells.width;
            if (cell_start >= win.width) continue;
            for (cell_start..@min(cell_start +| width, win.width)) |column| {
                var cell = win.readCell(@intCast(column), row) orelse continue;
                cell.style.fg = fg;
                cell.style = theme.resolveStyle(cell.style);
                win.writeCell(@intCast(column), row, cell);
            }
        };
        col += vaxis.gwidth.gwidth(segment.text, .unicode);
    }
}

fn drawSearchRanges(win: Canvas, frame: @import("frame.zig").Projection, theme: Theme) void {
    var ranges = frame.search_ranges;
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (ranges[middle].visual_row < frame.navigation.scroll) low = middle + 1 else high = middle;
    }
    ranges = ranges[low..];
    for (ranges) |range| {
        const active = if (frame.buffer_search_ranges and range.occurrence_index != null) frame.buffer_search_active == range.occurrence_index else range.active;
        if (range.visual_row >= frame.navigation.scroll +| win.height) break;
        if (range.visual_row < frame.navigation.scroll) continue;
        const screen_row = range.visual_row - frame.navigation.scroll;
        if (screen_row >= win.height or range.visual_row >= frame.visual_rows.len) continue;
        const visual = frame.visual_rows[range.visual_row];
        const row = frame.buffer.rows[visual.buffer_index];
        switch (row) {
            .line, .line_pair => {
                const text = searchSourceText(row, visual, range.relation) orelse continue;
                const row_start = if (visual.halves) |halves| switch (range.relation) {
                    .old => if (halves.left) |half| half.source_start else continue,
                    .new => if (halves.right) |half| half.source_start else continue,
                    .neutral => visual.source_start,
                } else visual.source_start;
                if (range.source.start < row_start or range.source.end > text.len) continue;
                const base: usize = if (visual.halves != null) switch (range.relation) {
                    .old => side_gutter,
                    .new => win.width / 2 + 1 + side_gutter,
                    .neutral => gutter_cols,
                } else gutter_cols;
                const diff_text = @import("diff_text.zig");
                const column = if (visual.halves) |halves| switch (range.relation) {
                    .old => halves.left.?.tab_column,
                    .new => halves.right.?.tab_column,
                    .neutral => visual.tab_column,
                } else visual.tab_column;
                const before = diff_text.width(terminal_cell_metrics, text[row_start..range.source.start], column);
                const start = base + before;
                const width = diff_text.width(terminal_cell_metrics, text[range.source.start..range.source.end], column + before);
                const limit = if (visual.halves != null and range.relation == .old) win.width / 2 else win.width;
                paintSearchCells(win, @intCast(screen_row), start, @min(width, limit -| start), active, theme);
            },
            .comment => |card| drawReviewCardSearchRange(win, @intCast(screen_row), card, range, active, theme),
            .draft => |card| drawReviewCardSearchRange(win, @intCast(screen_row), card, range, active, theme),
            else => {},
        }
    }
}

fn searchSourceText(row: Row, visual: @import("frame.zig").VisualRow, relation: @import("search.zig").VersionRelation) ?[]const u8 {
    if (visual.halves) |halves| return switch (relation) {
        .old => if (halves.left) |half| half.line.text else null,
        .new => if (halves.right) |half| half.line.text else null,
        .neutral => null,
    };
    return switch (row) {
        .line => |line| line.line.text,
        else => null,
    };
}

fn drawReviewCardSearchRange(win: Canvas, row: u16, card: buffer_mod.ReviewCardRow, range: @import("frame.zig").ProjectedSourceRange, active: bool, theme: Theme) void {
    drawReviewCardSearchRangeAt(win, row, card, card.contentColumn(), range, active, theme);
}

fn drawReviewCardSearchRangeAt(win: Canvas, row: u16, card: buffer_mod.ReviewCardRow, column: usize, range: @import("frame.zig").ProjectedSourceRange, active: bool, theme: Theme) void {
    var col = column;
    for (card.segments) |segment| {
        const source = segment.definition_source orelse segment.source;
        const use_matches = range.source.start < segment.source.end and range.source.end > segment.source.start;
        const matched = if (segment.definition_source != null and use_matches) range.definition else if (segment.definition_source == null and range.definition == null) range.source else null;
        const start = if (matched) |value| @max(value.start, source.start) else 0;
        const end = if (matched) |value| @min(value.end, source.end) else 0;
        if (segment.authored and start < end) {
            if (mappedSegmentCells(segment, source, start, end)) |cells| paintSearchCells(win, row, col + cells.start, cells.width, active, theme);
        }
        col += vaxis.gwidth.gwidth(segment.text, .unicode);
    }
}

fn mappedSegmentCells(segment: @import("review_card.zig").Segment, source: @import("review_card.zig").SourceRange, start: usize, end: usize) ?struct { start: usize, width: usize } {
    const equal_length = !segment.atomic and source.end - source.start == segment.text.len;
    const lo = if (equal_length) start - source.start else 0;
    const hi = if (equal_length) end - source.start else segment.text.len;
    if (hi > segment.text.len) return null;
    return .{ .start = vaxis.gwidth.gwidth(segment.text[0..lo], .unicode), .width = vaxis.gwidth.gwidth(segment.text[lo..hi], .unicode) };
}

fn paintSearchCells(win: Canvas, row: u16, start: usize, width: usize, active: bool, theme: Theme) void {
    if (start >= win.width) return;
    const end = start + @min(width, win.width - start);
    for (start..end) |column| {
        const cell = win.readCell(@intCast(column), row) orelse continue;
        var style = cell.style;
        style.bg = if (active) theme.search_active else theme.search_match;
        style = theme.resolveStyle(style);
        win.writeCell(@intCast(column), row, .{ .char = cell.char, .style = style });
    }
}

/// The DiffPane title is a control strip: the path and Scope, then the
/// published Selected Version targets. It sits on the top border that
/// view_paint.zig paints.
fn drawDiffPaneTitle(scratch: std.mem.Allocator, win: Canvas, frame: @import("frame.zig").Projection, path: []const u8, scope: presentation.Scope, theme: Theme) void {
    const focused = frame.focus == .diff;
    const title_x = frame.panes.diff.x +| @min(frame.panes.diff.width, 2);
    const control_x = (if (frame.version_title_targets.old) |old| old.x else if (frame.version_title_targets.new) |new| new.x else frame.panes.diff.x +| frame.panes.diff.width -| 1) -| 1;
    const title_width = control_x -| title_x -| 1;
    if (title_width > 0) {
        const title = formatLabel(scratch, "{s} · {s}", .{ path, scopeLabel(scope) }, path);
        const style = if (focused) theme.pane_border_focused else theme.pane_border;
        view_paint.titleText(win, .{ .x = title_x, .y = frame.panes.diff.y, .width = title_width, .height = 1 }, title, style);
    }
    const buffer_index = if (frame.navigation.cursor < frame.visual_rows.len) frame.visual_rows[frame.navigation.cursor].buffer_index else 0;
    drawVersionTitleSegment(win, frame.version_title_targets.old, "h← OLD", frame.selected_version == .old, frame.buffer.hasFileVersion(buffer_index, .old), theme, focused);
    drawVersionTitleSegment(win, frame.version_title_targets.new, "NEW l→", frame.selected_version == .new, frame.buffer.hasFileVersion(buffer_index, .new), theme, focused);
    const old = frame.version_title_targets.old orelse frame.version_title_targets.new orelse return;
    const new = frame.version_title_targets.new orelse old;
    const x = @min(old.x, new.x);
    const end = @max(old.x + old.width, new.x + new.width);
    view_paint.titleGaps(win, .{ .x = x, .y = old.y, .width = end - x, .height = 1 }, if (focused) theme.pane_border_focused else theme.pane_border);
}

/// A frame paints even when the per-frame arena is exhausted, so a label it cannot format draws `fallback`.
fn formatLabel(scratch: std.mem.Allocator, comptime format: []const u8, args: anytype, fallback: []const u8) []const u8 {
    return std.fmt.allocPrint(scratch, format, args) catch |err| switch (err) {
        error.OutOfMemory => fallback,
    };
}

fn scopeLabel(scope: presentation.Scope) []const u8 {
    return switch (scope) {
        .changes => "Changes",
        .fetched => "Fetched",
        .whole => "WholeFile",
    };
}

fn drawVersionTitleSegment(win: Canvas, target: ?@import("frame.zig").Rect, text: []const u8, selected: bool, available: bool, theme: Theme, focused: bool) void {
    const rect = target orelse return;
    var style = if (focused) theme.pane_border_focused else theme.pane_border;
    if (!available) style = theme.gutter;
    if (selected) {
        style.fg = theme.accent;
        style.bold = true;
    }
    _ = childRect(win, rect).printSegment(.{ .text = text, .style = style }, .{});
}

fn joinSectionRules(win: Canvas, outer: @import("frame.zig").Rect, content: @import("frame.zig").Rect, visual_rows: []const @import("frame.zig").VisualRow, nav: Nav) void {
    if (outer.width == 0) return;
    var screen_row: u16 = 0;
    while (screen_row < content.height) : (screen_row += 1) {
        const index = nav.scroll + screen_row;
        if (index >= visual_rows.len) break;
        const joined = switch (visual_rows[index].kind) {
            .file_header, .section => true,
            else => false,
        };
        if (!joined) continue;
        const row = content.y + screen_row;
        view_paint.join(win, outer.x, row, .{ .right = true });
        if (outer.width > 1) view_paint.join(win, outer.x + outer.width - 1, row, .{ .left = true });
    }
}

fn childRect(win: Canvas, rect: @import("frame.zig").Rect) Canvas {
    return win.child(.{ .x_off = rect.x, .y_off = rect.y, .width = rect.width, .height = rect.height });
}

/// The active File belongs to the DiffPane. While the Comment Overview
/// shows, only the cursor on the File Tree Filter is selected.
fn drawFileTree(win: Canvas, tree: @import("file_tree.zig").Projection, main_pane: @import("frame.zig").MainPane, theme: Theme) void {
    var screen_row: u16 = 0;
    while (screen_row < win.height) : (screen_row += 1) {
        const index = tree.scroll + screen_row;
        if (index >= tree.entries.len) break;
        const entry = tree.entries[index];
        const active, const active_descendant = switch (main_pane) {
            .diff_pane => .{ entry.active, entry.active_descendant },
            .comment_overview => .{ false, false },
        };
        var style = if (active or index == tree.cursor) theme.sidebar_selected else theme.sidebar_item;
        // File Read State decides the weight, also on the cursor and active rows.
        style.bold = entry.unread;
        fillRow(win, screen_row, style);
        var col: u16 = @intCast(@min(entry.depth * 2, win.width));
        if (col < win.width) {
            const marker = if (active) "›" else if (active_descendant) "·" else " ";
            win.writeCell(col, screen_row, .{ .char = .{ .grapheme = marker, .width = 1 }, .style = style });
            col += 1;
        }
        if (entry.identity == .directory) {
            if (col < win.width) win.writeCell(col, screen_row, .{ .char = .{ .grapheme = if (entry.expanded) "▾" else "▸", .width = 1 }, .style = style });
            col +|= 1;
        } else if (entry.status) |status| {
            if (col < win.width) win.writeCell(col, screen_row, .{ .char = .{ .grapheme = statusChar(status), .width = 1 }, .style = .{ .fg = theme.statusColor(status), .bg = style.bg, .bold = style.bold } });
            col +|= 1;
        }
        col +|= 1;
        if (col < win.width) _ = win.printSegment(.{ .text = entry.label, .style = style }, .{ .row_offset = screen_row, .col_offset = col });
        const tally_width: u16 = @intCast(@min(entry.tally_width, win.width));
        if (tally_width > 0) _ = win.printSegment(.{ .text = entry.tally, .style = style }, .{ .row_offset = screen_row, .col_offset = win.width - tally_width });
    }
}

/// Single-char status label. Returns a static string so vaxis cells can borrow
/// it safely for the whole frame (a stack byte would dangle before render).
fn statusChar(status: FileStatus) []const u8 {
    return switch (status) {
        .added => "A",
        .modified => "M",
        .removed => "D",
        .renamed => "R",
    };
}

fn drawSidebar(scratch: std.mem.Allocator, win: Canvas, diff: bbr.diff.Diff, theme: Theme, selected_file: usize, threads: []const Thread, drafts: []const Draft) void {
    var row: u16 = 0;
    for (diff.files, 0..) |file, i| {
        if (row >= win.height) break;
        const selected = i == selected_file;
        const style = if (selected) theme.sidebar_selected else theme.sidebar_item;
        fillRow(win, row, style);

        // The status letter and file name are colored by change kind (green add,
        // yellow modify/rename, red remove) while keeping the row's background.
        const name_style: vaxis.Style = .{ .fg = theme.statusColor(file.status), .bg = style.bg, .bold = style.bold };

        // Prefix cells use static graphemes so nothing is borrowed from the stack.
        win.writeCell(0, row, .{ .char = .{ .grapheme = if (selected) ">" else " ", .width = 1 }, .style = style });
        win.writeCell(2, row, .{ .char = .{ .grapheme = statusChar(file.status), .width = 1 }, .style = name_style });
        var res = win.printSegment(.{ .text = file.displayPath(), .style = name_style }, .{ .row_offset = row, .col_offset = 4 });

        // Tallies trail the name, each hidden at zero: 🗨 published comments,
        // ✎ the reviewer's own pending drafts on this file.
        const comments = fileAnchoredCount(Thread, threads, file);
        if (comments > 0) {
            const s: vaxis.Style = .{ .fg = theme.comment.fg, .bg = style.bg };
            const t = formatLabel(scratch, " 🗨 {d}", .{comments}, " 🗨");
            res = win.printSegment(.{ .text = t, .style = s }, .{ .row_offset = row, .col_offset = res.col });
        }
        const draft_n = fileAnchoredCount(Draft, drafts, file);
        if (draft_n > 0) {
            const s: vaxis.Style = .{ .fg = theme.draft.fg, .bg = style.bg };
            const t = formatLabel(scratch, " ✎ {d}", .{draft_n}, " ✎");
            _ = win.printSegment(.{ .text = t, .style = s }, .{ .row_offset = row, .col_offset = res.col });
        }
        row += 1;
    }
}

/// How many `items` (comment `Thread`s or `Draft`s) are anchored to this file —
/// a sidebar tally. Matches an anchor against either side of the path so a
/// removed file (whose display name is its old path) still counts. `T` must
/// expose its anchor: a Thread via `root.anchor`, a Draft via `anchor`.
fn fileAnchoredCount(comptime T: type, items: []const T, file: bbr.diff.File) usize {
    var n: usize = 0;
    for (items) |*it| {
        const anc = (if (T == Thread) it.root.anchor else it.anchor) orelse continue;
        if (std.mem.eql(u8, anc.path, file.new_path) or std.mem.eql(u8, anc.path, file.displayPath())) n += 1;
    }
    return n;
}

fn drawPane(scratch: std.mem.Allocator, win: Canvas, buf: Buffer, theme: Theme, nav: Nav) void {
    drawProjectedRows(scratch, win, buf, theme, nav);
}

fn drawVisualPane(
    scratch: std.mem.Allocator,
    win: Canvas,
    buf: Buffer,
    visual_rows: []const @import("frame.zig").VisualRow,
    theme: Theme,
    nav: Nav,
) void {
    const sel = nav.selection() orelse .{ nav.cursor, nav.cursor };
    const path = if (nav.cursor < visual_rows.len) buf.activePath(scratch, visual_rows[nav.cursor].buffer_index) catch |err| switch (err) {
        error.OutOfMemory => buffer_mod.ActivePath{},
    } else buffer_mod.ActivePath{};
    const ancestry_theme = ancestryRowTheme(theme);
    var screen_row: u16 = 0;
    while (screen_row < win.height) : (screen_row += 1) {
        const index = nav.scroll + screen_row;
        if (index >= visual_rows.len) break;
        const visual_row = visual_rows[index];
        const row = buf.rows[visual_row.buffer_index];
        const selected = visual_row.kind != .status_placeholder and buf.hasFileVersion(visual_row.buffer_index, buf.selected_version) and visualRowSelected(visual_rows, sel, index, buf.selected_version);
        const row_theme = if (path.banded(buf, visual_row.buffer_index)) ancestry_theme else theme;
        drawVisualRow(scratch, win, screen_row, buf.layout, buf.selected_column, row, visual_row, row_theme, if (selected) buf.selected_version else null, .{ .path = path, .row = visual_row.buffer_index });
        if (path.indicator(visual_row.buffer_index)) |part| {
            var style = row_theme.reviewCardStyle(path.root().?.role, .body, .{});
            style.bg = (win.readCell(0, screen_row) orelse continue).style.bg;
            style = row_theme.resolveStyle(style);
            switch (part) {
                .top, .through => view_paint.anchorIndicator(win, screen_row, part == .top and !visual_row.continuation, style),
                .corner => view_paint.anchorCorner(win, screen_row, style),
            }
        }
    }
}

/// The row of a ReviewCard and the Active Path, which decide whether its
/// border, Title, and lines take the normal or the dim card border style.
const CardChrome = struct {
    path: buffer_mod.ActivePath = .{},
    row: usize = 0,
};

fn drawProjectedRows(scratch: std.mem.Allocator, win: Canvas, buf: Buffer, theme: Theme, nav: Nav) void {
    const rows = buf.rows;
    const sel = nav.selection();
    var screen_row: u16 = 0;
    while (screen_row < win.height) : (screen_row += 1) {
        const index = nav.scroll + screen_row;
        if (index >= rows.len) break;
        const row = rows[index];
        const selected = if (sel) |selection|
            row != .status_placeholder and index >= selection[0] and index <= selection[1]
        else
            false;
        const active = buf.hasFileVersion(index, buf.selected_version) and (selected or index == nav.cursor);
        if (row == .line_pair) {
            drawLinePair(scratch, win, screen_row, row.line_pair, theme, if (active) buf.selected_version else null);
            drawSelectedColumnEdge(win, screen_row, buf.selected_column, theme);
        } else {
            const eligible = row != .line or (if (buf.selected_version == .old) row.line.oldNo() != null else row.line.newNo() != null);
            const row_theme = if (active and eligible and row != .status_placeholder) cursorRowTheme(theme) else theme;
            drawRow(scratch, win, screen_row, buf.layout, buf.selected_column, row, row_theme, .{});
        }
    }
}

fn visualRowSelected(rows: []const @import("frame.zig").VisualRow, selection: [2]usize, index: usize, version: buffer_mod.SelectedVersion) bool {
    if (index >= rows.len) return false;
    const candidate = rows[index];
    if (candidate.owner != .line) return index >= selection[0] and index <= selection[1];
    const line = @import("frame.zig").selectedSource(candidate, version) orelse return false;
    var selected = selection[0];
    while (selected <= selection[1] and selected < rows.len) : (selected += 1) {
        if (@import("frame.zig").selectedSource(rows[selected], version) == line) return true;
    }
    return false;
}

fn drawVisualRow(scratch: std.mem.Allocator, win: Canvas, r: u16, layout: buffer_mod.Layout, selected_column: ?buffer_mod.SelectedColumn, row: Row, visual_row: @import("frame.zig").VisualRow, base_theme: Theme, highlighted_version: ?buffer_mod.SelectedVersion, chrome: CardChrome) void {
    if (layout == .side_by_side and visual_row.halves != null) {
        drawVisualLinePair(scratch, win, r, visual_row.halves.?, row.line_pair, base_theme, highlighted_version);
        drawSelectedColumnEdge(win, r, selected_column, base_theme);
        return;
    }
    if (row == .line_pair) {
        drawLinePair(scratch, win, r, row.line_pair, base_theme, highlighted_version);
        drawSelectedColumnEdge(win, r, selected_column, base_theme);
        return;
    }
    const theme = if (highlighted_version != null) cursorRowTheme(base_theme) else base_theme;
    if (row != .line or layout != .unified) {
        drawRow(scratch, win, r, layout, selected_column, row, theme, chrome);
        return;
    }
    const line_row = row.line;
    const style = theme.lineStyle(line_row.line.kind);
    fillRow(win, r, style);
    if (!visual_row.continuation) {
        drawUnifiedGutter(win, r, line_row.oldNo(), line_row.newNo(), gutterStyle(theme, style));
    }
    drawLineBodyText(
        scratch,
        win,
        r,
        gutter_cols,
        line_row.line,
        line_row.line.text[visual_row.source_start..visual_row.source_end],
        visual_row.tab_column,
        line_row.decoration,
        theme,
        style,
    );
}

fn cursorRowTheme(theme: Theme) Theme {
    return tintedRowTheme(theme, Theme.cursorBg);
}

fn ancestryRowTheme(theme: Theme) Theme {
    return tintedRowTheme(theme, Theme.ancestryBg);
}

fn tintedRowTheme(theme: Theme, comptime tint: fn (Theme, vaxis.Cell.Color) vaxis.Cell.Color) Theme {
    var result = theme;
    inline for (.{
        "context",               "added",       "removed",      "added_emphasis",  "removed_emphasis",
        "gutter",                "file_header", "hunk_header",  "fold",            "comment",
        "comment_reply",         "suggestion",  "draft",        "draft_reply",     "outcome_unknown",
        "outcome_unknown_reply", "section",     "section_rule", "card_border_dim",
    }) |field| {
        var style = @field(theme, field);
        style.bg = tint(theme, style.bg);
        @field(result, field) = theme.resolveStyle(style);
    }
    result.code_background = tint(theme, theme.code_background);
    return result;
}

/// The line numbers of a Diff Line: the muted gutter digits on the Line's
/// band, so an added or removed band starts at the left edge of its row.
fn gutterStyle(theme: Theme, band: vaxis.Style) vaxis.Style {
    var style = theme.gutter;
    style.bg = band.bg;
    return style;
}

/// Gutter is two 4-wide line-number columns; body text starts after it.
const gutter_cols: u16 = @intCast(@import("frame.zig").unified_gutter_cols);

fn drawRow(scratch: std.mem.Allocator, win: Canvas, r: u16, layout: buffer_mod.Layout, selected_column: ?buffer_mod.SelectedColumn, row: Row, theme: Theme, chrome: CardChrome) void {
    switch (row) {
        .file_header => |header| {
            if (selected_column) |selected| {
                drawSideFileHeader(scratch, win, r, header, selected, theme);
            } else {
                fillRuleRow(win, r, theme.section_rule);
                const text = formatLabel(scratch, "─ {s} {s} ", .{ statusChar(header.file.status), header.path }, header.path);
                _ = win.printSegment(.{ .text = text, .style = theme.file_header }, .{ .row_offset = r });
            }
        },
        .hunk_header => |hunk| {
            fillRow(win, r, theme.hunk_header);
            _ = win.printSegment(.{ .text = hunk.header, .style = theme.hunk_header }, .{ .row_offset = r, .col_offset = if (layout == .side_by_side) anchor_cols else 0 });
        },
        .status_placeholder => |value| drawStatusPlaceholder(scratch, win, r, layout, value, theme),
        .line => |lr| {
            const ln = lr.line;
            const style = theme.lineStyle(ln.kind);
            fillRow(win, r, style);

            drawUnifiedGutter(win, r, lr.oldNo(), lr.newNo(), gutterStyle(theme, style));
            drawLineBody(scratch, win, r, gutter_cols, lr, theme, style);
        },
        .line_pair => |pair| drawLinePair(scratch, win, r, pair, theme, null),
        .disclosure => |value| drawDisclosure(scratch, win, r, value, theme),
        .comment, .draft => |card| drawReviewCard(scratch, win, r, card, theme, chrome),
        .snapshot => |snapshot| drawSnapshot(win, r, snapshot, theme),
        .section => |sec| drawSection(scratch, win, r, sec, theme),
    }
    // A ReviewCard spans both columns, so the column edge stays off its rows.
    if (layout == .side_by_side and row != .comment and row != .draft) drawSelectedColumnEdge(win, r, selected_column, theme);
}

fn drawSideFileHeader(scratch: std.mem.Allocator, win: Canvas, row: u16, header: buffer_mod.FileHeader, selected: buffer_mod.SelectedColumn, theme: Theme) void {
    fillRuleRow(win, row, theme.section_rule);
    const half = win.width / 2;
    const right_x = half + 1;
    var old_style = theme.file_header;
    var new_style = theme.file_header;
    if (selected.version == .old) {
        old_style.fg = theme.accent;
        old_style.bold = true;
    } else {
        new_style.fg = theme.accent;
        new_style.bold = true;
    }
    const old = formatLabel(scratch, "OLD {s}", .{header.file.old_path}, "OLD");
    const new = formatLabel(scratch, "NEW {s}", .{header.file.new_path}, "NEW");
    if (half > 0) _ = win.child(.{ .x_off = anchor_cols, .y_off = row, .width = half - anchor_cols, .height = 1 }).printSegment(.{ .text = old, .style = theme.resolveStyle(old_style) }, .{});
    if (right_x < win.width) _ = win.child(.{ .x_off = right_x, .y_off = row, .width = win.width - right_x, .height = 1 }).printSegment(.{ .text = new, .style = theme.resolveStyle(new_style) }, .{});
}

/// The new version marker on the divider. The old version marker sits in the
/// Selected Version marker column, which `drawVersionMarkerColumn` paints.
fn drawSelectedColumnEdge(win: Canvas, row: u16, selected: ?buffer_mod.SelectedColumn, theme: Theme) void {
    const column = selected orelse return;
    if (column.version == .old) return;
    drawSelectedVersionMarker(win, win.width / 2, row, column, theme);
}

/// The Selected Version marker column between the DiffPane border and the
/// body. It continues the rule of a rule row and the background of every
/// other row. With the old version selected in SideBySide, it holds the old
/// version marker on each row outside a ReviewCard.
fn drawVersionMarkerColumn(marker: Canvas, body: Canvas, buf: Buffer, visual_rows: []const @import("frame.zig").VisualRow, nav: Nav, theme: Theme) void {
    if (marker.width == 0) return;
    drawColumnBase(marker, body, 0, visual_rows, nav);
    const old_column: ?buffer_mod.SelectedColumn = blk: {
        const column = buf.selected_column orelse break :blk null;
        break :blk if (buf.layout == .side_by_side and column.version == .old) column else null;
    };
    var screen_row: u16 = 0;
    while (screen_row < marker.height) : (screen_row += 1) {
        const index = nav.scroll + screen_row;
        if (index >= visual_rows.len) break;
        const visual_row = visual_rows[index];
        const row = buf.rows[visual_row.buffer_index];
        if (row == .comment or row == .draft) continue;
        if (old_column) |column| drawSelectedVersionMarker(marker, 0, screen_row, column, theme);
    }
}

fn drawColumnBase(column: Canvas, body: Canvas, body_col: u16, visual_rows: []const frame_mod.VisualRow, nav: Nav) void {
    if (column.width == 0) return;
    var screen_row: u16 = 0;
    while (screen_row < column.height) : (screen_row += 1) {
        const index = nav.scroll + screen_row;
        if (index >= visual_rows.len) break;
        const beside = body.readCell(body_col, screen_row) orelse continue;
        const rule = switch (visual_rows[index].kind) {
            .file_header, .section => std.mem.eql(u8, beside.char.grapheme, "─"),
            else => false,
        };
        column.writeCell(0, screen_row, if (rule) beside else .{ .style = .{ .bg = beside.style.bg } });
    }
}

fn drawSelectedVersionMarker(win: Canvas, edge: u16, row: u16, column: buffer_mod.SelectedColumn, theme: Theme) void {
    const current = win.readCell(edge, row) orelse return;
    win.writeCell(edge, row, .{
        .char = .{ .grapheme = if (column.inner_gutter_edge == .right) "▐" else "▌", .width = 1 },
        .style = theme.resolveStyle(.{ .fg = theme.accent, .bg = current.style.bg, .bold = true }),
    });
}

fn drawStatusPlaceholder(
    scratch: std.mem.Allocator,
    win: Canvas,
    row: u16,
    layout: buffer_mod.Layout,
    value: buffer_mod.StatusPlaceholder,
    theme: Theme,
) void {
    fillRow(win, row, theme.section);
    if (layout == .unified) {
        const text = if (value.old) |status|
            statusPlaceholderText(scratch, .old, status)
        else if (value.new) |status|
            statusPlaceholderText(scratch, .new, status)
        else
            return;
        _ = win.printSegment(.{ .text = text, .style = theme.section }, .{ .row_offset = row });
        return;
    }

    const half = win.width / 2;
    if (half == 0) return;
    if (value.old) |status| {
        const left = win.child(.{ .x_off = anchor_cols, .y_off = row, .width = half - anchor_cols, .height = 1 });
        _ = left.printSegment(.{ .text = statusPlaceholderText(scratch, .old, status), .style = theme.section }, .{});
    } else if (value.file.status == .added) {
        const left = win.child(.{ .x_off = anchor_cols, .y_off = row, .width = half - anchor_cols, .height = 1 });
        _ = left.printSegment(.{ .text = "Old content absent", .style = theme.section }, .{});
    }
    const right_x = half + 1;
    if (value.new) |status| {
        if (right_x < win.width) {
            const right = win.child(.{ .x_off = right_x, .y_off = row, .width = win.width - right_x, .height = 1 });
            _ = right.printSegment(.{ .text = statusPlaceholderText(scratch, .new, status), .style = theme.section }, .{});
        }
    } else if (value.file.status == .removed and right_x < win.width) {
        const right = win.child(.{ .x_off = right_x, .y_off = row, .width = win.width - right_x, .height = 1 });
        _ = right.printSegment(.{ .text = "New content absent", .style = theme.section }, .{});
    }
}

fn statusPlaceholderText(scratch: std.mem.Allocator, side: Side, state: buffer_mod.VersionContentState) []const u8 {
    const side_name = if (side == .old) "Old" else "New";
    return switch (state) {
        .loading => |bytes| statusPlaceholderDetail(scratch, side_name, "loading", bytes),
        .absent => formatLabel(scratch, "{s} content absent", .{side_name}, "Content absent"),
        .empty => formatLabel(scratch, "{s} Empty file", .{side_name}, "Empty file"),
        .binary => |bytes| statusPlaceholderDetail(scratch, side_name, "binary", bytes),
        .unavailable => |status| switch (status.unavailable.reason) {
            .invalid_utf8 => statusPlaceholderDetail(scratch, side_name, "unavailable: invalid UTF-8", status.byteSize()),
            .invalid_path => statusPlaceholderDetail(scratch, side_name, "unavailable: invalid path", status.byteSize()),
            .acquisition_failed => |err| blk: {
                const reason = formatLabel(scratch, "unavailable: acquisition failed ({s})", .{@errorName(err)}, "unavailable: acquisition failed");
                break :blk statusPlaceholderDetail(scratch, side_name, reason, status.byteSize());
            },
        },
    };
}

fn statusPlaceholderDetail(scratch: std.mem.Allocator, side: []const u8, state: []const u8, bytes: ?usize) []const u8 {
    if (bytes) |size| return formatLabel(scratch, "{s} content {s}, {d} bytes", .{ side, state, size }, "Content unavailable");
    return formatLabel(scratch, "{s} content {s}, size unavailable", .{ side, state }, "Content unavailable");
}

fn fillRuleRow(win: Canvas, row: u16, style: vaxis.Style) void {
    var col: u16 = 0;
    while (col < win.width) : (col += 1) win.writeCell(col, row, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = style });
}

fn drawSnapshot(win: Canvas, row: u16, snapshot: buffer_mod.SnapshotRow, theme: Theme) void {
    const style = if (snapshot.selected) theme.section else theme.gutter;
    fillRow(win, row, style);
    _ = win.printSegment(.{ .text = snapshot.line, .style = style }, .{ .row_offset = row, .col_offset = gutter_cols });
}

/// Side-by-side gutter: one 4-wide line-number column plus a trailing space.
const side_gutter: u16 = @intCast(@import("frame.zig").side_gutter_cols);

/// Draw one side-by-side row: the old line in the left half, the new line in the
/// right half, split by a one-column divider. Each half is a 1-row child window
/// so a long line is clipped at the divider instead of bleeding into the other
/// pane. An absent side is drawn as a neutral empty half.
fn drawLinePair(scratch: std.mem.Allocator, win: Canvas, r: u16, pair: buffer_mod.LinePair, theme: Theme, highlighted_version: ?buffer_mod.SelectedVersion) void {
    const half = win.width / 2;
    if (half == 0) return;
    const right_x = half + 1; // divider column sits at `half`
    const right_w = if (win.width > right_x) win.width - right_x else 0;
    fillRow(win, r, theme.context);

    const left = win.child(.{ .x_off = 0, .y_off = r, .width = half, .height = 1 });
    drawHalf(scratch, left, pair.left, if (highlighted_version == .old and pair.left != null) cursorRowTheme(theme) else theme, .old);
    if (right_w > 0) {
        const right = win.child(.{ .x_off = right_x, .y_off = r, .width = right_w, .height = 1 });
        drawHalf(scratch, right, pair.right, if (highlighted_version == .new and pair.right != null) cursorRowTheme(theme) else theme, .new);
    }
}

fn drawVisualLinePair(scratch: std.mem.Allocator, win: Canvas, r: u16, halves: @import("frame.zig").Halves, pair: LinePair, theme: Theme, highlighted_version: ?buffer_mod.SelectedVersion) void {
    const half = win.width / 2;
    if (half == 0) return;
    const right_x = half + @as(u16, @intCast(@import("frame.zig").side_divider_cols));
    const right_w = if (win.width > right_x) win.width - right_x else 0;
    fillRow(win, r, theme.context);
    drawVisualHalf(scratch, win.child(.{ .x_off = 0, .y_off = r, .width = half, .height = 1 }), halves.left, pair.left, if (highlighted_version == .old and halves.left != null) cursorRowTheme(theme) else theme, .old);
    if (right_w > 0) drawVisualHalf(scratch, win.child(.{ .x_off = right_x, .y_off = r, .width = right_w, .height = 1 }), halves.right, pair.right, if (highlighted_version == .new and halves.right != null) cursorRowTheme(theme) else theme, .new);
}

fn drawVisualHalf(scratch: std.mem.Allocator, win: Canvas, half: ?@import("frame.zig").VisualHalf, line_row: ?LineRow, theme: Theme, side: Side) void {
    const value = half orelse {
        fillRow(win, 0, theme.context);
        return;
    };
    const decoration = line_row.?.decoration;
    const style = theme.lineStyle(value.line.kind);
    fillRow(win, 0, style);
    if (!value.continuation) {
        const no = if (side == .old) value.line.oldNo() else value.line.newNo();
        drawSideGutter(win, 0, no, gutterStyle(theme, style));
    }
    drawLineBodyText(
        scratch,
        win,
        0,
        side_gutter,
        value.line,
        value.line.text[value.source_start..value.source_end],
        value.tab_column,
        decoration,
        theme,
        style,
    );
}

/// Which line number a side shows: old for the left pane, new for the right.
const Side = enum { old, new };

/// Draw one half of a side-by-side row into its 1-row child window: band fill,
/// a single line-number gutter, then the (optionally emphasized) body. A null
/// side leaves a neutral empty half.
fn drawHalf(scratch: std.mem.Allocator, win: Canvas, side_row: ?LineRow, theme: Theme, side: Side) void {
    const lr = side_row orelse {
        fillRow(win, 0, theme.context);
        return;
    };
    const style = theme.lineStyle(lr.line.kind);
    fillRow(win, 0, style);
    const no = switch (side) {
        .old => lr.line.oldNo(),
        .new => lr.line.newNo(),
    };
    drawSideGutter(win, 0, no, gutterStyle(theme, style));
    drawLineBody(scratch, win, 0, side_gutter, lr, theme, style);
}

/// Draw a diff line's body after the gutter. Without intra-line emphasis the
/// whole line prints in its band `style`; with emphasis, the line is drawn as a
/// run of styled segments so only the changed runs get the brighter band.
fn drawLineBody(scratch: std.mem.Allocator, win: Canvas, r: u16, body_col: u16, lr: LineRow, theme: Theme, style: vaxis.Style) void {
    drawLineBodyText(scratch, win, r, body_col, lr.line, lr.line.text, 0, lr.decoration, theme, style);
}

fn drawLineBodyText(scratch: std.mem.Allocator, win: Canvas, r: u16, body_col: u16, line: *const bbr.diff.Line, text: []const u8, tab_column: usize, decoration: bbr.highlight.LineDecoration, theme: Theme, style: vaxis.Style) void {
    const diff_text = @import("diff_text.zig");
    const emph = theme.emphasisStyle(line.kind);
    const source_start = @intFromPtr(text.ptr) - @intFromPtr(line.text.ptr);
    const source_end = source_start + text.len;
    var column = tab_column;
    var count: usize = 0;
    var offset: usize = 0;
    for (decoration.runs) |run| {
        const run_end = offset + run.text.len;
        if (offset < source_end and run_end > source_start) count += 1;
        offset = run_end;
    }
    const segs = scratch.alloc(vaxis.Segment, count) catch |err| switch (err) {
        error.OutOfMemory => {
            _ = printTabbed(win, r, body_col, text, column, style);
            return;
        },
    };
    offset = 0;
    var index: usize = 0;
    for (decoration.runs) |run| {
        const run_end = offset + run.text.len;
        const overlap_start = @max(offset, source_start);
        const overlap_end = @min(run_end, source_end);
        if (overlap_start >= overlap_end) {
            offset = run_end;
            continue;
        }
        var run_style = if (run.emphasis) emph else style;
        if (run.capture) |capture| {
            if (theme.captureColor(capture)) |fg| run_style.fg = fg;
        }
        const run_column = column;
        const display = diff_text.expand(scratch, terminal_cell_metrics, run.text[overlap_start - offset .. overlap_end - offset], &column) catch |err| switch (err) {
            error.OutOfMemory => {
                const printed = win.print(segs[0..index], .{ .row_offset = r, .col_offset = body_col });
                _ = printTabbed(win, r, if (index == 0) body_col else printed.col, text[overlap_start - source_start ..], run_column, style);
                return;
            },
        };
        segs[index] = .{ .text = display, .style = theme.resolveStyle(run_style) };
        index += 1;
        offset = run_end;
    }
    _ = win.print(segs, .{ .row_offset = r, .col_offset = body_col });
}

/// Paints `text` with spaces at the tab stops after `column`, without allocating, for an exhausted frame scratch.
fn printTabbed(win: Canvas, r: u16, col: u16, text: []const u8, column: usize, style: vaxis.Style) u16 {
    const diff_text = @import("diff_text.zig");
    var cell = col;
    var logical = column;
    var at: usize = 0;
    while (at < text.len) {
        const tab = std.mem.indexOfScalarPos(u8, text, at, '\t') orelse text.len;
        if (tab > at) {
            const printed = win.printSegment(.{ .text = text[at..tab], .style = style }, .{ .row_offset = r, .col_offset = cell });
            logical += printed.col - cell;
            cell = printed.col;
        }
        if (tab == text.len) break;
        const spaces = diff_text.next(terminal_cell_metrics, text[tab..], logical).cell_width;
        const printed = win.printSegment(.{ .text = "    "[0..spaces], .style = style }, .{ .row_offset = r, .col_offset = cell });
        logical += spaces;
        cell = printed.col;
        at = tab + 1;
    }
    return cell;
}

/// One row of a bordered ReviewCard. The cells left of its left border keep the
/// Theme base background. view_paint.cardEdge paints the border and Titles. A
/// card on the Active Path takes the border style of its role, every other
/// card the dim one.
fn drawReviewCard(scratch: std.mem.Allocator, win: Canvas, r: u16, card: buffer_mod.ReviewCardRow, theme: Theme, chrome: CardChrome) void {
    var base = theme.reviewCardStyle(card.role, card.part, .{});
    if (card.block_kind == .heading) base.bold = true;
    const dim = theme.resolveStyle(theme.card_border_dim);
    const on_path = chrome.path.holds(card.card);
    const border = if (card.resolved_thread) theme.resolvedThreadStyle() else if (on_path) theme.reviewCardStyle(card.role, .body, .{}) else dim;
    var title = base;
    if (card.resolved_thread) title = theme.resolvedThreadStyle() else if (!on_path) title.fg = dim.fg;
    const left = card.indent;
    const right = card.rightBorderColumn();
    const col: u16 = @intCast(card.contentColumn());
    fillRow(win, r, theme.resolveStyle(theme.context));
    fillCells(win, r, left, right + 1, if (card.code_area != null) border else base);
    if (card.code_area) |area| fillCells(win, r, col + area.column, col + area.column + area.width, base);
    const edge: view_paint.CardEdge = switch (card.part) {
        .header => .{ .top = card.text() },
        .disclosure_footer => .{ .bottom = card.text() },
        .bottom => .{ .bottom = "" },
        .body, .code_body, .suggestion_label, .suggestion_body => .side,
    };
    view_paint.cardEdge(win, r, left, right, edge, border, title);
    // A Reply joins the border directly above its top-left corner.
    // A Title cell above the corner holds no line, so it stays.
    // The join cell keeps the style of the border that holds it.
    if (card.part == .header and card.depth > 0) {
        if (r > 0) view_paint.join(win, left, r - 1, .{ .down = true });
        view_paint.join(win, left, r, .{ .up = true });
    }
    // The line from a card to its later sibling: `├` at the card's bottom-left
    // corner, then `│` at that column on every row between them.
    if (card.sibling_below) view_paint.join(win, left, r, .{ .down = true });
    var rails = card.rails;
    while (rails) |rail| : (rails = rail.next) {
        const target = chrome.path.railTarget(chrome.row, rail.*);
        view_paint.rail(win, rail.column, r, if (target) |path_card| theme.reviewCardStyle(path_card.role, .body, .{}) else dim);
    }
    if (card.part.isBorder() or card.segments.len == 0) return;
    const segments = scratch.alloc(vaxis.Segment, card.segments.len) catch |err| switch (err) {
        error.OutOfMemory => return,
    };
    var links: TerminalLinks = .{ .scratch = scratch, .owner = card.owner };
    var column: usize = 0;
    for (card.segments, 0..) |segment, index| {
        const prefix = if (card.code_area) |area| column < area.column else false;
        segments[index] = .{
            .text = segment.text,
            .style = theme.reviewCardStyle(card.role, if (prefix) .body else card.part, segment.marks),
            .link = links.get(segment.link),
        };
        column += terminal_cell_metrics.width(segment.text);
    }
    _ = win.print(segments, .{ .row_offset = r, .col_offset = col });
}

fn fillCells(win: Canvas, row: u16, start: usize, end: usize, style: vaxis.Style) void {
    const first = @min(start, win.width);
    const last = @min(end, win.width);
    if (last <= first) return;
    win.child(.{ .x_off = @intCast(first), .y_off = row, .width = @intCast(last - first), .height = 1 }).fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = style,
    });
}

fn fillReviewCardBackground(win: Canvas, row: u16, card: buffer_mod.ReviewCardRow, column: usize, normal: vaxis.Style, code: vaxis.Style) void {
    fillRow(win, row, normal);
    const area = card.code_area orelse return;
    const start = @min(column + area.column, win.width);
    const width = @min(area.width, win.width - start);
    if (width == 0) return;
    win.child(.{ .x_off = @intCast(start), .y_off = row, .width = @intCast(width), .height = 1 }).fill(.{
        .char = .{ .grapheme = " ", .width = 1 },
        .style = code,
    });
}

const TerminalLinks = struct {
    scratch: std.mem.Allocator,
    owner: @import("review_card.zig").Owner,
    start: ?usize = null,
    link: vaxis.Cell.Hyperlink = .{},

    fn get(self: *TerminalLinks, target: ?@import("review_body.zig").LinkTarget) vaxis.Cell.Hyperlink {
        const link = target orelse return .{};
        if (self.start == link.start) return self.link;
        self.start = link.start;
        self.link = .{};
        for (link.destination) |byte| if (byte <= 0x20 or byte == 0x7f) return .{};
        // Relative destinations stay visible without guessing a Repository base URL.
        _ = std.Uri.parse(link.destination) catch return .{};
        const id = switch (self.owner) {
            .comment => |value| value,
            .draft => |value| value,
        };
        const params = std.fmt.allocPrint(self.scratch, "id=bbr-{s}-{d}-{d}", .{ @tagName(self.owner), id, link.start }) catch |err| switch (err) {
            error.OutOfMemory => return .{},
        };
        self.link = .{ .uri = link.destination, .params = params };
        return self.link;
    }
};

fn drawDisclosure(scratch: std.mem.Allocator, win: Canvas, r: u16, value: buffer_mod.Disclosure, theme: Theme) void {
    const style = switch (value.kind) {
        .resolved_thread => theme.resolvedThreadStyle(),
        .fold => theme.fold,
        else => theme.section,
    };
    fillRow(win, r, style);
    const glyph: []const u8 = if (value.expanded) "▾" else "▸";
    const text = switch (value.kind) {
        .resolved_thread => formatLabel(scratch, "{s} ✓ Resolved · {s} · {d} replies", .{ glyph, value.author, value.count }, glyph),
        .fold => formatLabel(scratch, "{s} ⋯ {d} unchanged lines", .{ glyph, value.count }, glyph),
        .outdated => if (value.path.len > 0)
            formatLabel(scratch, "{s} Outdated · {s} · {d} threads", .{ glyph, value.path, value.count }, glyph)
        else
            formatLabel(scratch, "{s} Outdated · {d} threads", .{ glyph, value.count }, glyph),
        .opposite_version => formatLabel(scratch, "{s} {s} · {d} threads", .{ glyph, value.path, value.count }, glyph),
        .review_card => unreachable,
    };
    if (value.kind == .resolved_thread) {
        view_paint.titledRule(win, r, anchor_cols, win.width -| 1, text, style);
    } else {
        _ = win.printSegment(.{ .text = text, .style = style }, .{ .row_offset = r, .col_offset = gutter_cols });
    }
}

/// A section divider: "── PR comments (N)" or "── Outdated · path (N)".
fn drawSection(scratch: std.mem.Allocator, win: Canvas, r: u16, sec: Section, theme: Theme) void {
    fillRuleRow(win, r, theme.section_rule);
    const text = switch (sec.kind) {
        .pr_comments => formatLabel(scratch, "── PR comments ({d}) ", .{sec.count}, "── PR comments "),
        .pending => formatLabel(scratch, "── Pending ({d}) ", .{sec.count}, "── Pending "),
        .outdated => if (sec.path.len > 0)
            formatLabel(scratch, "── Outdated · {s} ({d}) ", .{ sec.path, sec.count }, "── Outdated ")
        else
            formatLabel(scratch, "── Outdated ({d}) ", .{sec.count}, "── Outdated "),
        .unavailable => formatLabel(scratch, "── Anchor unavailable ({d}) ", .{sec.count}, "── Anchor unavailable "),
    };
    const style = if (sec.kind == .pr_comments) theme.file_header else theme.section;
    _ = win.printSegment(.{ .text = text, .style = style }, .{ .row_offset = r });
}

/// Draw the open List Overlay as a centered modal: a query row, then one row
/// per ranked match, scrolled to keep the selected row visible. `scratch`
/// outlives render. A Command Palette row whose Action `availability` refuses
/// is greyed.
pub fn drawListOverlay(
    scratch: std.mem.Allocator,
    win: Canvas,
    overlay: *const ListOverlay,
    availability: presentation.ActionAvailability,
    configured_theme: ThemeId,
    files: []const bbr.diff.File,
    theme: Theme,
) void {
    const rects = view_paint.paint(layouts.ListSlot, layouts.listOverlay, layouts.ListOverlay{ .box = overlay.box(), .title = overlay.title() }, win, theme);
    if (rects.get(.surface).border.isEmpty()) return;
    const query = childRect(win, rects.get(.query).content);
    const entries = childRect(win, rects.get(.entries).content);
    const list = overlay.list();

    const prompt = formatLabel(scratch, "› {s}", .{list.query()}, "›");
    _ = query.printSegment(.{ .text = prompt, .style = theme.picker }, .{});

    if (listPlaceholder(scratch, overlay, files)) |message| {
        _ = entries.printSegment(.{ .text = message, .style = theme.picker }, .{});
        return;
    }

    const matches = list.matches();
    const top = list.scrollTop(entries.height);
    var row: u16 = 0;
    while (row < entries.height) : (row += 1) {
        const match_index = top + row;
        if (match_index >= matches.len) break;
        const selected = match_index == list.selected;
        const style = if (selected) theme.picker_selected else theme.picker;
        fillRow(entries, row, style);
        _ = entries.print(listRow(scratch, overlay, matches[match_index], selected, style, availability, configured_theme, files, theme), .{ .row_offset = row });
    }
}

/// The list-area message when there are no rows to draw, or null.
fn listPlaceholder(scratch: std.mem.Allocator, overlay: *const ListOverlay, files: []const bbr.diff.File) ?[]const u8 {
    return switch (overlay.*) {
        .pull_request_picker => |*picker| if (picker.loading())
            formatLabel(scratch, "{s} Loading pull requests…", .{picker.spinnerGlyph()}, "  Loading pull requests…")
        else if (picker.prs().len == 0) "  no open pull requests" else null,
        .file_finder => |*finder| if (finder.list.matches().len > 0) null else if (files.len == 0) "  no changed files" else "  no matching files",
        .command_palette => |*palette| if (palette.list.matches().len > 0) null else "  no matching commands",
        .theme => |*theme_overlay| if (theme_overlay.list.matches().len > 0) null else "  no matching Themes",
    };
}

fn listRow(
    scratch: std.mem.Allocator,
    overlay: *const ListOverlay,
    item: usize,
    selected: bool,
    style: vaxis.Style,
    availability: presentation.ActionAvailability,
    configured_theme: ThemeId,
    files: []const bbr.diff.File,
    theme: Theme,
) []const vaxis.Segment {
    const marker: []const u8 = if (selected) "▸ " else "  ";
    const text = switch (overlay.*) {
        .command_palette => |*palette| {
            const command = palette.command(item);
            var row_style = style;
            if (!availability.available(command.action)) row_style.fg = theme.gutter.fg;
            var title_style = row_style;
            title_style.bold = true;
            row_style.bold = false;
            const reason = sourceRefusalLabel(availability, command.action);
            const description = if (reason) |label|
                formatLabel(scratch, "  {s} ({s})", .{ command.description, label }, command.description)
            else
                formatLabel(scratch, "  {s}", .{command.description}, command.description);
            const segments = scratch.alloc(vaxis.Segment, 3) catch |err| switch (err) {
                error.OutOfMemory => return &.{},
            };
            segments[0] = .{ .text = marker, .style = row_style };
            segments[1] = .{ .text = command.title, .style = title_style };
            segments[2] = .{ .text = description, .style = row_style };
            return segments;
        },
        .pull_request_picker => |*picker| blk: {
            const pr = picker.prs()[item];
            break :blk formatLabel(scratch, "{s}#{d}  {s}  ({s})", .{ marker, pr.id, pr.title, pr.source_branch }, pr.title);
        },
        .file_finder => blk: {
            const path = files[item].displayPath();
            break :blk formatLabel(scratch, "{s}{s}", .{ marker, path }, path);
        },
        .theme => blk: {
            const id = ThemeId.at(item);
            const suffix: []const u8 = if (id == configured_theme) "  (configured)" else "";
            break :blk formatLabel(scratch, "{s}{s}{s}", .{ marker, id.name(), suffix }, id.name());
        },
    };
    const segments = scratch.alloc(vaxis.Segment, 1) catch |err| switch (err) {
        error.OutOfMemory => return &.{},
    };
    segments[0] = .{ .text = text, .style = style };
    return segments;
}

/// Draw only the immutable Review Search projection. The same rectangles give
/// Presentation its list and Preview pointer targets.
pub fn drawReviewSearch(scratch: std.mem.Allocator, win: Canvas, projection: presentation.ReviewSearchProjection, theme: Theme) void {
    const geometry = projection.geometry;
    // A terminal shrink can precede publication of the replacement geometry.
    // Keep the shared paint and pointer geometry intact until it fits again.
    if (geometry.rect.width > win.width -| geometry.rect.x or geometry.rect.height > win.height -| geometry.rect.y) return;
    const full_status = formatLabel(scratch, "{d}/{d} matches · {d} candidates{s}", .{
        if (projection.selected) |index| index + 1 else @as(usize, 0), projection.results.len, projection.candidate_count,
        if (projection.pending) " · searching" else "",
    }, "");
    const short_status = formatLabel(scratch, "{d} matches · {d} candidates", .{ projection.results.len, projection.candidate_count }, "");
    const tiny_status = formatLabel(scratch, "{d}/{d}", .{ projection.results.len, projection.candidate_count }, "");
    const box_width = geometry.rect.width;
    const status_label = if (searchCellWidth(full_status) + 6 <= box_width) full_status else if (searchCellWidth(short_status) + 6 <= box_width) short_status else if (searchCellWidth(tiny_status) + 6 <= box_width) tiny_status else "";
    const results_span = if (geometry.landscape) geometry.divider - geometry.body.x else geometry.body.width;
    const rects = view_paint.paint(layouts.SearchSlot, layouts.reviewSearch, layouts.ReviewSearch{
        .status = status_label,
        .results_title = if (results_span > searchCellWidth("Results · Position") + 4) "Results · Position" else "Position",
        .list_scroll = .{ .total = projection.list_total, .offset = projection.list_scroll },
    }, win, theme);
    const input = childRect(win, rects.get(.query).content);
    const query = formatLabel(scratch, "> {s}", .{projection.query}, "> ");
    _ = input.printSegment(.{ .text = query, .style = theme.picker }, .{});
    const list = childRect(win, rects.get(.list).content);
    const preview = childRect(win, rects.get(.preview).content);
    const header = childRect(win, rects.get(.header).content);
    if (projection.results.len == 0 and list.height > 0) {
        for (0..list.height) |row| {
            const index = projection.list_scroll + row;
            if (index >= projection.files.len or index >= projection.content_statuses.len or index >= projection.highlight_statuses.len) break;
            const file = projection.files[index];
            const content = projection.content_statuses[index];
            const status = projection.highlight_statuses[index];
            const label = formatLabel(scratch, "{s}  old {s} · new {s}", .{
                shortSearchPath(scratch, file.displayPath(), @max(list.width / 2, 1)),
                sourceContentLabel(scratch, content.old, status.old),
                sourceContentLabel(scratch, content.new, status.new),
            }, file.displayPath());
            _ = list.printSegment(.{ .text = label, .style = theme.picker }, .{ .row_offset = @intCast(row) });
        }
        if (projection.files.len == 0)
            _ = list.printSegment(.{ .text = if (projection.pending) "Searching ReviewBodies…" else "No matching occurrence", .style = theme.picker }, .{});
    }
    for (0..list.height) |row_index| {
        const index = projection.list_scroll + row_index;
        if (index >= projection.results.len) break;
        const result = projection.results[index];
        const selected = projection.selected == index;
        const style = if (selected) theme.picker_selected else theme.picker;
        fillRow(list, @intCast(row_index), style);
        const position = switch (result.occurrence.location) {
            .review_body => |owner| formatLabel(scratch, " L{d}:C{d}", .{ owner.logical_line, result.occurrence.column }, ""),
            .source => |source| formatLabel(scratch, " {s} L{d}:C{d}", .{ @tagName(source.relation), source.new_line orelse source.old_line orelse 0, result.occurrence.column }, ""),
        };
        const path = switch (result.occurrence.location) {
            .source => |source| if (source.relation == .old) source.old_path else source.new_path,
            .review_body => switch (result.scope) {
                .review => "Review",
                .file => |file| file.path,
                .@"inline" => |anchor| formatLabel(scratch, "{s}:{d}", .{ anchor.path, anchor.line() orelse 0 }, anchor.path),
            },
        };
        const available = list.width -| 2;
        const filename = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        const show_position = available > position.len + 2 and searchCellWidth(filename) <= available - position.len;
        const location = shortSearchPath(scratch, path, available -| (if (show_position) position.len else @as(usize, 0)));
        const suffix = if (show_position) position else "";
        const row_text = formatLabel(scratch, "{s}{s}{s}", .{ if (selected) "▸ " else "  ", location, suffix }, location);
        _ = list.printSegment(.{ .text = row_text, .style = style }, .{ .row_offset = @intCast(row_index) });
    }
    const selected = projection.selected orelse {
        if (projection.status_preview) |view| {
            if (projection.list_scroll < projection.files.len) {
                const path = projection.files[projection.list_scroll].displayPath();
                if (header.height > 0) _ = header.printSegment(.{ .text = path, .style = theme.picker }, .{});
                const old = formatLabel(scratch, "old: {s}", .{sourceSideState(scratch, view.old)}, "old");
                const new = formatLabel(scratch, "new: {s}", .{sourceSideState(scratch, view.new)}, "new");
                if (preview.height > 0) _ = preview.printSegment(.{ .text = old, .style = theme.picker }, .{});
                if (preview.height > 1) _ = preview.printSegment(.{ .text = new, .style = theme.picker }, .{ .row_offset = 1 });
            }
        } else if (preview.height > 0) _ = preview.printSegment(.{ .text = "No preview", .style = theme.picker }, .{});
        return;
    };
    if (selected >= projection.results.len) return;
    if (projection.results[selected].occurrence.location == .source) {
        drawReviewSourcePreview(scratch, header, preview, projection.results[selected], projection.source_preview, projection.preview_scroll, projection.preview_horizontal, theme);
    } else {
        drawReviewSearchHeader(scratch, header, projection.results[selected], theme);
        if (preview.height > 0) {
            var result = projection.results[selected];
            result.code_highlights = projection.code_highlights;
            drawReviewSearchPreview(scratch, preview, result, projection.preview_scroll, theme, projection.cell_metrics orelse terminal_cell_metrics);
        }
    }
}

fn sourceContentLabel(scratch: std.mem.Allocator, content: ?@import("bbr").diff.FileContentStatus, state: @import("bbr").highlight.SideState) []const u8 {
    const value = content orelse return "absent";
    return switch (value) {
        .text => |size| if (size) |bytes| formatLabel(scratch, "text ({d} bytes)", .{bytes}, "text") else if (state == .pending or state == .loading) "loading" else "unavailable",
        .binary => |size| if (size) |bytes| formatLabel(scratch, "binary ({d} bytes)", .{bytes}, "binary") else "binary",
        .unavailable => |unavailable| switch (unavailable.reason) {
            .invalid_utf8 => if (unavailable.byte_size) |bytes| formatLabel(scratch, "invalid UTF-8 ({d} bytes)", .{bytes}, "invalid UTF-8") else "invalid UTF-8",
            .acquisition_failed => "acquisition failure",
            .invalid_path => "unavailable",
        },
    };
}

fn drawReviewSourcePreview(scratch: std.mem.Allocator, header: Canvas, preview: Canvas, result: presentation.ReviewSearchResult, file_view: ?@import("file_enrichment.zig").FileView, scroll: usize, horizontal: usize, theme: Theme) void {
    const source = result.occurrence.location.source;
    const path = if (source.relation == .old) source.old_path else source.new_path;
    const version = if (source.relation == .old) "old" else if (source.relation == .new) "new" else "old + new";
    if (header.height > 0) {
        fillRow(header, 0, theme.picker);
        const old_state = if (file_view) |view| sourceSideState(scratch, view.old) else "loading";
        const new_state = if (file_view) |view| sourceSideState(scratch, view.new) else "loading";
        const label = formatLabel(scratch, "{s} · {s} · L{d}:C{d} · old {s} · new {s}", .{ path, version, source.new_line orelse source.old_line orelse 0, result.occurrence.column, old_state, new_state }, path);
        _ = header.printSegment(.{ .text = label, .style = theme.picker }, .{});
    }
    if (preview.height == 0) return;
    const view = file_view orelse {
        _ = preview.printSegment(.{ .text = "Reacquiring File content…", .style = theme.picker }, .{});
        return;
    };
    const side = if (source.relation == .old) view.old else view.new;
    if (side != .content) {
        _ = preview.printSegment(.{ .text = "Reacquiring File content…", .style = theme.picker }, .{});
        return;
    }
    const text = side.content.blob;
    const matched_line = source.new_line orelse source.old_line orelse 0;
    const spans = if (side.content.highlighting == .ready) side.content.highlighting.ready.spans else &.{};
    var span_cursor: usize = 0;
    var start: usize = 0;
    var line_number: usize = 1;
    var row: u16 = 0;
    while (start < text.len and row < preview.height) : (line_number += 1) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        if (line_number > scroll) {
            const line = text[start..(if (end > start and text[end - 1] == '\r') end - 1 else end)];
            var offset: usize = 0;
            var skipped: usize = 0;
            while (offset < line.len and skipped < horizontal) {
                const scalar_length = std.unicode.utf8ByteSequenceLength(line[offset]) catch |err| switch (err) {
                    error.Utf8InvalidStartByte => 1,
                };
                offset += @min(scalar_length, line.len - offset);
                skipped += 1;
            }
            const style = theme.picker;
            while (span_cursor < spans.len and spans[span_cursor].line < line_number) span_cursor += 1;
            const first_span = span_cursor;
            while (span_cursor < spans.len and spans[span_cursor].line == line_number) span_cursor += 1;
            const decorated = bbr.highlight.decoration.decorate(scratch, line, spans[first_span..span_cursor], &.{}) catch |err| switch (err) {
                error.InvalidEmphasis, error.InvalidSpan, error.OutOfMemory => bbr.highlight.LineDecoration{ .runs = &.{.{ .text = line }} },
            };
            var segments: std.ArrayList(vaxis.Segment) = .empty;
            var run_start: usize = 0;
            for (decorated.runs) |run| {
                const run_end = run_start + run.text.len;
                var cursor = @max(run_start, offset);
                if (cursor >= run_end) {
                    run_start = run_end;
                    continue;
                }
                var syntax_style = style;
                if (run.capture) |capture| if (theme.captureColor(capture)) |fg| {
                    syntax_style.fg = fg;
                };
                while (cursor < run_end) {
                    var segment_end = run_end;
                    var matched = false;
                    if (line_number == matched_line) for (result.occurrence.ranges) |range| {
                        if (range.end <= cursor) continue;
                        if (range.start <= cursor) {
                            matched = true;
                            segment_end = @min(segment_end, range.end);
                        } else segment_end = @min(segment_end, range.start);
                        break;
                    };
                    var segment_style = syntax_style;
                    if (matched) {
                        segment_style.bg = theme.search_active;
                        segment_style.bold = true;
                    }
                    segments.append(scratch, .{ .text = line[cursor..segment_end], .style = theme.resolveStyle(segment_style) }) catch |err| switch (err) {
                        error.OutOfMemory => return,
                    };
                    cursor = segment_end;
                }
                run_start = run_end;
            }
            if (segments.items.len == 0) segments.append(scratch, .{ .text = "", .style = style }) catch |err| switch (err) {
                error.OutOfMemory => return,
            };
            _ = preview.print(segments.items, .{ .row_offset = row });
            if (line_number == matched_line) tintReviewSearchPreviewRow(preview, row, theme);
            row += 1;
        }
        start = end + @intFromBool(end < text.len);
    }
}

fn tintReviewSearchPreviewRow(win: Canvas, row: u16, theme: Theme) void {
    for (0..win.width) |column| {
        var cell = win.readCell(@intCast(column), row) orelse continue;
        if (std.meta.eql(cell.style.bg, theme.search_active)) continue;
        cell.style.bg = theme.cursorBg(cell.style.bg);
        cell.style = theme.resolveStyle(cell.style);
        win.writeCell(@intCast(column), row, cell);
    }
}

fn sourceSideState(scratch: std.mem.Allocator, side: @import("file_enrichment.zig").SideView) []const u8 {
    return switch (side) {
        .pending => "loading",
        .absent => "absent",
        .binary => |size| if (size) |bytes| formatLabel(scratch, "binary ({d} bytes)", .{bytes}, "binary") else "binary",
        .unavailable => |status| switch (status) {
            .unavailable => |unavailable| switch (unavailable.reason) {
                .invalid_utf8 => if (unavailable.byte_size) |bytes| formatLabel(scratch, "invalid UTF-8 ({d} bytes)", .{bytes}, "invalid UTF-8") else "invalid UTF-8",
                .acquisition_failed => "acquisition failure",
                .invalid_path => "unavailable",
            },
            else => "unavailable",
        },
        .fetch_failed => "acquisition failure",
        .content => "text",
    };
}

fn searchCellWidth(text: []const u8) usize {
    return terminal_text.width(text);
}

fn shortSearchPath(scratch: std.mem.Allocator, path: []const u8, width: usize) []const u8 {
    if (searchCellWidth(path) <= width) return path;
    const last_slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const filename = if (last_slash) |slash| path[slash + 1 ..] else path;
    if (last_slash != null) {
        var compact: std.ArrayList(u8) = .empty;
        var dirs = std.mem.splitScalar(u8, path[0..last_slash.?], '/');
        while (dirs.next()) |dir| {
            if (dir.len > 0) {
                const length = std.unicode.utf8ByteSequenceLength(dir[0]) catch |err| switch (err) {
                    error.Utf8InvalidStartByte => 1,
                };
                compact.appendSlice(scratch, dir[0..@min(dir.len, length)]) catch |err| switch (err) {
                    error.OutOfMemory => return filename,
                };
            }
            compact.append(scratch, '/') catch |err| switch (err) {
                error.OutOfMemory => return filename,
            };
        }
        compact.appendSlice(scratch, filename) catch |err| switch (err) {
            error.OutOfMemory => return filename,
        };
        if (searchCellWidth(compact.items) <= width) return compact.items;
        var remaining: []const u8 = compact.items;
        while (std.mem.indexOfScalar(u8, remaining, '/')) |slash| {
            remaining = remaining[slash + 1 ..];
            if (searchCellWidth(remaining) + 2 <= width) return formatLabel(scratch, "…/{s}", .{remaining}, remaining);
        }
    }
    if (searchCellWidth(filename) <= width) return filename;
    if (width == 0) return "";
    if (width == 1) return "…";
    var start: usize = 0;
    while (start < filename.len and searchCellWidth(filename[start..]) + 1 > width) {
        start += @min(filename.len - start, std.unicode.utf8ByteSequenceLength(filename[start]) catch |err| switch (err) {
            error.Utf8InvalidStartByte => 1,
        });
    }
    return formatLabel(scratch, "…{s}", .{filename[start..]}, filename[start..]);
}

fn drawReviewSearchHeader(scratch: std.mem.Allocator, win: Canvas, result: presentation.ReviewSearchResult, theme: Theme) void {
    if (win.height == 0) return;
    const owner = result.occurrence.location.review_body;
    const id = switch (owner.owner) {
        .comment => |value| value,
        .draft => |value| value,
    };
    const prefix = formatLabel(scratch, "{s} · {s} #{d} · ", .{ result.kind, result.source, id }, "");
    const scope = switch (result.scope) {
        .review => "Review",
        .file => |file| formatLabel(scratch, "File {s}", .{shortSearchPath(scratch, file.path, win.width -| searchCellWidth(prefix) -| 5)}, "File"),
        .@"inline" => |anchor| formatLabel(scratch, "Inline {s}", .{shortSearchPath(scratch, anchor.path, win.width -| searchCellWidth(prefix) -| 7)}, "Inline"),
    };
    const label = formatLabel(scratch, "{s}{s} · L{d}:C{d}", .{ prefix, scope, owner.logical_line, result.occurrence.column }, prefix);
    fillRow(win, 0, theme.picker);
    _ = win.printSegment(.{ .text = label, .style = theme.picker }, .{});
}

test "mention labels and filtered emoji paint in Review Search previews" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const review_body = @import("review_body.zig");
    const names = try review_body.MentionNames.init(&[_]review_body.MentionName{.{ "id", "@Ada" }}, a);
    const raw = "@{id} :pray:{: data-emoji-id='1f64f' data-emoji-text='🙏' }";
    const ranges = [_]@import("search.zig").Range{.{ .start = 0, .end = 5 }};
    const result: presentation.ReviewSearchResult = .{
        .mention_names = &names,
        .kind = "COMMENT",
        .source = "Bo",
        .body = raw,
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } }, .ranges = @constCast(&ranges), .column = 1, .candidate_scalars = 4, .corpus_order = 0, .session_epoch = 1 },
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    screen.width_method = .unicode;
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
        for ("@Ada", 0..) |byte, col| {
            const cell = win.readCell(@intCast(col), 0).?;
            try testing.expectEqualStrings(&.{byte}, cell.char.grapheme);
            try testing.expectEqual(theme.search_active, cell.style.bg);
            try testing.expectEqual(theme.resolveStyle(.{ .fg = theme.accent, .bg = theme.search_active }).fg, cell.style.fg);
            try testing.expect(cell.style.bold);
        }
        try testing.expectEqualStrings("🙏", win.readCell(5, 0).?.char.grapheme);
        try testing.expect(!win.readCell(5, 0).?.style.bold);
        for (7..40) |col| try testing.expectEqualStrings(" ", win.readCell(@intCast(col), 0).?.char.grapheme);
    }
}

fn drawReviewSearchPreview(scratch: std.mem.Allocator, win: Canvas, result: presentation.ReviewSearchResult, scroll: usize, theme: Theme, metrics: @import("cell_metrics.zig").CellMetrics) void {
    const owner = result.occurrence.location.review_body;
    const card_mod = @import("review_card.zig");
    const text = terminal_text.sanitize(scratch, result.body) catch |err| switch (err) {
        error.OutOfMemory => return,
    };
    const body = card_mod.ReviewBody.parseWithMentions(scratch, text, result.mention_names) catch |err| switch (err) {
        error.OutOfMemory => return,
    };
    const comment: bbr.review.Comment = .{ .id = if (owner.owner == .comment) owner.owner.comment else 0, .author = result.source, .body = result.body };
    const draft: bbr.review.Draft = .{ .local_id = if (owner.owner == .draft) owner.owner.draft else 0, .kind = .comment, .body = result.body };
    const rows = card_mod.projectPreview(scratch, body, .{
        .owner = if (owner.owner == .draft) .{ .draft = owner.owner.draft } else .{ .comment = owner.owner.comment },
        .source = if (owner.owner == .draft) .{ .draft = &draft } else .{ .comment = &comment },
        .role = .comment,
        .header = "",
        .content_width = win.width,
        .metrics = metrics,
        .collapsed_rows = 0,
    }, scroll, win.height) catch |err| switch (err) {
        error.OutOfMemory => return,
    };
    var row: u16 = 0;
    for (rows) |card| {
        const code = card.part == .code_body or card.part == .suggestion_body or card.part == .suggestion_label;
        fillReviewCardBackground(win, row, card, 0, if (code and card.code_area == null) theme.reviewCardStyle(card.role, card.part, .{}) else theme.picker, theme.reviewCardStyle(card.role, card.part, .{}));
        const segments = scratch.alloc(vaxis.Segment, card.segments.len) catch |err| switch (err) {
            error.OutOfMemory => return,
        };
        var links: TerminalLinks = .{ .scratch = scratch, .owner = card.owner };
        var column: usize = 0;
        var matched_row = false;
        for (card.segments, 0..) |segment, index| {
            const prefix = if (card.code_area) |area| column < area.column else false;
            var style = theme.reviewCardStyle(card.role, if (prefix) .body else card.part, segment.marks);
            if (!code or prefix) style.bg = theme.picker.bg;
            const source = segment.definition_source orelse segment.source;
            var use_matches = false;
            for (result.occurrence.ranges) |range| use_matches = use_matches or (range.start < segment.source.end and range.end > segment.source.start);
            const matched = if (segment.definition_source != null and use_matches) result.occurrence.definition_ranges else if (segment.definition_source == null and result.occurrence.definition_ranges.len == 0) result.occurrence.ranges else &.{};
            if (segment.authored) for (matched) |range| {
                if (range.start < source.end and range.end > source.start) {
                    style.bg = theme.search_active;
                    matched_row = true;
                    break;
                }
            };
            segments[index] = .{ .text = segment.text, .style = theme.resolveStyle(style), .link = links.get(segment.link) };
            column += metrics.width(segment.text);
        }
        _ = win.print(segments, .{ .row_offset = row });
        if (card.part == .code_body or card.part == .suggestion_body) for (result.code_highlights) |view| {
            if (std.meta.eql(view.owner, card.owner) and view.block == card.block_ordinal and std.mem.eql(u8, view.body, result.body)) {
                drawReviewCardSyntaxAt(win, row, card, 0, view.spans, theme);
                break;
            }
        };
        // vaxis prints the leading cell of a wide grapheme. Paint the complete
        // terminal range, including continuation cells, just as ReviewCards do.
        for (result.occurrence.ranges) |range| {
            if (result.occurrence.definition_ranges.len == 0) {
                drawReviewCardSearchRangeAt(win, row, card, 0, .{ .visual_row = row, .relation = .neutral, .source = range, .row = range, .active = true }, true, theme);
            } else {
                for (result.occurrence.definition_ranges) |definition| {
                    drawReviewCardSearchRangeAt(win, row, card, 0, .{ .visual_row = row, .relation = .neutral, .source = range, .definition = definition, .row = range, .active = true }, true, theme);
                }
            }
        }
        if (matched_row) tintReviewSearchPreviewRow(win, row, theme);
        row += 1;
    }
}

pub const terminal_cell_metrics = @import("terminal_cell_metrics.zig").metrics;

test "M23 emoji ReviewCards and Preview paint complete sequences with shared terminal columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const examples = [_]struct { name: []const u8, text: []const u8 }{
        .{ .name = ":v:", .text = "✌️" },
        .{ .name = ":heart:", .text = "❤️" },
        .{ .name = ":one:", .text = "1️⃣" },
        .{ .name = ":flag_gb:", .text = "🇬🇧" },
        .{ .name = ":woman_technologist:", .text = "👩‍💻" },
        .{ .name = ":woman_technologist::skin-tone-2:", .text = "👩🏻‍💻" },
    };
    for (examples) |example| {
        const raw = try std.fmt.allocPrint(a, "**{s}** x", .{example.name});
        const ranges = [_]@import("search.zig").Range{.{ .start = 3, .end = 4 }};
        const result: presentation.ReviewSearchResult = .{
            .kind = "COMMENT",
            .source = "Ada",
            .body = raw,
            .scope = .review,
            .scope_state = .current,
            .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } }, .ranges = @constCast(&ranges), .column = 3, .candidate_scalars = 1, .corpus_order = 0, .session_epoch = 1 },
        };
        const cells = terminal_cell_metrics.width(example.text);
        var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = @intCast(cells + 12), .x_pixel = 0, .y_pixel = 0 });
        screen.width_method = .unicode;
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = raw };
        const draft: bbr.review.Draft = .{ .local_id = 1, .kind = .comment, .body = raw };
        const card_mod = @import("review_card.zig");
        const body = try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
        for (@import("theme.zig").builtins) |builtin| {
            const theme = builtin.value;
            drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
            try testing.expectEqualStrings(example.text, win.readCell(0, 0).?.char.grapheme);
            try testing.expectEqualStrings("x", win.readCell(@intCast(cells + 1), 0).?.char.grapheme);
            for (0..cells) |col| {
                const style = win.readCell(@intCast(col), 0).?.style;
                try testing.expectEqual(theme.search_active, style.bg);
            }
            try testing.expectEqual(theme.markdown_bold, win.readCell(0, 0).?.style.fg);
            try testing.expect(win.readCell(0, 0).?.style.bold);
            inline for (std.meta.tags(card_mod.CardRole)) |role| {
                const is_draft = switch (role) {
                    .draft, .draft_reply, .outcome_unknown, .outcome_unknown_reply => true,
                    else => false,
                };
                const rows = try card_mod.project(a, body, .{ .owner = if (is_draft) .{ .draft = 1 } else .{ .comment = 1 }, .source = if (is_draft) .{ .draft = &draft } else .{ .comment = &comment }, .role = role, .header = "Ada", .content_width = cells + 3, .metrics = terminal_cell_metrics, .collapsed_rows = 0 });
                drawReviewCard(a, win, 1, rows[1], theme, .{});
                drawReviewCardSearchRange(win, 1, rows[1], .{ .visual_row = 1, .relation = .neutral, .source = ranges[0], .row = ranges[0], .active = true }, true, theme);
                try testing.expectEqualStrings(example.text, win.readCell(2, 1).?.char.grapheme);
                try testing.expectEqualStrings("x", win.readCell(@intCast(2 + cells + 1), 1).?.char.grapheme);
                for (2..2 + cells) |col| {
                    const style = win.readCell(@intCast(col), 1).?.style;
                    try testing.expectEqual(theme.search_active, style.bg);
                }
                try testing.expectEqual(theme.markdown_bold, win.readCell(2, 1).?.style.fg);
                try testing.expect(win.readCell(2, 1).?.style.bold);
            }
        }
    }
}

test "M23 tables Preview and ReviewCards share layouts and Theme styles as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "| **Name** | *State* |\n| :--- | ---: |\n| ~~Ada~~ | `Ready` |";
    const ready = std.mem.indexOf(u8, raw, "Ready").?;
    const ranges = [_]@import("search.zig").Range{.{ .start = ready, .end = ready + 5 }};
    const result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = raw,
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 3 } }, .ranges = @constCast(&ranges), .column = 14, .candidate_scalars = 5, .corpus_order = 0, .session_epoch = 1 },
    };
    for ([_]u16{ 40, 7 }) |width| {
        var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = width + 4, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        const preview = win.child(.{ .width = width });
        const card_mod = @import("review_card.zig");
        const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = raw };
        const rows = try card_mod.project(a, try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, raw)), .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = .comment, .header = "Ada", .content_width = width, .metrics = terminal_cell_metrics, .collapsed_rows = 0 });
        const expected: []const []const u8 = if (width == 40) &.{ "Name │ State", "─────┼──────", "Ada  │ Ready" } else &.{ "Name", "State", "Name: ", "Ada", "State: ", "Ready" };
        for (@import("theme.zig").builtins) |builtin| {
            const theme = builtin.value;
            drawReviewSearchPreview(a, preview, result, 0, theme, terminal_cell_metrics);
            for (expected, 0..) |text, row| {
                var iterator = std.unicode.Utf8View.initUnchecked(text).iterator();
                var col: u16 = 0;
                while (iterator.nextCodepointSlice()) |grapheme| : (col += 1) try testing.expectEqualStrings(grapheme, win.readCell(col, @intCast(row)).?.char.grapheme);
            }
            const state_row: u16 = if (width == 40) 0 else 1;
            const ada_row: u16 = if (width == 40) 2 else 3;
            const ready_row: u16 = if (width == 40) 2 else 5;
            const value_col: u16 = if (width == 40) 7 else 0;
            try testing.expect(win.readCell(0, 0).?.style.bold);
            try testing.expectEqual(theme.markdown_bold, win.readCell(0, 0).?.style.fg);
            try testing.expect(win.readCell(value_col, state_row).?.style.italic);
            try testing.expectEqual(theme.markdown_italic, win.readCell(value_col, state_row).?.style.fg);
            try testing.expect(win.readCell(0, ada_row).?.style.strikethrough);
            try expectComposedForeground(theme, theme.markdown_inline_code, win.readCell(value_col, ready_row).?.style);
            try testing.expectEqual(theme.search_active, win.readCell(value_col, ready_row).?.style.bg);
            if (width == 40) for (0..12) |col| {
                const divider = win.readCell(@intCast(col), 1).?;
                try testing.expect(divider.style.dim);
                try expectComposedForeground(theme, theme.gutter.fg, divider.style);
            };
            if (width == 40) for ([_]u16{ 0, 2 }) |row| {
                const divider = win.readCell(5, row).?;
                try testing.expect(divider.style.dim);
                try expectComposedForeground(theme, theme.gutter.fg, divider.style);
            };
            if (width == 7) try testing.expectEqual(theme.picker.bg, win.readCell(0, 4).?.style.bg);
            for (rows[1..], 0..) |card, row| drawReviewCard(a, win, @intCast(row), card, theme, .{});
            try testing.expectEqual(theme.markdown_inline_code, win.readCell(value_col + 4, ready_row).?.style.fg);
            drawReviewCardSearchRange(win, ready_row, rows[ready_row + 1], .{ .visual_row = ready_row, .relation = .neutral, .source = ranges[0], .row = ranges[0], .active = true }, true, theme);
            try testing.expectEqual(theme.search_active, win.readCell(value_col + 4, ready_row).?.style.bg);
        }
    }
}

test "M23 links highlight only the matched reference use in ReviewCards and Preview as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "[A][id] [B][id]\n\n[id]: /host";
    const use = [_]@import("search.zig").Range{.{ .start = 2, .end = 7 }};
    const definition = [_]@import("search.zig").Range{.{ .start = raw.len - 4, .end = raw.len }};
    const result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = raw,
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } }, .ranges = @constCast(&use), .definition_ranges = &definition, .column = 3, .candidate_scalars = 4, .corpus_order = 0, .session_epoch = 1 },
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
        try testing.expectEqualStrings("h", win.readCell(4, 0).?.char.grapheme);
        try testing.expectEqual(theme.search_active, win.readCell(4, 0).?.style.bg);
        try testing.expectEqualStrings("h", win.readCell(14, 0).?.char.grapheme);
        try testing.expectEqual(theme.cursorBg(theme.picker.bg), win.readCell(14, 0).?.style.bg);
        const card_mod = @import("review_card.zig");
        const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = raw };
        const rows = try card_mod.project(a, try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, raw)), .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = .comment, .header = "Ada", .content_width = 76, .metrics = terminal_cell_metrics, .collapsed_rows = 0 });
        drawReviewCard(a, win, 0, rows[1], theme, .{});
        const before = win.readCell(18, 0).?.style.bg;
        drawReviewCardSearchRange(win, 0, rows[1], .{ .visual_row = 0, .relation = .neutral, .source = use[0], .definition = definition[0], .row = use[0], .active = true }, true, theme);
        try testing.expectEqual(theme.search_active, win.readCell(8, 0).?.style.bg);
        try testing.expectEqual(before, win.readCell(18, 0).?.style.bg);
    }
}

test "M23 links Preview wraps full reference destinations and highlights only matched definition bytes as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "[***Docs***][id]\n\n[id]: ../abcdefgh \"Guide\"";
    const definition = std.mem.indexOf(u8, raw, "abcdefgh").?;
    const ranges = [_]@import("search.zig").Range{.{ .start = 11, .end = 15 }};
    const definition_ranges = [_]@import("search.zig").Range{.{ .start = definition + 2, .end = definition + 6 }};
    const result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = raw,
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } }, .ranges = @constCast(&ranges), .definition_ranges = &definition_ranges, .column = 12, .candidate_scalars = 4, .corpus_order = 0, .session_epoch = 1 },
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const expected = [_][]const u8{ "Docs ‹..", "/abcdefg", "h› \"Guid", "e\"" };
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
        for (expected, 0..) |text, row| {
            var iterator = std.unicode.Utf8View.initUnchecked(text).iterator();
            var col: u16 = 0;
            while (iterator.nextCodepointSlice()) |grapheme| : (col += 1) {
                try testing.expectEqualStrings(grapheme, win.readCell(col, @intCast(row)).?.char.grapheme);
            }
        }
        const label = win.readCell(0, 0).?.style;
        try testing.expect(label.bold and label.italic and label.ul_style == .single);
        try testing.expectEqual(theme.markdown_bold, label.fg);
        for (0..8) |col| {
            const style = win.readCell(@intCast(col), 1).?.style;
            try testing.expectEqual(if (col >= 3 and col < 7) theme.search_active else theme.cursorBg(theme.picker.bg), style.bg);
        }
    }
}

test "M23 links terminal hyperlinks retain complete destinations across wrapped ReviewCards and Preview" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const destination = "https://example.invalid/abcdefgh?first=one#fragment";
    const card_mod = @import("review_card.zig");
    for ([_][]const u8{
        "[***Docs***](" ++ destination ++ " \"Guide\") tail",
        "[***Docs***][id] tail\n\n[id]: " ++ destination ++ " \"Guide\"",
    }) |raw| {
        const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = raw };
        const result: presentation.ReviewSearchResult = .{
            .kind = "COMMENT",
            .source = "Ada",
            .body = raw,
            .scope = .review,
            .scope_state = .current,
            .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } }, .ranges = &.{}, .column = 0, .candidate_scalars = 0, .corpus_order = 0, .session_epoch = 1 },
        };
        for ([_]u16{ 12, 100 }) |width| {
            var screen = try vaxis.Screen.init(a, .{ .rows = 20, .cols = width, .x_pixel = 0, .y_pixel = 0 });
            defer screen.deinit(a);
            const win = headlessWindow(&screen);
            const rows = try card_mod.project(a, try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, raw)), .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = .comment, .header = "Ada", .content_width = width - 4, .metrics = terminal_cell_metrics, .collapsed_rows = 0 });
            var destination_rows: usize = 0;
            for (rows[1..]) |row| {
                drawReviewCard(a, win, 0, row, @import("theme.zig").dark, .{});
                var col: u16 = @intCast(row.contentColumn());
                var has_destination = false;
                for (row.segments) |segment| {
                    const cell = win.readCell(col, 0).?;
                    if (segment.marks.link_label or segment.marks.link_destination) {
                        try testing.expectEqualStrings(destination, cell.link.uri);
                        try testing.expectEqualStrings("id=bbr-comment-1-0", cell.link.params);
                    } else try testing.expectEqualStrings("", cell.link.uri);
                    has_destination = has_destination or segment.marks.link_destination;
                    col += @intCast(terminal_cell_metrics.width(segment.text));
                }
                destination_rows += @intFromBool(has_destination);
                try testing.expectEqualStrings("", win.readCell(0, 0).?.link.uri);
            }
            try testing.expect(destination_rows > if (width == 12) @as(usize, 1) else 0);
            drawReviewSearchPreview(a, win, result, 0, @import("theme.zig").dark, terminal_cell_metrics);
            try testing.expectEqualStrings(destination, win.readCell(0, 0).?.link.uri);
            const label = win.readCell(0, 0).?.style;
            try testing.expect(label.bold and label.italic and label.ul_style == .single);
        }
    }
}

test "M23 links terminal targets exclude relative destinations controls and unrelated cells" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var links: TerminalLinks = .{ .scratch = a, .owner = .{ .draft = 1 } };
    for ([_][]const u8{ "../relative", "#fragment", "https://example.invalid/\x1b]52;", "https://example.invalid/\x07", "https://example.invalid/\n", "https://example.invalid/\x7f", "https://example.invalid/space here" }, 0..) |destination, start| {
        try testing.expectEqualStrings("", links.get(.{ .destination = destination, .start = start }).uri);
    }
    const target: @import("review_body.zig").LinkTarget = .{ .destination = "https://example.invalid/path", .start = 99 };
    const first = links.get(target);
    try testing.expectEqualStrings(target.destination, first.uri);
    try testing.expectEqualStrings("id=bbr-draft-1-99", first.params);
    try testing.expectEqual(first.params.ptr, links.get(target).params.ptr);
    try testing.expectEqualStrings("", links.get(null).uri);
    links.owner = .{ .comment = 1 };
    links.start = null;
    try testing.expectEqualStrings("id=bbr-comment-1-99", links.get(target).params);

    const card_mod = @import("review_card.zig");
    for ([_][]const u8{
        "https://example.invalid/path tail",
        "![alt](https://example.invalid/path) tail",
        "| Item |\n| --- |\n| [docs](https://example.invalid/path) |",
        "`https://example.invalid/path` tail",
        "[docs](../relative) tail",
    }, 0..) |raw, index| {
        const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = raw };
        const rows = try card_mod.project(a, try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, raw)), .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = .comment, .header = "Ada", .content_width = 8, .metrics = terminal_cell_metrics, .collapsed_rows = 0 });
        var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 12, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        var linked_cells: usize = 0;
        for (rows) |row| {
            drawReviewCard(a, win, 0, row, @import("theme.zig").dark, .{});
            for (0..win.width) |col| {
                const cell = win.readCell(@intCast(col), 0).?;
                if (cell.link.uri.len > 0) {
                    linked_cells += 1;
                    try testing.expectEqualStrings(target.destination, cell.link.uri);
                }
            }
        }
        try testing.expectEqual(index < 3, linked_cells > 0);
    }
}

test "M23 literal code backgrounds follow block rectangles in Comments Drafts and Preview" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const card_mod = @import("review_card.zig");
    const raw = "before\n\n> ```text\n> a\tb\n>\n> 界\n> ```\n\nafter";
    const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = raw };
    const draft: bbr.review.Draft = .{ .local_id = 1, .kind = .comment, .body = raw };
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 32, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for ([_]bool{ false, true }) |is_draft| {
        const role: card_mod.CardRole = if (is_draft) .draft_reply else .comment_reply;
        const rows = try card_mod.project(a, try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, raw)), .{
            .owner = if (is_draft) .{ .draft = 1 } else .{ .comment = 1 },
            .source = if (is_draft) .{ .draft = &draft } else .{ .comment = &comment },
            .role = role,
            .header = "Ada",
            .content_width = 20,
            .metrics = terminal_cell_metrics,
            .collapsed_rows = 0,
            .indent = 7,
        });
        for (@import("theme.zig").builtins) |builtin| for ([_]bool{ false, true }) |focused| {
            const theme = if (focused) cursorRowTheme(builtin.value) else builtin.value;
            var code_rows: usize = 0;
            for (rows[1..], 0..) |card, row| {
                drawReviewCard(a, win, @intCast(row), card, theme, .{});
                const area = card.code_area;
                if (area) |rect| {
                    try testing.expectEqual(@as(usize, 2), rect.column);
                    try testing.expectEqual(@as(usize, 5), rect.width);
                    code_rows += 1;
                }
                for (0..win.width) |col| {
                    const inside = if (area) |rect| col >= card.contentColumn() + rect.column and col < card.contentColumn() + rect.column + rect.width else false;
                    const outside = col < card.indent or col > card.rightBorderColumn();
                    const expected = if (inside) theme.code_background else if (outside) theme.context.bg else theme.reviewCardStyle(role, .body, .{}).bg;
                    try testing.expectEqual(expected, win.readCell(@intCast(col), @intCast(row)).?.style.bg);
                }
            }
            try testing.expectEqual(@as(usize, 3), code_rows);
            const result: presentation.ReviewSearchResult = .{
                .kind = "COMMENT",
                .source = "Ada",
                .body = raw,
                .scope = .review,
                .scope_state = .current,
                .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } }, .ranges = &.{}, .column = 1, .candidate_scalars = 0, .corpus_order = 0, .session_epoch = 1 },
            };
            drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
            for (rows[1 .. rows.len - 1], 0..) |card, row| for (0..win.width) |col| {
                const inside = if (card.code_area) |rect| col >= rect.column and col < rect.column + rect.width else false;
                try testing.expectEqual(if (inside) theme.code_background else theme.picker.bg, win.readCell(@intCast(col), @intCast(row)).?.style.bg);
            };
        };
    }
}

test "M23 literal Preview shares code and Suggestion backgrounds and tab search cells" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 10, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for ([_][]const u8{ "```zig\r\na\tb  \r\n\n*x* :mask:\n```", "```suggestion\r\na\tb  \r\n\n*x* :mask:\n```" }, 0..) |raw, kind| {
        // Search ranges are offsets in the visible text, which has no CR.
        const tab = std.mem.indexOfScalar(u8, (try terminal_text.sanitize(a, raw)).visible, '\t').?;
        const ranges = [_]@import("search.zig").Range{.{ .start = tab, .end = tab + 1 }};
        const result: presentation.ReviewSearchResult = .{
            .kind = "COMMENT",
            .source = "Ada",
            .body = raw,
            .scope = .review,
            .scope_state = .current,
            .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 2 } }, .ranges = @constCast(&ranges), .column = 2, .candidate_scalars = 1, .corpus_order = 0, .session_epoch = 1 },
        };
        for (@import("theme.zig").builtins) |builtin| {
            const theme = builtin.value;
            drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
            const row: u16 = @intCast(kind * 2);
            const bg = if (kind == 0) theme.code_background else theme.suggestion.bg;
            const fg = theme.resolveStyle(.{ .fg = if (kind == 0) theme.context.fg else theme.suggestion.fg, .bg = theme.cursorBg(bg) }).fg;
            try testing.expectEqualStrings("a", win.readCell(0, row).?.char.grapheme);
            try testing.expectEqual(fg, win.readCell(0, row).?.style.fg);
            try testing.expectEqual(theme.cursorBg(bg), win.readCell(0, row).?.style.bg);
            for (1..4) |col| {
                try testing.expectEqualStrings(" ", win.readCell(@intCast(col), row).?.char.grapheme);
                try testing.expectEqual(theme.search_active, win.readCell(@intCast(col), row).?.style.bg);
                try testing.expectEqual(fg, win.readCell(@intCast(col), row).?.style.fg);
            }
            try testing.expectEqual(theme.cursorBg(bg), win.readCell(7, row).?.style.bg);
            try testing.expectEqual(bg, win.readCell(0, row + 1).?.style.bg);
            try testing.expectEqualStrings("*", win.readCell(0, row + 2).?.char.grapheme);
            try testing.expectEqualStrings(":", win.readCell(4, row + 2).?.char.grapheme);
        }
    }
}

test "M23 containers Preview keeps quote bars list styles and code tab search cells as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 10, .cols = 12, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const raw = "> - **item**\n>     ```zig\n>     a\tb\n>     ```\n>> _deep_";
    const tab = std.mem.indexOfScalar(u8, raw, '\t').?;
    const ranges = [_]@import("search.zig").Range{.{ .start = tab, .end = tab + 1 }};
    const result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = raw,
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 3 } }, .ranges = @constCast(&ranges), .column = 8, .candidate_scalars = 1, .corpus_order = 0, .session_epoch = 1 },
    };
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
        try testing.expectEqualStrings("│", win.readCell(0, 0).?.char.grapheme);
        try testing.expectEqualStrings("•", win.readCell(2, 0).?.char.grapheme);
        try testing.expectEqualStrings("i", win.readCell(4, 0).?.char.grapheme);
        try testing.expectEqual(theme.markdown_bold, win.readCell(4, 0).?.style.fg);
        try testing.expect(win.readCell(4, 0).?.style.bold);
        try testing.expectEqualStrings("a", win.readCell(4, 1).?.char.grapheme);
        for (5..8) |col| {
            const cell = win.readCell(@intCast(col), 1).?;
            try testing.expectEqualStrings(" ", cell.char.grapheme);
            try testing.expectEqual(theme.search_active, cell.style.bg);
            try expectComposedForeground(theme, theme.context.fg, cell.style);
        }
        try testing.expectEqual(theme.cursorBg(theme.picker.bg), win.readCell(0, 1).?.style.bg);
        try testing.expectEqualStrings("│", win.readCell(2, 2).?.char.grapheme);
        try testing.expectEqualStrings("d", win.readCell(4, 2).?.char.grapheme);
        try testing.expectEqual(theme.markdown_italic, win.readCell(4, 2).?.style.fg);
        try testing.expect(win.readCell(4, 2).?.style.italic);
    }
}

test "M23 inline Preview shows joined prose and Setext headings with every matched part styled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const ranges = [_]@import("search.zig").Range{.{ .start = 13, .end = 25 }};
    const result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = "Title\n=====\n\nfirst\nsecond",
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 4 } }, .ranges = @constCast(&ranges), .column = 1, .candidate_scalars = 12, .corpus_order = 0, .session_epoch = 1 },
    };
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
        try testing.expectEqualStrings("#", win.readCell(0, 0).?.char.grapheme);
        try testing.expect(win.readCell(0, 0).?.style.dim);
        try testing.expectEqual(theme.gutter.fg, win.readCell(0, 0).?.style.fg);
        try testing.expectEqualStrings(" ", win.readCell(1, 0).?.char.grapheme);
        try testing.expect(win.readCell(2, 0).?.style.bold);
        try testing.expectEqualStrings("f", win.readCell(0, 2).?.char.grapheme);
        try testing.expectEqualStrings("s", win.readCell(6, 2).?.char.grapheme);
        for (0..12) |col| try testing.expectEqual(theme.search_active, win.readCell(@intCast(col), 2).?.style.bg);
    }
}

test "M23 inline Review Search Preview shares Markdown styles, literal code, and authored tab matches in every Theme" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 6, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const ranges = [_]@import("search.zig").Range{.{ .start = 16, .end = 17 }};
    const result: presentation.ReviewSearchResult = .{
        .kind = "DRAFT",
        .source = "local",
        .body = "plain ***x*** `a\tb` ~~gone~~",
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .draft = 1 }, .logical_line = 1 } }, .ranges = @constCast(&ranges), .column = 17, .candidate_scalars = 1, .corpus_order = 0, .session_epoch = 1 },
    };
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
        try testing.expectEqualStrings("p", win.readCell(0, 0).?.char.grapheme);
        try testing.expect(!win.readCell(0, 0).?.style.bold);
        try testing.expectEqualStrings("x", win.readCell(6, 0).?.char.grapheme);
        try testing.expectEqual(theme.markdown_bold, win.readCell(6, 0).?.style.fg);
        try testing.expect(win.readCell(6, 0).?.style.bold and win.readCell(6, 0).?.style.italic);
        try testing.expectEqualStrings("a", win.readCell(8, 0).?.char.grapheme);
        for (9..12) |col| {
            const cell = win.readCell(@intCast(col), 0).?;
            try testing.expectEqualStrings(" ", cell.char.grapheme);
            try expectComposedForeground(theme, theme.markdown_inline_code, cell.style);
            try testing.expectEqual(theme.search_active, cell.style.bg);
            try testing.expect(!cell.style.bold);
        }
        try testing.expectEqualStrings("g", win.readCell(14, 0).?.char.grapheme);
        try testing.expect(win.readCell(14, 0).?.style.strikethrough);
        var fallback = terminal_cell_metrics;
        fallback.strikethrough_supported = false;
        drawReviewSearchPreview(a, win, result, 0, theme, fallback);
        try testing.expectEqualStrings("~", win.readCell(14, 0).?.char.grapheme);
        try testing.expectEqualStrings("g", win.readCell(16, 0).?.char.grapheme);
        try testing.expect(!win.readCell(16, 0).?.style.strikethrough);
    }
}

/// Draw the Composer as a centered modal: a header naming what's being authored,
/// the body typed so far (scrolled to the tail with a cursor block), and a hint
/// line. Borrowed text (the label, the body) outlives render via the composer's
/// own arena. `scratch` outlives render for the synthesized header/hint.
pub fn drawComposerProjection(scratch: std.mem.Allocator, win: Canvas, composer: presentation.ComposerProjection, theme: Theme) void {
    drawComposerText(scratch, win, composer.label, composer.body, composer.footer, composer.pending_external_edit, theme);
}

fn drawComposerText(scratch: std.mem.Allocator, win: Canvas, label: []const u8, body: []const u8, footer: ?[]const u8, pending: bool, theme: Theme) void {
    const rects = view_paint.paint(layouts.DialogSlot, layouts.dialog, layouts.composer, win, theme);
    if (rects.get(.surface).border.isEmpty()) return;
    const header = formatLabel(scratch, "✎ {s}", .{label}, "✎ compose");
    _ = childRect(win, rects.get(.header).content).printSegment(.{ .text = header, .style = theme.picker_query }, .{});
    _ = childRect(win, rects.get(.hint).content).printSegment(
        .{ .text = footer orelse if (pending) "External Edit in progress…" else "^D submit · ^E external · ^W del word · ^U del line · esc cancel", .style = theme.picker_query },
        .{},
    );

    // Split the body into lines, scroll so the tail (where the cursor is)
    // stays visible, and mark the end with a block.
    const body_win = childRect(win, rects.get(.body).content);
    const body_rows = body_win.height;

    var total: u16 = 1; // one line, plus one per newline
    for (body) |ch| {
        if (ch == '\n') total += 1;
    }
    const first_visible: u16 = if (total > body_rows) total - body_rows else 0;

    var li: u16 = 0;
    var out_row: u16 = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| : (li += 1) {
        if (li < first_visible) continue;
        if (out_row >= body_rows) break;
        const is_last = it.peek() == null;
        const text = if (is_last)
            formatLabel(scratch, "{s}▌", .{line}, line)
        else
            line;
        _ = body_win.printSegment(.{ .text = text, .style = theme.picker }, .{ .row_offset = out_row });
        out_row += 1;
    }
}

/// Draw the "Submitting review" progress modal over the viewer while a batch
/// runs (M10b). A small centered box: a title, an `n / total posted` line, and
/// a note that it can't be interrupted. `scratch` outlives render.
pub fn drawSubmit(scratch: std.mem.Allocator, win: Canvas, theme: Theme, seen: usize, total: usize) void {
    const rects = view_paint.paint(layouts.DialogSlot, layouts.dialog, layouts.submit_progress, win, theme);
    _ = childRect(win, rects.get(.header).content).printSegment(.{ .text = " Submitting review", .style = theme.picker_query }, .{});
    const line = formatLabel(scratch, "  {d} / {d} items", .{ seen, total }, "  submitting…");
    _ = childRect(win, rects.get(.body).content).printSegment(.{ .text = line, .style = theme.picker }, .{});
    _ = childRect(win, rects.get(.hint).content).printSegment(.{ .text = " publishing to Bitbucket…", .style = theme.picker_query }, .{});
}

/// Draw the finished-Submission result dialog (M10b): a title reflecting the
/// terminal state (submitted / aborted / stale) and the tallies, held up until
/// the reviewer dismisses it. Takes over from `drawSubmit` when the batch ends.
pub fn drawSubmitResult(
    scratch: std.mem.Allocator,
    win: Canvas,
    theme: Theme,
    posted: usize,
    failed: usize,
    skipped: usize,
    aborted: ?[]const u8,
    stale: bool,
) void {
    const rects = view_paint.paint(layouts.DialogSlot, layouts.dialog, layouts.submit_result, win, theme);
    const title: []const u8 = if (stale)
        " Submit refused — PR moved"
    else if (aborted != null)
        " Submit aborted"
    else if (failed > 0 or skipped > 0)
        " Submission completed with issues"
    else
        " Review submitted";
    _ = childRect(win, rects.get(.header).content).printSegment(.{ .text = title, .style = theme.picker_query }, .{});
    const line: []const u8 = if (stale)
        "  reopen the PR before submitting"
    else if (aborted) |name|
        formatLabel(scratch, "  {s} — all kept pending", .{name}, "  aborted")
    else
        formatLabel(scratch, "  {d} posted · {d} failed · {d} skipped", .{ posted, failed, skipped }, "  done");
    _ = childRect(win, rects.get(.body).content).printSegment(.{ .text = line, .style = theme.picker }, .{});
    _ = childRect(win, rects.get(.hint).content).printSegment(.{ .text = " press any key to dismiss", .style = theme.picker_query }, .{});
}

/// Draw one dependency-tree Overlay for both live progress and terminal
/// inspection. Every state and consequence is textual; styles only reinforce
/// information already present in the row and detail region.
pub fn drawSubmissionTree(
    scratch: std.mem.Allocator,
    win: Canvas,
    theme: Theme,
    tree: @import("presentation.zig").SubmissionTreeProjection,
) void {
    const rects = view_paint.paint(layouts.SubmissionSlot, layouts.submission, {}, win, theme);
    const title = formatLabel(scratch, " Submission for {s}#{d}", .{ tree.key.repository(), tree.key.pull_request_id }, " Submission");
    _ = childRect(win, rects.get(.title).content).printSegment(.{ .text = title, .style = theme.picker_query }, .{});
    const summary = formatLabel(scratch, " {d} posted | {d} failed | {d} skipped | {d} outcome unknown", .{
        tree.posted,
        tree.failed,
        tree.skipped,
        tree.outcome_unknown,
    }, " Submission progress");
    _ = childRect(win, rects.get(.summary).content).printSegment(.{ .text = summary, .style = theme.picker }, .{});

    const items = childRect(win, rects.get(.items).content);
    const list_height = items.height;
    const selected: u16 = @intCast(@min(tree.selected, std.math.maxInt(u16)));
    const top: usize = if (selected >= list_height and list_height > 0) selected - list_height + 1 else 0;
    var item_row: u16 = 0;
    var index = top;
    while (index < tree.items.len and item_row < list_height) : ({
        index += 1;
        item_row += 1;
    }) {
        const item = tree.items[index];
        var body = std.mem.trim(u8, item.body, " \t\r\n");
        if (std.mem.indexOfScalar(u8, body, '\n')) |newline| body = body[0..newline];
        const indent = tryIndent(scratch, item.depth);
        const text = formatLabel(scratch, "{s}{s}Draft #{d} [{s}] {s} - {s}", .{
            if (index == tree.selected) "> " else "  ",
            indent,
            item.temp_id,
            submissionStateText(item.state),
            item.context,
            body,
        }, "Draft");
        const style = if (index == tree.selected) theme.picker_selected else if (item.state == .outcome_unknown) theme.outcome_unknown else theme.picker;
        fillRow(items, item_row, style);
        _ = items.printSegment(.{ .text = text, .style = style }, .{ .row_offset = item_row });
    }

    if (tree.selectedItem()) |item| drawSubmissionDetail(scratch, childRect(win, rects.get(.detail).content), theme, tree, item);
}

fn tryIndent(scratch: std.mem.Allocator, depth: usize) []const u8 {
    const amount = @min(depth * 2, 20);
    const result = scratch.alloc(u8, amount) catch |err| switch (err) {
        error.OutOfMemory => return "",
    };
    @memset(result, ' ');
    return result;
}

fn submissionStateText(state: @import("presentation.zig").SubmissionItemState) []const u8 {
    return switch (state) {
        .queued => "queued",
        .posting => "posting",
        .waiting_to_retry => "waiting to retry",
        .checking_publication => "checking publication",
        .persisting => "persisting",
        .posted => "posted",
        .failed => "failed",
        .skipped => "skipped",
        .outcome_unknown => "outcome unknown",
    };
}

fn drawSubmissionDetail(
    scratch: std.mem.Allocator,
    detail: Canvas,
    theme: Theme,
    tree: @import("presentation.zig").SubmissionTreeProjection,
    item: @import("presentation.zig").SubmissionItemProjection,
) void {
    if (detail.height == 0) return;
    fillRow(detail, 0, theme.picker_query);
    const identity = formatLabel(scratch, " Draft #{d}: {s}; {d} Reply descendant(s)", .{ item.temp_id, item.context, item.reply_descendants }, " Draft detail");
    _ = detail.printSegment(.{ .text = identity, .style = theme.picker_query }, .{});
    var row: u16 = 1;
    if (tree.stale_repair) |stale| if (row < detail.height) {
        const source = formatLabel(scratch, " Stale repair: loaded {s}; observed {s}; {s}", .{
            stale.loaded_source_commit,
            stale.observed_source_commit,
            if (stale.reloaded) "reloaded - repair this scope before retry" else "R reload PullRequest; no submit-anyway",
        }, " Stale repair required");
        _ = detail.printSegment(.{ .text = source, .style = theme.outcome_unknown }, .{ .row_offset = row });
        row += 1;
    };
    if (row < detail.height) {
        const reason = if (item.reason) |err|
            formatLabel(scratch, " Reason: {s}", .{@errorName(err)}, " Reason unavailable")
        else if (item.blocking_ancestor) |ancestor|
            formatLabel(scratch, " Blocked by nearest ancestor Draft #{d}; no independent retry", .{ancestor}, " Blocked by ancestor")
        else if (item.state == .outcome_unknown)
            " outcome unknown - resolve before editing"
        else
            " Reason: none";
        _ = detail.printSegment(.{ .text = reason, .style = if (item.state == .outcome_unknown) theme.outcome_unknown else theme.picker }, .{ .row_offset = row });
        row += 1;
    }
    if (row < detail.height) {
        const attempts = formatLabel(scratch, " Attempts: POST {d}/{d}; publication checks {d}/{d}", .{
            item.post_attempts,
            bbr.review.submission.max_attempts,
            item.publication_checks,
            bbr.review.submission.max_attempts,
        }, " Attempts unavailable");
        _ = detail.printSegment(.{ .text = attempts, .style = theme.picker }, .{ .row_offset = row });
        row += 1;
    }
    if (row < detail.height) {
        const delay = if (item.retry) |retry| formatLabel(scratch, " Static delay: local {d}ms; server {s}; effective {d}ms", .{
            retry.local_delay_ms,
            if (retry.server_delay_ms) |server| formatLabel(scratch, "{d}ms", .{server}, "set") else "none",
            retry.effective_delay_ms,
        }, " Static delay unavailable") else " Static delay: none";
        _ = detail.printSegment(.{ .text = delay, .style = theme.picker }, .{ .row_offset = row });
        row += 1;
    }
    if (row < detail.height) {
        fillRow(detail, row, theme.picker_query);
        const footer: []const u8 = if (tree.completion == null)
            " In progress; A abandons recovered ambiguity only"
        else if (item.retry_eligible)
            " ⏎ jump | e edit | a re-anchor | D delete | X retry subtree | Esc dismiss"
        else if (item.repair_eligible)
            " ⏎ jump | e edit | a re-anchor | D delete | R reload | repair first"
        else if (item.state == .outcome_unknown)
            " ⏎ jump | L link Comment | U confirm not published | A decide later"
        else if (item.state == .posted)
            " ⏎ jump | Posted items are never retryable | Esc dismiss"
        else if (item.state == .skipped)
            " ⏎ jump | Repair or retry its blocking ancestor | Esc dismiss"
        else
            " j/k select | ⏎ jump | Esc dismiss";
        _ = detail.printSegment(.{ .text = footer, .style = theme.picker_query }, .{ .row_offset = row });
    }
}

fn helpEntry(scratch: std.mem.Allocator, entry: help_mod.Entry, availability: presentation.ActionAvailability) struct { text: []const u8, available: bool } {
    var result: struct { text: []const u8, available: bool } = .{ .text = entry.description, .available = true };
    if (entry.action) |action| {
        result.available = availability.available(action);
        if (sourceRefusalLabel(availability, action)) |label|
            result.text = formatLabel(scratch, "{s} ({s})", .{ entry.description, label }, entry.description);
    }
    return .{ .text = result.text, .available = result.available };
}

fn sourceRefusalLabel(availability: presentation.ActionAvailability, action: keymap.Action) ?[]const u8 {
    return switch (action) {
        .select_old_version => if (!availability.old_version) "old File version absent" else null,
        .select_new_version => if (!availability.new_version) "new File version absent" else null,
        .yank => if (availability.yank_refusal) |refusal| switch (refusal) {
            .no_source => "no copyable text",
            .no_body => "no authored body",
            .opposite_version => "opposite Selected Version",
            .selected_content_unavailable => if (availability.selected_version == .old) "old content unavailable" else "new content unavailable",
        } else null,
        .inline_comment => if (availability.inline_comment_refusal) |refusal| switch (refusal) {
            .no_source => "no source",
            .selected_content_unavailable => if (availability.selected_version == .old) "old content unavailable" else "new content unavailable",
            .not_hunk_line => "not a Hunk Line",
            .opposite_version => "opposite File version",
        } else null,
        .suggest => if (availability.suggestion_refusal) |refusal| switch (refusal) {
            .no_source => "no source",
            .selected_content_unavailable => if (availability.selected_version == .old) "old content unavailable" else "new content unavailable",
            .not_hunk_line => "not a Hunk Line",
            .opposite_version => "opposite File version",
            .old_version => "requires new File version",
        } else null,
        else => null,
    };
}

/// The cells between the key column and the description column.
const help_key_gap: u16 = 3;
/// The widest key column. A longer key list pushes only its own description.
const help_key_column_max: u16 = help_mod.key_column_max;

/// A key label that fits `width` cells. Help continues a long chord list on
/// more lines, so only one chord wider than the column ends in `…`. Its
/// description keeps the shared column.
fn fitHelpKeys(scratch: std.mem.Allocator, keys: []const u8, width: u16) []const u8 {
    if (terminal_text.width(keys) <= width) return keys;
    var end: usize = 0;
    var cells: usize = 0;
    while (end < keys.len) {
        const next = terminal_cell_metrics.next(keys[end..]);
        if (next.byte_len == 0 or cells + next.cell_width + 1 > width) break;
        cells += next.cell_width;
        end += next.byte_len;
    }
    return formatLabel(scratch, "{s}…", .{keys[0..end]}, keys[0..end]);
}

pub fn drawHelp(scratch: std.mem.Allocator, win: Canvas, theme: Theme, help: help_mod.View, availability: presentation.ActionAvailability) void {
    const rows = help.lines;
    var params = help.layout();
    const offset = (frame_mod.helpOverlayTarget(.{ .cols = win.width, .rows = win.height }, params) orelse return).help.?.offset;
    params.scroll.offset = offset;
    const rects = view_paint.paint(layouts.HelpSlot, layouts.help, params, win, theme);
    if (rects.get(.surface).border.isEmpty()) return;

    switch (help.query) {
        .none => {},
        .input, .kept => |text| {
            const query_win = childRect(win, rects.get(.query).content);
            const query = formatLabel(scratch, "/{s}{s}", .{ text, if (help.query == .input) "▏" else "" }, text);
            var start: usize = 0;
            while (start < query.len and query_win.textWidth(query[start..]) > query_win.width) start += terminal_cell_metrics.next(query[start..]).byte_len;
            _ = query_win.printSegment(.{ .text = query[start..], .style = theme.picker_query }, .{});
        },
    }

    var key_column: u16 = 0;
    for (rows) |line| if (line == .entry) {
        key_column = @max(key_column, @as(u16, @intCast(@min(terminal_text.width(line.entry.keys), help_key_column_max))));
    };
    const indent: u16 = 1;
    const body = childRect(win, rects.get(.body).content);
    for (rows[offset..], 0..) |line, index| {
        if (index >= body.height) break;
        const line_row: u16 = @intCast(index);
        switch (line) {
            .blank => {},
            .no_matches => _ = body.printSegment(.{ .text = "No matches", .style = theme.gutter }, .{ .row_offset = line_row }),
            .heading => |title| _ = body.printSegment(.{ .text = title, .style = theme.picker_query }, .{ .row_offset = line_row }),
            .entry => |entry| {
                const row = helpEntry(scratch, entry, availability);
                var key_style = if (row.available) theme.helpKeyStyle() else theme.gutter;
                key_style.bold = true;
                const keys = fitHelpKeys(scratch, entry.keys, key_column);
                _ = body.printSegment(.{ .text = keys, .style = key_style }, .{ .row_offset = line_row, .col_offset = indent });
                if (entry.continued) continue;
                const description_column = indent + key_column + help_key_gap;
                _ = body.printSegment(.{ .text = row.text, .style = if (row.available) theme.picker else theme.gutter }, .{ .row_offset = line_row, .col_offset = description_column });
            },
        }
    }
    const hint = switch (help.query) {
        .input => " Enter keeps filter · Esc restores · ⌫ ctrl-w ctrl-u erase",
        .kept => " / search · Esc clears filter · j k scroll · g G top / bottom",
        .none => " / search · j k scroll · ctrl-d ctrl-u half page · other key closes",
    };
    _ = childRect(win, rects.get(.hint).content).printSegment(.{ .text = hint, .style = theme.picker_query }, .{});
}

/// The Browser. view_paint.zig paints its Pane, Title, and scroll bar, and
/// this paints only the Browser Entries into the content rect.
pub fn drawBrowser(scratch: std.mem.Allocator, win: Canvas, projection: browser.Projection, theme: Theme) void {
    win.clear();
    const rects = view_paint.paint(layouts.BrowserSlot, layouts.browser, layouts.Browser{
        .title = projection.workspace,
        .scroll = .{ .total = projection.entries.len, .offset = projection.scroll },
    }, win, theme);
    const content = childRect(win, rects.get(.browser_entries).content);
    var row: u16 = 0;
    while (row < content.height) : (row += 1) {
        const index = projection.scroll + row;
        if (index >= projection.entries.len) break;
        const style = if (projection.cursor == index) theme.sidebar_selected else theme.sidebar_item;
        fillRow(content, row, style);
        const entry = projection.entries[index];
        switch (entry) {
            .repository => |node| drawBrowserRepository(scratch, content, row, projection.nodes[node], style),
            .pull_request => |pr| {
                const cached = projection.nodes[pr.repository].pull_requests.settled.fromCache();
                drawBrowserPullRequest(scratch, content, row, projection.pullRequest(entry).?, if (cached) dimmed(style) else style);
            },
            .message => |message| drawBrowserMessage(scratch, content, row, message, style),
        }
    }
}

const BrowserPart = struct {
    text: []const u8,
    style: vaxis.Style,
    /// The one part that shrinks, with `…`, when the row does not fit.
    flexible: bool = false,
};

fn dimmed(style: vaxis.Style) vaxis.Style {
    var result = style;
    result.dim = true;
    return result;
}

fn drawBrowserRepository(scratch: std.mem.Allocator, win: Canvas, row: u16, node: browser.RepositoryNode, style: vaxis.Style) void {
    const date_buf = scratch.create([10]u8) catch |err| switch (err) {
        error.OutOfMemory => return,
    };
    const date = browser.formatDate(date_buf, node.summary.updated_on) orelse "";
    const count = if (node.count()) |n| std.fmt.allocPrint(scratch, "{d}", .{n}) catch |err| switch (err) {
        error.OutOfMemory => "?",
    } else "?";
    const count_style = if (node.pull_requests.settled.fromCache()) dimmed(style) else style;
    const differs = !std.mem.eql(u8, node.summary.name, node.summary.slug);
    drawBrowserParts(scratch, win, row, 0, &.{
        .{ .text = if (node.expanded) "▾ " else "▸ ", .style = style },
        .{ .text = node.summary.name, .style = style, .flexible = true },
        .{ .text = if (differs) "  " else "", .style = style },
        .{ .text = if (differs) node.summary.slug else "", .style = dimmed(style) },
    }, &.{
        .{ .text = date, .style = style },
        .{ .text = "  ", .style = style },
        .{ .text = count, .style = count_style },
    });
}

fn drawBrowserPullRequest(scratch: std.mem.Allocator, win: Canvas, row: u16, pr: browser.PullRequestSummary, style: vaxis.Style) void {
    const date_buf = scratch.create([10]u8) catch |err| switch (err) {
        error.OutOfMemory => return,
    };
    const date = browser.formatDate(date_buf, pr.updated_on) orelse "";
    const right = std.fmt.allocPrint(scratch, "{s}  {s}  {s} → {s}  ✓{d} ✗{d}", .{
        pr.author_display_name,
        date,
        pr.source_branch,
        pr.destination_branch,
        pr.approval_count,
        pr.changes_requested_count,
    }) catch |err| switch (err) {
        error.OutOfMemory => return,
    };
    drawBrowserParts(scratch, win, row, 2, &.{
        .{ .text = std.fmt.allocPrint(scratch, "#{d} ", .{pr.id}) catch |err| switch (err) {
            error.OutOfMemory => return,
        }, .style = style },
        .{ .text = pr.title, .style = style, .flexible = true },
    }, &.{.{ .text = right, .style = style }});
}

fn drawBrowserMessage(scratch: std.mem.Allocator, win: Canvas, row: u16, message: browser.Message, style: vaxis.Style) void {
    const indent: u16, const text: []const u8 = switch (message) {
        .loading_repositories => .{ 0, "Loading Repositories…" },
        .repositories_failed => |reason| .{ 0, std.fmt.allocPrint(scratch, "Repositories not loaded: {s}", .{@errorName(reason)}) catch |err| switch (err) {
            error.OutOfMemory => "Repositories not loaded",
        } },
        .no_repositories => .{ 0, "No Repositories in this Workspace" },
        .loading_pull_requests => .{ 2, "Loading PullRequests…" },
        .pull_requests_failed => |failed| .{ 2, std.fmt.allocPrint(scratch, "PullRequests not loaded: {s}", .{@errorName(failed.reason)}) catch |err| switch (err) {
            error.OutOfMemory => "PullRequests not loaded",
        } },
        .no_pull_requests => .{ 2, "No open PullRequests" },
    };
    drawBrowserParts(scratch, win, row, indent, &.{.{ .text = text, .style = dimmed(style), .flexible = true }}, &.{});
}

const browser_min_title = 8;

/// Paints `left` from `indent` and `right` against the right edge, one cell
/// apart at least. The flexible part shrinks first.
fn drawBrowserParts(scratch: std.mem.Allocator, win: Canvas, row: u16, indent: u16, left: []const BrowserPart, right: []const BrowserPart) void {
    var fixed: usize = indent;
    for (left) |part| if (!part.flexible) {
        fixed += vaxis.gwidth.gwidth(part.text, .unicode);
    };
    var right_width: usize = 0;
    for (right) |part| right_width += vaxis.gwidth.gwidth(part.text, .unicode);
    var wanted: usize = 0;
    for (left) |part| if (part.flexible) {
        wanted += vaxis.gwidth.gwidth(part.text, .unicode);
    };
    // The right parts give way when they would leave the flexible part fewer
    // than browser_min_title cells, so a long Branch never hides the title.
    if (right_width > 0 and @as(usize, win.width) -| (fixed + right_width + 1) < @min(wanted, browser_min_title)) right_width = 0;
    if (right_width > 0) fixed += right_width + 1;
    const flexible_width = @as(usize, win.width) -| fixed;
    var col: u16 = indent;
    for (left) |part| {
        if (col >= win.width) break;
        const text = if (part.flexible) fitText(scratch, part.text, flexible_width) else part.text;
        col = win.printSegment(.{ .text = text, .style = part.style }, .{ .row_offset = row, .col_offset = col }).col;
    }
    if (right_width == 0 or right_width + 1 > win.width -| col) return;
    col = win.width - @as(u16, @intCast(right_width));
    for (right) |part| col = win.printSegment(.{ .text = part.text, .style = part.style }, .{ .row_offset = row, .col_offset = col }).col;
}

/// `text` cut to `width` cells, ending in `…` when it had to be cut.
fn fitText(scratch: std.mem.Allocator, text: []const u8, width: usize) []const u8 {
    if (vaxis.gwidth.gwidth(text, .unicode) <= width) return text;
    if (width == 0) return "";
    var end: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepointSlice()) |codepoint| {
        const next = end + codepoint.len;
        if (vaxis.gwidth.gwidth(text[0..next], .unicode) + 1 > width) break;
        end = next;
    }
    return std.fmt.allocPrint(scratch, "{s}…", .{text[0..end]}) catch |err| switch (err) {
        error.OutOfMemory => "…",
    };
}

/// The boot/switch frame shown until a Session arrives: a centered floating
/// "Loading PR #N…" dialog (or the error, if the fetch failed), over a cleared
/// backdrop. `scratch` outlives render for the synthesized text.
pub fn drawLoading(scratch: std.mem.Allocator, win: Canvas, id: ?u64, theme: Theme, status_msg: ?[]const u8) void {
    if (win.height == 0 or win.width == 0) return;
    // Blank the whole window first: on a switch the previous viewer frame is
    // still in the screen buffer behind the dialog.
    win.clear();
    const rects = view_paint.paint(layouts.LoadingSlot, layouts.loading, {}, win, theme);
    const text: []const u8 = if (status_msg) |m|
        if (id) |pr_id| formatLabel(scratch, " PR #{d}: {s}", .{ pr_id, m }, m) else m
    else if (id) |pr_id|
        formatLabel(scratch, " Loading PR #{d}…", .{pr_id}, "Loading…")
    else
        " Loading local review…";
    _ = childRect(win, rects.get(.line).content).printSegment(.{ .text = text, .style = theme.picker_query }, .{});
}

/// The Detecting Frame: the loading dialog that names the current branch
/// while Startup Detection lists the AdjacentPullRequests.
pub fn drawDetecting(scratch: std.mem.Allocator, win: Canvas, branch: []const u8, theme: Theme) void {
    if (win.height == 0 or win.width == 0) return;
    win.clear();
    const rects = view_paint.paint(layouts.LoadingSlot, layouts.loading, {}, win, theme);
    const text = std.fmt.allocPrint(scratch, " Detecting PR for {s}…", .{branch}) catch |err| switch (err) {
        error.OutOfMemory => " Detecting PR…",
    };
    _ = childRect(win, rects.get(.line).content).printSegment(.{ .text = text, .style = theme.picker_query }, .{});
}

fn drawUnifiedGutter(win: Canvas, row: u16, old_no: ?u32, new_no: ?u32, style: vaxis.Style) void {
    var text: [32]u8 = undefined;
    var length = formatNumCol(&text, old_no);
    text[length] = ' ';
    length += 1;
    length += formatNumCol(text[length..], new_no);
    text[length] = ' ';
    paintStaticDigits(win, row, text[0 .. length + 1], style);
}

const anchor_cols: u16 = @intCast(@import("frame.zig").anchor_cols);

fn drawSideGutter(win: Canvas, row: u16, no: ?u32, style: vaxis.Style) void {
    var text: [16]u8 = undefined;
    const length = formatNumCol(&text, no);
    paintStaticDigits(win, row, text[0..length], style);
}

fn formatNumCol(output: []u8, no: ?u32) usize {
    if (no) |number| return (std.fmt.bufPrint(output, "{d: >4}", .{number}) catch |err| switch (err) {
        error.NoSpaceLeft => return 0,
    }).len;
    @memcpy(output[0..4], "    ");
    return 4;
}

fn paintStaticDigits(win: Canvas, row: u16, text: []const u8, style: vaxis.Style) void {
    for (text, anchor_cols..) |byte, column| {
        if (column >= win.width) break;
        win.writeCell(@intCast(column), row, .{ .char = .{ .grapheme = digitGlyph(byte), .width = 1 }, .style = style });
    }
}

fn digitGlyph(byte: u8) []const u8 {
    return switch (byte) {
        '0' => "0",
        '1' => "1",
        '2' => "2",
        '3' => "3",
        '4' => "4",
        '5' => "5",
        '6' => "6",
        '7' => "7",
        '8' => "8",
        '9' => "9",
        else => " ",
    };
}

fn fillRow(win: Canvas, row: u16, style: vaxis.Style) void {
    win.child(.{ .y_off = row, .height = 1 }).fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
}

// ---------------------------------------------------------------------------
// Tests — headless: draw onto an in-memory Screen and read cells back.
// ---------------------------------------------------------------------------
const testing = std.testing;

const Screen = @import("vaxis").Screen;

/// Build a detached root Window over an allocated Screen — no tty required.
fn headlessWindow(screen: *vaxis.Screen) Canvas {
    return Canvas.init(.{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = screen,
    });
}

fn expectScreenText(win: Canvas, row: u16, expected: []const u8) !void {
    for (expected, 0..) |char, col| {
        const cell = win.readCell(@intCast(col), row) orelse return error.MissingCell;
        try testing.expectEqualStrings(&.{char}, cell.char.grapheme);
    }
}

test "M21 authored Overlay renders ranked rows and matched Preview in landscape and portrait" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const search = @import("search.zig");
    const ranges = [_]search.Range{.{ .start = 7, .end = 13 }};
    const occurrence: search.Occurrence = .{
        .location = .{ .review_body = .{ .owner = .{ .comment = 42 }, .logical_line = 2 } },
        .ranges = @constCast(&ranges),
        .column = 1,
        .candidate_scalars = 6,
        .corpus_order = 0,
        .session_epoch = 1,
    };
    const result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = "before\nneedle after\nlater",
        .scope = .review,
        .scope_state = .current,
        .occurrence = occurrence,
    };
    inline for (.{ @as(u16, 100), @as(u16, 20) }) |cols| {
        var screen = try vaxis.Screen.init(a, .{ .rows = 26, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        const geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = cols, .rows = 26 }).?;
        drawReviewSearch(a, win, .{
            .query = "need",
            .occurrences = &.{occurrence},
            .results = &.{result},
            .candidate_count = 3,
            .selected = 0,
            .list_scroll = 0,
            .list_total = 1,
            .preview_scroll = 0,
            .pending = false,
            .geometry = geometry,
        }, theme_dark);
        const list = childRect(win, geometry.list);
        const preview = childRect(win, geometry.preview);
        const input = childRect(win, .{ .x = geometry.rect.x + 1, .y = geometry.rect.y + 1, .width = geometry.rect.width - 2, .height = 1 });
        const header = childRect(win, geometry.header);
        try testing.expectEqual(theme_dark.context.bg, input.readCell(0, 0).?.style.bg);
        try testing.expectEqual(theme_dark.context.bg, input.readCell(2, 0).?.style.bg);
        try testing.expectEqual(theme_dark.context.bg, header.readCell(0, 0).?.style.bg);
        try testing.expectEqual(theme_dark.context.bg, header.readCell(header.width - 1, 0).?.style.bg);
        try testing.expectEqualStrings("▸", list.readCell(0, 0).?.char.grapheme);
        try testing.expectEqualStrings("b", preview.readCell(0, 0).?.char.grapheme);
        try testing.expect(geometry.landscape == (cols == 100));
        try testing.expectEqualStrings("n", preview.readCell(7, 0).?.char.grapheme);
        try testing.expectEqual(theme_dark.search_active, preview.readCell(7, 0).?.style.bg);
        if (cols == 20) try testing.expectEqualStrings("├", win.readCell(geometry.body.x, geometry.divider).?.char.grapheme);
    }
}

test "M23 acceptance Review Search waits for geometry that fits after a terminal shrink" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 54, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    win.fill(.{ .char = .{ .grapheme = ".", .width = 1 }, .style = theme_dark.context });
    const ranges = [_]@import("search.zig").Range{.{ .start = 0, .end = 12 }};
    const occurrence: @import("search.zig").Occurrence = .{
        .location = .{ .review_body = .{ .owner = .{ .draft = 41 }, .logical_line = 1 } },
        .ranges = @constCast(&ranges),
        .column = 1,
        .candidate_scalars = 12,
        .corpus_order = 0,
        .session_epoch = 1,
    };
    const result: presentation.ReviewSearchResult = .{
        .kind = "DRAFT",
        .source = "local #41",
        .body = "first\nsecond\n\nhidden tail",
        .scope = .review,
        .scope_state = .current,
        .occurrence = occurrence,
    };
    var projection: presentation.ReviewSearchProjection = .{
        .query = "first second",
        .occurrences = &.{occurrence},
        .results = &.{result},
        .candidate_count = 1,
        .selected = 0,
        .list_scroll = 0,
        .list_total = 1,
        .preview_scroll = 0,
        .pending = false,
        .geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = 150, .rows = 54 }).?,
    };
    drawReviewSearch(a, win, projection, theme_dark);
    for (0..win.height) |row| for (0..win.width) |col| {
        try testing.expectEqualStrings(".", win.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
    };
    projection.geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = 40, .rows = 54 }).?;
    drawReviewSearch(a, win, projection, theme_dark);
    const list = childRect(win, projection.geometry.list);
    const preview = childRect(win, projection.geometry.preview);
    try testing.expectEqualStrings("▸", list.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("f", preview.readCell(0, 0).?.char.grapheme);
}

test "M21 authored source Preview shows exact ranges, version states, horizontal scroll, and reacquisition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const search = @import("search.zig");
    const ranges = [_]search.Range{.{ .start = 4, .end = 10 }};
    const occurrence: search.Occurrence = .{
        .location = .{ .source = .{ .file_index = 0, .relation = .new, .old_path = "src/a.txt", .new_path = "src/a.txt", .new_line = 2 } },
        .ranges = @constCast(&ranges),
        .column = 5,
        .candidate_scalars = 11,
        .corpus_order = 0,
        .session_epoch = 1,
    };
    const result: presentation.ReviewSearchResult = .{ .kind = "SOURCE", .source = "File", .body = "", .scope = .review, .scope_state = null, .occurrence = occurrence };
    const spans = [_]bbr.highlight.Span{
        .{ .line = 1, .start = 0, .end = 6, .capture = bbr.highlight.Capture.init(0, "comment") },
        .{ .line = 2, .start = 4, .end = 7, .capture = bbr.highlight.Capture.init(1, "keyword") },
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = 100, .rows = 24 }).?;
    const base: presentation.ReviewSearchProjection = .{
        .query = "needle",
        .occurrences = &.{occurrence},
        .results = &.{result},
        .candidate_count = 2,
        .selected = 0,
        .list_scroll = 0,
        .list_total = 1,
        .preview_scroll = 0,
        .pending = false,
        .geometry = geometry,
        .source_preview = .{ .old = .{ .binary = 12 }, .new = .{ .content = .{ .blob = "before\nxxxxneedle after\n", .highlighting = .{ .ready = .{ .spans = &spans } } } } },
    };
    drawReviewSearch(a, win, base, theme_dark);
    const preview = childRect(win, geometry.preview);
    const header = childRect(win, geometry.header);
    try testing.expectEqual(theme_dark.picker.bg, header.readCell(0, 0).?.style.bg);
    try testing.expectEqual(theme_dark.picker.bg, header.readCell(header.width - 1, 0).?.style.bg);
    try testing.expectEqualStrings("x", preview.readCell(0, 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.syntax_comment, preview.readCell(0, 0).?.style.fg);
    try testing.expectEqual(theme_dark.search_active, preview.readCell(4, 1).?.style.bg);
    try testing.expectEqual(theme_dark.syntax_keyword, preview.readCell(4, 1).?.style.fg);
    try testing.expect(!std.meta.eql(preview.readCell(0, 1).?.style.fg, theme_dark.syntax_keyword));
    try testing.expectEqual(theme_dark.search_active, preview.readCell(8, 1).?.style.bg);
    try testing.expect(!std.meta.eql(preview.readCell(8, 1).?.style.fg, theme_dark.syntax_keyword));
    var horizontal = base;
    horizontal.preview_horizontal = 4;
    drawReviewSearch(a, win, horizontal, theme_dark);
    try testing.expectEqualStrings("n", preview.readCell(0, 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.search_active, preview.readCell(0, 1).?.style.bg);
    try testing.expectEqual(theme_dark.syntax_keyword, preview.readCell(0, 1).?.style.fg);
    var evicted = base;
    evicted.source_preview = .{ .old = .{ .binary = 12 }, .new = .pending };
    drawReviewSearch(a, win, evicted, theme_dark);
    try testing.expectEqualStrings("R", preview.readCell(0, 0).?.char.grapheme);
}

test "M23 acceptance Preview line tint preserves query contrast for source Comments and Drafts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const search = @import("search.zig");
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 48, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const source_ranges = [_]search.Range{.{ .start = 6, .end = 12 }};
    const source_result: presentation.ReviewSearchResult = .{
        .kind = "SOURCE",
        .source = "File",
        .body = "",
        .scope = .review,
        .scope_state = null,
        .occurrence = .{
            .location = .{ .source = .{ .file_index = 0, .relation = .new, .old_path = "a.js", .new_path = "a.js", .new_line = 2 } },
            .ranges = @constCast(&source_ranges),
            .column = 7,
            .candidate_scalars = 18,
            .corpus_order = 0,
            .session_epoch = 1,
        },
    };
    const source_spans = [_]bbr.highlight.Span{.{ .line = 2, .start = 0, .end = 5, .capture = bbr.highlight.Capture.init(0, "keyword") }};
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        win.fill(.{ .style = theme.picker });
        drawReviewSourcePreview(a, win.child(.{ .height = 0 }), win, source_result, .{
            .old = .absent,
            .new = .{ .content = .{ .blob = "before\nconst needle = 42;\nafter", .highlighting = .{ .ready = .{ .spans = &source_spans } } } },
        }, 0, 0, theme);
        try testing.expectEqual(theme.cursorBg(theme.picker.bg), win.readCell(0, 1).?.style.bg);
        try expectComposedForeground(theme, theme.syntax_keyword, win.readCell(0, 1).?.style);
        try testing.expect(!win.readCell(0, 1).?.style.reverse);
        try testing.expect(!win.readCell(6, 1).?.style.reverse);
        try testing.expectEqual(theme.search_active, win.readCell(6, 1).?.style.bg);
        try testing.expectEqual(theme.cursorBg(theme.picker.bg), win.readCell(47, 1).?.style.bg);
        try testing.expectEqual(theme.picker.bg, win.readCell(0, 0).?.style.bg);
        for ([_]search.ReviewBodyOwner{ .{ .comment = 42 }, .{ .draft = 29 } }) |owner| {
            for ([_][]const u8{ "before\n\n**left** needle after\n\nlater", "before\n\n```js\nconst needle = 42;\n```\n\nlater" }, 0..) |body, code| {
                const start = std.mem.indexOf(u8, body, "needle").?;
                const ranges = [_]search.Range{.{ .start = start, .end = start + 6 }};
                const result: presentation.ReviewSearchResult = .{
                    .kind = if (owner == .draft) "DRAFT" else "COMMENT",
                    .source = "Ada",
                    .body = body,
                    .scope = .review,
                    .scope_state = .current,
                    .occurrence = .{
                        .location = .{ .review_body = .{ .owner = owner, .logical_line = 3 } },
                        .ranges = @constCast(&ranges),
                        .column = 1,
                        .candidate_scalars = 18,
                        .corpus_order = 0,
                        .session_epoch = 1,
                    },
                };
                win.fill(.{ .style = theme.picker });
                drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
                const match_col: u16 = if (code == 0) 5 else 6;
                const base_bg = if (code == 0) theme.picker.bg else theme.code_background;
                try testing.expectEqual(theme.cursorBg(base_bg), win.readCell(0, 2).?.style.bg);
                try testing.expectEqual(theme.search_active, win.readCell(match_col, 2).?.style.bg);
                try testing.expectEqual(theme.cursorBg(theme.picker.bg), win.readCell(47, 2).?.style.bg);
                try testing.expectEqual(theme.picker.bg, win.readCell(0, 0).?.style.bg);
                try testing.expect(!win.readCell(match_col, 2).?.style.reverse);
                if (code == 0) {
                    try testing.expectEqual(theme.markdown_bold, win.readCell(0, 2).?.style.fg);
                    try testing.expect(win.readCell(0, 2).?.style.bold);
                }
            }
        }
    }
}

test "M21 authored Overlay exposes both File version states without a Query" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = 100, .rows = 24 }).?;
    const files = [_]@import("bbr").diff.File{.{ .old_path = "a.txt", .new_path = "a.txt", .status = .modified, .hunks = &.{} }};
    const contents = [_]@import("bbr").diff.FileContent{.{
        .old = .{ .binary = 12 },
        .new = .{ .unavailable = .{ .byte_size = 3, .reason = .invalid_utf8 } },
    }};
    const statuses = [_]@import("bbr").highlight.FileHighlightStatus{.{ .old = .absent, .new = .absent }};
    drawReviewSearch(a, win, .{
        .query = "",
        .occurrences = &.{},
        .results = &.{},
        .candidate_count = 0,
        .selected = null,
        .list_scroll = 0,
        .list_total = 1,
        .preview_scroll = 0,
        .pending = false,
        .geometry = geometry,
        .files = &files,
        .content_statuses = &contents,
        .highlight_statuses = &statuses,
        .status_preview = .{ .old = .{ .binary = 12 }, .new = .{ .unavailable = contents[0].new.? } },
    }, theme_dark);
    const list = childRect(win, geometry.list);
    try testing.expectEqualStrings("a", list.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("b", list.readCell(11, 0).?.char.grapheme);
    const preview = childRect(win, geometry.preview);
    try testing.expectEqualStrings("o", preview.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("n", preview.readCell(0, 1).?.char.grapheme);
}

test "M21 authored Review Search list shows a scroll bar for long results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = 100, .rows = 24 }).?;
    const occurrence: @import("search.zig").Occurrence = .{
        .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } },
        .ranges = @constCast(&[_]@import("search.zig").Range{}),
        .column = 1,
        .candidate_scalars = 1,
        .corpus_order = 0,
        .session_epoch = 1,
    };
    const result: presentation.ReviewSearchResult = .{ .kind = "COMMENT", .source = "Ada", .body = "text", .scope = .review, .scope_state = .current, .occurrence = occurrence };
    const results = [_]presentation.ReviewSearchResult{result} ** 60;
    var projection: presentation.ReviewSearchProjection = .{
        .query = "text",
        .occurrences = &.{},
        .results = &results,
        .candidate_count = 60,
        .selected = 0,
        .list_scroll = 0,
        .list_total = results.len,
        .preview_scroll = 0,
        .pending = false,
        .geometry = geometry,
    };
    const list = childRect(win, .{ .x = geometry.list.x, .y = geometry.list.y, .width = geometry.list.width + 1, .height = geometry.list.height });
    const bar_col = list.width - 1;
    for ([_]usize{ 0, (60 - list.height) / 2, 60 - list.height }) |scroll| {
        projection.list_scroll = scroll;
        drawReviewSearch(a, win, projection, theme_dark);
        const range = @import("view.zig").thumb(list.height, results.len, scroll).?;
        try testing.expect(range.len < list.height);
        for (0..list.height) |cell| {
            const on_thumb = cell >= range.first and cell < range.first + range.len;
            try testing.expectEqualStrings(if (on_thumb) "│" else " ", list.readCell(bar_col, @intCast(cell)).?.char.grapheme);
        }
    }
}

test "M21 authored Preview paints every disjoint Markdown match range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 45, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const search = @import("search.zig");
    const ranges = [_]search.Range{ .{ .start = 2, .end = 6 }, .{ .start = 8, .end = 13 } };
    const occurrence: search.Occurrence = .{
        .location = .{ .review_body = .{ .owner = .{ .draft = 9 }, .logical_line = 1 } },
        .ranges = @constCast(&ranges),
        .column = 1,
        .candidate_scalars = 9,
        .corpus_order = 0,
        .session_epoch = 1,
    };
    const geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = 45, .rows = 12 }).?;
    drawReviewSearch(a, headlessWindow(&screen), .{
        .query = "bold text",
        .occurrences = &.{occurrence},
        .results = &.{.{ .kind = "DRAFT", .source = "local", .body = "**bold** text", .scope = .review, .scope_state = .current, .occurrence = occurrence }},
        .candidate_count = 1,
        .selected = 0,
        .list_scroll = 0,
        .list_total = 1,
        .preview_scroll = 0,
        .pending = false,
        .geometry = geometry,
    }, theme_dark);
    const preview = childRect(headlessWindow(&screen), geometry.preview);
    try testing.expectEqualStrings("b", preview.readCell(0, 0).?.char.grapheme);
    try testing.expectEqual(theme_dark.search_active, preview.readCell(0, 0).?.style.bg);
    try testing.expectEqual(theme_dark.markdown_bold, preview.readCell(0, 0).?.style.fg);
    try testing.expectEqual(theme_dark.search_active, preview.readCell(5, 0).?.style.bg);
    try testing.expectEqual(theme_dark.search_active, preview.readCell(4, 0).?.style.bg);
}

test "Review Search shortens directories and keeps the filename" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("src/components/review.zig", shortSearchPath(a, "src/components/review.zig", 25));
    try testing.expectEqualStrings("s/c/review.zig", shortSearchPath(a, "src/components/review.zig", 14));
    try testing.expectEqualStrings("…/review.zig", shortSearchPath(a, "src/components/review.zig", 12));
    try testing.expectEqualStrings("review.zig", shortSearchPath(a, "src/components/review.zig", 10));
    try testing.expectEqualStrings("…ew.zig", shortSearchPath(a, "src/components/review.zig", 7));
    try testing.expectEqualStrings("界/über.zig", shortSearchPath(a, "界界/über.zig", 11));
}

test "Review Search draws titled borders, top query, Position, and separated Preview header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 30, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const geometry = @import("frame.zig").reviewSearchGeometry(.{ .cols = 100, .rows = 30 }).?;
    const search = @import("search.zig");
    const ranges = [_]search.Range{.{ .start = 0, .end = 4 }};
    const occurrence: search.Occurrence = .{
        .location = .{ .review_body = .{ .owner = .{ .comment = 42 }, .logical_line = 1 } },
        .ranges = @constCast(&ranges),
        .column = 1,
        .candidate_scalars = 4,
        .corpus_order = 0,
        .session_epoch = 1,
    };
    drawReviewSearch(a, win, .{
        .query = "text",
        .occurrences = &.{occurrence},
        .results = &.{.{ .kind = "COMMENT", .source = "Ada", .body = "text", .scope = .{ .file = .{ .path = "src/components/review.zig", .source_commit = "abc" } }, .scope_state = .current, .occurrence = occurrence }},
        .candidate_count = 2,
        .selected = 0,
        .list_scroll = 0,
        .list_total = 1,
        .preview_scroll = 0,
        .pending = false,
        .geometry = geometry,
    }, theme_dark);
    try testing.expectEqualStrings("╭", win.readCell(geometry.rect.x, geometry.rect.y).?.char.grapheme);
    try testing.expectEqualStrings(">", win.readCell(geometry.rect.x + 1, geometry.rect.y + 1).?.char.grapheme);
    const status = "1/1 matches · 2 candidates";
    try testing.expectEqualStrings("1", win.readCell(geometry.rect.x + geometry.rect.width - @as(u16, @intCast(searchCellWidth(status))) - 3, geometry.rect.y + 2).?.char.grapheme);
    try testing.expectEqualStrings("╭", win.readCell(geometry.body.x, geometry.body.y).?.char.grapheme);
    try testing.expectEqualStrings("┬", win.readCell(geometry.divider, geometry.body.y).?.char.grapheme);
    try testing.expectEqualStrings("▸", win.readCell(geometry.list.x, geometry.list.y).?.char.grapheme);
    try testing.expectEqualStrings("C", win.readCell(geometry.header.x, geometry.header.y).?.char.grapheme);
    try testing.expectEqualStrings("─", win.readCell(geometry.header.x, geometry.header.y + 1).?.char.grapheme);
    try testing.expectEqualStrings("t", win.readCell(geometry.preview.x, geometry.preview.y).?.char.grapheme);
}

test "an added or removed Line paints its band from the first gutter cell of every row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a,
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,2 @@
        \\ keep
        \\-old line that is long enough to wrap twice in a narrow pane
        \\+new line that is long enough to wrap twice in a narrow pane
        \\
    );
    var screen = try vaxis.Screen.init(a, .{ .rows = 16, .cols = 48, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for (@import("theme.zig").builtins) |builtin| for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| {
        const theme = builtin.value;
        const buf = try buffer_mod.build(a, diff, layout);
        const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = layout, .width = win.width });
        try testing.expect(visual_rows.len <= win.height);
        win.clear();
        drawVisualPane(a, win, buf, visual_rows, theme, Nav.init(visual_rows.len, win.height));
        var banded: usize = 0;
        for (visual_rows, 0..) |visual, index| {
            const row: u16 = @intCast(index);
            if (visual.halves) |halves| {
                for ([_]?@import("frame.zig").VisualHalf{ halves.left, halves.right }, [_]u16{ 0, win.width / 2 + 1 }) |half, x| {
                    const value = half orelse continue;
                    if (value.line.kind == .context) continue;
                    try testing.expectEqual(theme.lineStyle(value.line.kind).bg, win.readCell(x, row).?.style.bg);
                    banded += 1;
                }
            } else if (visual.owner == .line and visual.owner.line.hunk_line.kind != .context) {
                try testing.expectEqual(theme.lineStyle(visual.owner.line.hunk_line.kind).bg, win.readCell(0, row).?.style.bg);
                banded += 1;
            }
        }
        try testing.expect(banded >= 4);
    };
}

test "diff lines render with their band background at the text cells" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,2 @@
        \\ keep
        \\-old
        \\+new
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.build(a, diff, .unified);

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{});

    // Row layout in the pane: 0 file_header, 1 hunk_header, 2 context(keep),
    // 3 removed(old), 4 added(new). Pane starts at x = sidebar_width + 1.
    const px = sidebar_width + 1;
    const body_x = px + gutter_cols;

    const removed_cell = win.readCell(body_x, 3).?;
    try testing.expectEqual(theme_dark.removed.bg, removed_cell.style.bg);

    const added_cell = win.readCell(body_x, 4).?;
    try testing.expectEqual(theme_dark.added.bg, added_cell.style.bg);

    // Context line keeps the neutral (default) background.
    const context_cell = win.readCell(body_x, 2).?;
    try testing.expect(context_cell.style.bg == .default);
}

test "diff tabs paint four-column stops and keep source syntax spans" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a, "diff --git a/a.php b/a.php\n--- a/a.php\n+++ b/a.php\n@@ -0,0 +1 @@\n+\t\tx\tnew\n");
    const spans = [_]bbr.highlight.Span{.{ .line = 1, .start = 4, .end = 7, .capture = bbr.highlight.Capture.init(0, "keyword") }};
    const highlights = [_]bbr.highlight.FileHighlights{.{ .new = .{ .spans = &spans } }};
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| {
        const buf = try buffer_mod.buildWithComments(a, diff, layout, &.{}, .{ .highlights = &highlights });
        const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, terminal_cell_metrics, .{ .layout = layout, .width = 80 });
        var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        drawVisualPane(a, win, buf, visual_rows, theme_dark, Nav.init(visual_rows.len, 8));
        const body: u16 = if (layout == .unified) gutter_cols else 80 / 2 + 1 + side_gutter;
        const expected = "        x   new";
        for (expected, 0..) |byte, col| {
            try testing.expectEqualStrings(&.{byte}, win.readCell(body + @as(u16, @intCast(col)), 2).?.char.grapheme);
        }
        try testing.expectEqual(theme_dark.syntax_keyword, win.readCell(body + 12, 2).?.style.fg);
        try testing.expectEqualStrings("\t\tx\tnew", diff.files[0].hunks[0].lines[0].text);
    }
}

test "review paths hand Canvas only visible text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "CLR\x1b[2Jafter OSC\x1b]0;pwned\x07x BIDI\xe2\x80\xaeevil\xe2\x80\xacend C1\xc2\x9b31mred DEL\x7fx";
    const diff = try bbr.diff.parse(a, "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -0,0 +1 @@\n+" ++ body ++ "\n");
    var raw_lines: @import("session.zig").RawLines = .empty;
    try @import("session.zig").sanitizeDiff(a, diff, &raw_lines);
    const line = &diff.files[0].hunks[0].lines[0];
    try testing.expectEqualStrings(body, raw_lines.get(line).?);
    // A syntax span that starts inside the CSI sequence of the authored line.
    var spans = [_]bbr.highlight.Span{.{ .line = 1, .start = 5, .end = 12, .capture = bbr.highlight.Capture.init(0, "keyword") }};
    const blob = try @import("file_enrichment.zig").sanitizeBlob(a, body ++ "\n", &spans);
    try testing.expectEqualStrings(line.text, blob.blob[0 .. blob.blob.len - 1]);
    try testing.expectEqualSlices(bbr.highlight.Span, &.{.{ .line = 1, .start = 3, .end = 8, .capture = spans[0].capture }}, blob.spans);
    const highlights = [_]bbr.highlight.FileHighlights{.{ .new = .{ .spans = blob.spans } }};
    const comment_body = "a\x1b]0;x\x07b **c\x1b[0m**\n\n```\nd\x1b[31m\te\n```\n\n[l\x1b[0mink](https://x.invalid/\xc2\x9c) \xe2\x80\xae";
    const comments = [_]bbr.review.Comment{.{ .id = 1, .author = "Ada", .body = comment_body, .anchor = .{ .path = "a.txt", .to = 1 } }};
    const drafts = [_]bbr.review.Draft{.{ .local_id = 1, .kind = .comment, .body = "draft\x1b[31m red\x07", .anchor = .{ .path = "a.txt", .to = 1 } }};
    const threads = try bbr.review.buildThreads(a, &comments);
    const buf = try buffer_mod.buildWithComments(a, diff, .unified, threads, .{ .highlights = &highlights, .drafts = &drafts, .card_width = 60, .cell_metrics = terminal_cell_metrics });
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const before = Canvas.skipped_runs;
    draw(a, win, diff, buf, theme_dark, Nav.init(buf.rows.len, 24), 0, threads, &drafts);
    const result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = comment_body,
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 0 } }, .ranges = &.{}, .column = 1, .candidate_scalars = 4, .corpus_order = 0, .session_epoch = 1 },
    };
    drawReviewSearchPreview(a, win.child(.{ .y_off = 16, .height = 8 }), result, 0, theme_dark, terminal_cell_metrics);
    try testing.expectEqual(before, Canvas.skipped_runs);
    for (screen.buf) |cell| {
        errdefer std.debug.print("cell {any}\n", .{cell.char.grapheme});
        for (cell.char.grapheme) |byte| try testing.expect(byte >= 0x20 and byte != 0x7f);
    }
    const expected = "CLRafter OSCx BIDIevilend C1red DELx";
    const body_x = sidebar_width + 1 + gutter_cols;
    for (expected, 0..) |byte, col| {
        try testing.expectEqualStrings(&.{byte}, win.readCell(body_x + @as(u16, @intCast(col)), 2).?.char.grapheme);
    }
    try testing.expectEqualStrings(" ", win.readCell(body_x + expected.len, 2).?.char.grapheme);
    // The keyword span moved to the visible columns of "after".
    const fg = struct {
        fn at(canvas: Canvas, col: u16) vaxis.Cell.Color {
            return canvas.readCell(col, 2).?.style.fg;
        }
    }.at;
    try testing.expect(!std.meta.eql(fg(win, body_x), fg(win, body_x + 3)));
    try testing.expectEqual(fg(win, body_x + 3), fg(win, body_x + 7));
    try testing.expectEqual(fg(win, body_x), fg(win, body_x + 8));
}

test "a diff path with a bidi control paints through the Canvas backstop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "p\xe2\x80\xaeath.txt";
    const diff = try bbr.diff.parse(a, "diff --git a/" ++ path ++ " b/" ++ path ++ "\n--- a/" ++ path ++ "\n+++ b/" ++ path ++ "\n@@ -0,0 +1 @@\n+x\n");
    const buf = try buffer_mod.build(a, diff, .unified);
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    draw(a, headlessWindow(&screen), diff, buf, theme_dark, Nav.init(buf.rows.len, 12), 0, &.{}, &.{});
    for (screen.buf) |cell| try testing.expect(terminal_text.isVisible(cell.char.grapheme));
    try testing.expectEqualStrings(path, diff.files[0].new_path);
}

test "diff tabs after a removed Hidden Run expand when frame scratch is exhausted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a, "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -0,0 +1 @@\n+a\x1b]0;x\ty\x07b\tc\n");
    var raw_lines: @import("session.zig").RawLines = .empty;
    try @import("session.zig").sanitizeDiff(a, diff, &raw_lines);
    const line = &diff.files[0].hunks[0].lines[0];
    const runs = [_]bbr.highlight.DecorationRun{.{ .text = line.text }};
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 12, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    drawLineBodyText(failing.allocator(), win, 0, 0, line, line.text, 0, .{ .runs = &runs }, theme_dark, theme_dark.lineStyle(line.kind));
    for ("ab  c       ", 0..) |byte, col| {
        try testing.expectEqualStrings(&.{byte}, win.readCell(@intCast(col), 0).?.char.grapheme);
    }
}

/// The body rows of a Comment card as the Buffer projects them, and the
/// sanitized body they index.
const SanitizedCard = struct {
    text: terminal_text.Sanitized,
    rows: []const @import("review_card.zig").ReviewCardRow,

    fn project(a: std.mem.Allocator, raw: []const u8, width: usize, metrics: @import("cell_metrics.zig").CellMetrics) !SanitizedCard {
        const card_mod = @import("review_card.zig");
        const comment = try a.create(bbr.review.Comment);
        comment.* = .{ .id = 1, .author = "Ada", .body = raw };
        const text = try terminal_text.sanitize(a, raw);
        const rows = try card_mod.project(a, try card_mod.ReviewBody.parse(a, text), .{ .owner = .{ .comment = 1 }, .source = .{ .comment = comment }, .role = .comment, .header = "Ada", .content_width = width, .metrics = metrics, .collapsed_rows = 0 });
        var body: std.ArrayList(card_mod.ReviewCardRow) = .empty;
        for (rows) |row| if (row.part == .body or row.part == .code_body or row.part == .suggestion_body) try body.append(a, row);
        return .{ .text = text, .rows = body.items };
    }

    /// Each row as the text of its Segments, one row per line.
    fn layout(self: SanitizedCard, a: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.rows) |row| {
            for (row.segments) |segment| try out.appendSlice(a, segment.text);
            try out.append(a, '\n');
        }
        return out.items;
    }

    fn widest(self: SanitizedCard) usize {
        var max: usize = 0;
        for (self.rows) |row| {
            var cells: usize = 0;
            for (row.segments) |segment| cells += vaxis.gwidth.gwidth(segment.text, .unicode);
            max = @max(max, cells);
        }
        return max;
    }

    /// How many rows cover each byte of the body, in raw offsets when `raw`
    /// is true and in visible offsets otherwise.
    fn cover(self: SanitizedCard, a: std.mem.Allocator, len: usize, raw: bool) ![]u8 {
        const counts = try a.alloc(u8, len);
        @memset(counts, 0);
        for (self.rows) |row| {
            const start = if (raw) self.text.toSource(row.source_range.start) else row.source_range.start;
            const end = if (raw) self.text.toSource(row.source_range.end) else row.source_range.end;
            for (start..@min(end, len)) |at| counts[at] += 1;
        }
        return counts;
    }
};

/// Project `raw` and `plain`, the same text without its Hidden Runs, and
/// check that the layout is the same and that the rows map onto `raw` the
/// way they cover `plain`.
fn expectSameCard(a: std.mem.Allocator, raw: []const u8, plain: []const u8, width: usize) !void {
    const hidden = try SanitizedCard.project(a, raw, width, terminal_cell_metrics);
    const expected = try SanitizedCard.project(a, plain, width, terminal_cell_metrics);
    errdefer std.debug.print("raw {any} width {d}\n", .{ raw, width });
    try testing.expectEqualStrings(plain, hidden.text.visible);
    try testing.expectEqualStrings(try expected.layout(a), try hidden.layout(a));
    try testing.expectEqual(expected.rows.len, hidden.rows.len);
    try testing.expectEqual(expected.widest(), hidden.widest());
    const raw_cover = try hidden.cover(a, raw.len, true);
    const plain_cover = try expected.cover(a, plain.len, false);
    for (raw_cover, 0..) |count, at| {
        // The visible byte that owns `at`. A run at the end belongs to the last byte.
        const owner = @min(hidden.text.toVisible(at), plain.len -| 1);
        errdefer std.debug.print("byte {d} owner {d} cover {d}\n", .{ at, owner, count });
        if (plain.len == 0) continue;
        try testing.expectEqual(plain_cover[owner], count);
    }
}

test "CodeRabbit inputs lay out like the same text without Hidden Runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = [_][2][]const u8{
        .{ "a\x1b]0;hello world\x07b", "ab" },
        .{ "```\na\x1b[31m\tb\n```", "```\na\tb\n```" },
        .{ "a\x1b]0;\xff\x07b", "ab" },
        .{ "```\na\x1b]0;\xff\x07\tb\n```", "```\na\tb\n```" },
        .{ "- \x1b[31mab", "- ab" },
        .{ "- a\x1b[31m", "- a" },
        .{ "> \x1b[31mab cd", "> ab cd" },
        .{ "> \x1b[31mab", "> ab" },
        .{ "a\x1b[31m\nb", "a\nb" },
        .{ "[a\x1b[0mb](u) x", "[ab](u) x" },
        .{ "[a\x1b]0;t\x07b](u) x", "[ab](u) x" },
        .{ "`a\x1b]0;`\x07b` x", "`ab` x" },
        .{ "\x1b[31m_x_\x1b[0m y", "_x_ y" },
        .{ "see https://x.invalid/a\x1b]0;a b\x07 y", "see https://x.invalid/a y" },
        .{ "\x1b[31mhttps://x.invalid/a\x1b[0m y", "https://x.invalid/a y" },
        .{ "[a](u\x1b]0;a b\x07) x", "[a](u) x" },
        .{ "_x_\x0cy", "_x_y" },
        .{ "*\x1b[0m*b*\x1b[0m*", "**b**" },
        .{ "\xd0\x9b**bold**", "\xd0\x9b**bold**" },
        .{ "| a |\n| - |\n| \x1b]0;|\x07b |", "| a |\n| - |\n| b |" },
        .{ "\x1b[31m# h", "# h" },
        .{ "> \x1b[31m\xe7\x95\x8c", "> \xe7\x95\x8c" },
        .{ "```\na\n\x1b[31m\nb\n```", "```\na\n\nb\n```" },
        .{ "a\r\nb  \r\nc", "a\nb  \nc" },
    };
    for (pairs) |pair| for ([_]usize{ 1, 2, 3, 4, 5, 6, 7, 8, 40 }) |width| try expectSameCard(a, pair[0], pair[1], width);
}

test "ReviewCard projection with Hidden Runs equals the plain text projection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hidden_runs = [_][]const u8{ "\x1b[31m", "\x1b[0m", "\x1b]0;t\x07", "\x1b]0;a b\x07", "\x1b]0;[x]\x1b\\", "\x1b]0;a\nb\x07", "\xc2\x9b31m", "\xe2\x80\xae", "\r" };
    // Visible pieces include a character whose second UTF-8 byte is 0x9b, a C1 CSI byte.
    const letters_set = [_][]const u8{ "a", "b", "\xd0\x9b", "\xe7\x95\x8c" };
    const decorations = [_][]const u8{ "", "*", "_", "`" };
    var prng = std.Random.DefaultPrng.init(0x78_2026);
    const random = prng.random();
    for (0..600) |case| {
        var raw: std.ArrayList(u8) = .empty;
        var plain: std.ArrayList(u8) = .empty;
        var separators: std.ArrayList(usize) = .empty;
        const code = case % 3 == 0;
        const Gen = struct {
            fn visible(alloc: std.mem.Allocator, r: *std.ArrayList(u8), pl: *std.ArrayList(u8), bytes: []const u8) !void {
                try r.appendSlice(alloc, bytes);
                try pl.appendSlice(alloc, bytes);
            }
            fn runs(alloc: std.mem.Allocator, rnd: std.Random, r: *std.ArrayList(u8), list: []const []const u8, chance: u8) !void {
                // Sometimes two runs in a row.
                for (0..2) |_| {
                    if (rnd.uintLessThan(u8, 8) >= chance) return;
                    try r.appendSlice(alloc, list[rnd.uintLessThan(usize, list.len)]);
                }
            }
        };
        if (code) try Gen.visible(a, &raw, &plain, "```\n");
        const words = random.intRangeAtMost(usize, 1, 8);
        for (0..words) |word| {
            if (word > 0) {
                const separator: []const u8 = switch (random.uintLessThan(u8, 6)) {
                    0, 1 => "\n",
                    2 => if (code) "\t" else " ",
                    else => " ",
                };
                if (separator[0] == '\n') try separators.append(a, raw.items.len);
                try Gen.visible(a, &raw, &plain, separator);
            }
            const decoration = if (code) "" else decorations[random.uintLessThan(usize, decorations.len)];
            try Gen.runs(a, random, &raw, &hidden_runs, 4);
            try Gen.visible(a, &raw, &plain, decoration);
            const letters = random.intRangeAtMost(usize, 1, 3);
            for (0..letters) |letter| {
                if (letter > 0) try Gen.runs(a, random, &raw, &hidden_runs, 2);
                try Gen.visible(a, &raw, &plain, letters_set[random.uintLessThan(usize, letters_set.len)]);
            }
            try Gen.visible(a, &raw, &plain, decoration);
            try Gen.runs(a, random, &raw, &hidden_runs, 4);
        }
        if (code) try Gen.visible(a, &raw, &plain, "\n```");
        errdefer std.debug.print("case {d}\n", .{case});
        for (1..9) |width| try expectSameCard(a, raw.items, plain.items, width);
        // A prose LF belongs to exactly one row.
        if (!code) {
            const card = try SanitizedCard.project(a, raw.items, 4, terminal_cell_metrics);
            const cover = try card.cover(a, raw.items.len, true);
            for (separators.items) |at| try testing.expectEqual(@as(u8, 1), cover[at]);
        }
    }
}

test "sanitize and ReviewCard projection of a 32 KiB code line cost linear time" {
    const Counting = struct {
        var calls: usize = 0;
        fn next(_: *const anyopaque, text: []const u8) @import("cell_metrics.zig").Measurement {
            calls += 1;
            _ = text;
            return .{ .byte_len = 1, .cell_width = 1 };
        }
        const context: u8 = 0;
        const vtable: @import("cell_metrics.zig").CellMetrics.VTable = .{ .next = next };
        const value: @import("cell_metrics.zig").CellMetrics = .{ .ptr = &context, .vtable = &vtable };
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const count = 32 * 1024;
    // A long visible line, and a full row followed by many Hidden Runs.
    for ([_][]const u8{ "x" ** count, "x" ** 40 ++ "\x1b" ** count, "x" ** 40 ++ "\x1b]0;" ** (count / 4) }) |line| {
        const raw = try std.mem.concat(a, u8, &.{ "```\n", line, "\n```" });
        Counting.calls = 0;
        const card = try SanitizedCard.project(a, raw, 40, Counting.value);
        errdefer std.debug.print("calls {d} for {d} bytes\n", .{ Counting.calls, line.len });
        try testing.expect(Counting.calls <= 4 * line.len);
        for (card.rows) |row| try testing.expect(row.segments.len <= 2 * 40 + 4);
    }
}

test "ReviewCard projection of many Hidden Run lines after a hard break allocates linear memory" {
    const runs = 4096;
    for ([_][]const u8{ "x  \n" ++ "\x1b[m " ** runs, "x  \n" ++ "\x1b[m\n" ** runs ++ "y" }) |raw| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var counting: std.testing.FailingAllocator = .init(arena.allocator(), .{});
        _ = try SanitizedCard.project(counting.allocator(), raw, 1, terminal_cell_metrics);
        errdefer std.debug.print("allocated {d} bytes\n", .{counting.allocated_bytes});
        try testing.expect(counting.allocated_bytes <= 64 * runs * @sizeOf(@import("review_card.zig").Segment));
    }
}

test "plain Comment text keeps its bytes and its ReviewCard rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "plain *text* with `code`\n\n- item\n> quote", "```zig\nconst a = 1;\n\tb\n```", "\xe2\x80\x9cquotes\xe2\x80\x9d \xe7\x95\x8c \xf0\x9f\x98\x80 \xd0\x9b" }) |raw| {
        const card = try SanitizedCard.project(a, raw, 12, terminal_cell_metrics);
        try testing.expect(card.text.visible.ptr == raw.ptr);
        try testing.expect(card.text.unchanged());
        for (card.rows) |row| try testing.expect(row.body.visible.ptr == raw.ptr);
    }
}

test "diff tabs keep the line body when frame scratch is exhausted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a, "diff --git a/a.php b/a.php\n--- a/a.php\n+++ b/a.php\n@@ -0,0 +1 @@\n+\tx\tneedle\n");
    const line = &diff.files[0].hunks[0].lines[0];
    const runs = [_]bbr.highlight.DecorationRun{ .{ .text = line.text[0..2] }, .{ .text = line.text[2..] } };
    // Index 0 fails the Segment list. Later indexes fail the expansion of a run.
    for (0..6) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = fail_index });
        var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        drawLineBodyText(failing.allocator(), win, 0, 0, line, line.text, 0, .{ .runs = &runs }, theme_dark, theme_dark.lineStyle(line.kind));
        const expected = "    x   needle";
        for (expected, 0..) |byte, col| {
            try testing.expectEqualStrings(&.{byte}, win.readCell(@intCast(col), 0).?.char.grapheme);
        }
    }
}

test "diff search after a tab paints the source byte range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line: bbr.diff.Line = .{ .old_no = 0, .new_no = 1, .kind = .added, .text = "\tneedle" };
    const runs = [_]bbr.highlight.decoration.Run{.{ .text = line.text }};
    const rows = [_]Row{.{ .line = .{ .line = &line, .decoration = .{ .runs = &runs } } }};
    const buf: Buffer = .{ .rows = &rows, .layout = .unified };
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, terminal_cell_metrics, .{ .layout = .unified, .width = 40 });
    const ranges = [_]@import("frame.zig").ProjectedSourceRange{
        .{ .visual_row = 0, .relation = .new, .source = .{ .start = 1, .end = 7 }, .row = .{ .start = 1, .end = 7 }, .active = true },
    };
    const nav = Nav.init(1, 1);
    const frame: @import("frame.zig").Projection = .{
        .revision = 1,
        .visual_rows_revision = 1,
        .geometry = .{ .cols = 40, .rows = 1 },
        .panes = @import("frame.zig").paneRects(.{ .cols = 40, .rows = 1 }),
        .visual_rows = visual_rows,
        .buffer = buf,
        .navigation = nav,
        .search_ranges = &ranges,
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    drawVisualPane(a, win, buf, visual_rows, theme_dark, nav);
    const indentation_bg = win.readCell(gutter_cols, 0).?.style.bg;
    drawSearchRanges(win, frame, theme_dark);
    try testing.expectEqualStrings("n", win.readCell(gutter_cols + 4, 0).?.char.grapheme);
    try testing.expectEqual(theme_dark.search_active, win.readCell(gutter_cols + 9, 0).?.style.bg);
    try testing.expectEqual(indentation_bg, win.readCell(gutter_cols, 0).?.style.bg);
}

test "diff tab search clips an oversized tab at the side divider" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line: bbr.diff.Line = .{ .old_no = 1, .new_no = 0, .kind = .removed, .text = "\t" };
    const runs = [_]bbr.highlight.decoration.Run{.{ .text = line.text }};
    const rows = [_]Row{.{ .line_pair = .{ .left = .{ .line = &line, .decoration = .{ .runs = &runs } } } }};
    const buf: Buffer = .{ .rows = &rows, .layout = .side_by_side };
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, terminal_cell_metrics, .{ .layout = .side_by_side, .width = 17 });
    const ranges = [_]@import("frame.zig").ProjectedSourceRange{
        .{ .visual_row = 0, .relation = .old, .source = .{ .start = 0, .end = 1 }, .row = .{ .start = 0, .end = 1 }, .active = true },
    };
    const nav = Nav.init(1, 1);
    const frame: @import("frame.zig").Projection = .{
        .revision = 1,
        .visual_rows_revision = 1,
        .geometry = .{ .cols = 17, .rows = 1 },
        .panes = @import("frame.zig").paneRects(.{ .cols = 17, .rows = 1 }),
        .visual_rows = visual_rows,
        .buffer = buf,
        .navigation = nav,
        .search_ranges = &ranges,
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 17, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    drawVisualPane(a, win, buf, visual_rows, theme_dark, nav);
    const divider = win.readCell(8, 0).?;
    const right_gutter = win.readCell(9, 0).?;
    drawSearchRanges(win, frame, theme_dark);
    try testing.expectEqual(divider.style, win.readCell(8, 0).?.style);
    try testing.expectEqual(right_gutter.style, win.readCell(9, 0).?.style);
    try testing.expectEqual(theme_dark.search_active, win.readCell(6, 0).?.style.bg);
    try testing.expectEqual(theme_dark.search_active, win.readCell(7, 0).?.style.bg);
}

test "wrapped diff tabs keep logical tab stops and source byte boundaries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line: bbr.diff.Line = .{ .old_no = 0, .new_no = 1, .kind = .added, .text = "\tabcdef\tz" };
    const runs = [_]bbr.highlight.decoration.Run{
        .{ .text = line.text[0..7] },
        .{ .text = line.text[7..8], .emphasis = true },
        .{ .text = line.text[8..] },
    };
    const rows = [_]Row{.{ .line = .{ .line = &line, .decoration = .{ .runs = &runs } } }};
    const buf: Buffer = .{ .rows = &rows, .layout = .unified };
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, terminal_cell_metrics, .{ .layout = .unified, .width = gutter_cols + 5 });
    try testing.expectEqual(@as(usize, 3), visual_rows.len);
    for (visual_rows, [_][2]usize{ .{ 0, 1 }, .{ 1, 6 }, .{ 6, 9 } }) |visual, bytes| {
        try testing.expectEqual(bytes[0], visual.source_start);
        try testing.expectEqual(bytes[1], visual.source_end);
    }
    var screen = try vaxis.Screen.init(a, .{ .rows = 3, .cols = gutter_cols + 5, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    drawVisualPane(a, win, buf, visual_rows, theme_dark, Nav.init(3, 3));
    for ("f  z", 0..) |byte, col| {
        try testing.expectEqualStrings(&.{byte}, win.readCell(gutter_cols + @as(u16, @intCast(col)), 2).?.char.grapheme);
    }
    const ranges = [_]@import("frame.zig").ProjectedSourceRange{
        .{ .visual_row = 2, .relation = .new, .source = .{ .start = 7, .end = 8 }, .row = .{ .start = 6, .end = 9 }, .active = false },
        .{ .visual_row = 2, .relation = .new, .source = .{ .start = 8, .end = 9 }, .row = .{ .start = 6, .end = 9 }, .active = true },
    };
    const frame: @import("frame.zig").Projection = .{
        .revision = 1,
        .visual_rows_revision = 1,
        .geometry = .{ .cols = gutter_cols + 5, .rows = 3 },
        .panes = @import("frame.zig").paneRects(.{ .cols = gutter_cols + 5, .rows = 3 }),
        .visual_rows = visual_rows,
        .buffer = buf,
        .navigation = Nav.init(3, 3),
        .search_ranges = &ranges,
    };
    drawSearchRanges(win, frame, theme_dark);
    try testing.expectEqual(theme_dark.search_match, win.readCell(gutter_cols + 1, 2).?.style.bg);
    try testing.expectEqual(theme_dark.search_match, win.readCell(gutter_cols + 2, 2).?.style.bg);
    try testing.expectEqual(theme_dark.search_active, win.readCell(gutter_cols + 3, 2).?.style.bg);
}

test "syntax foreground composes over an added Line background" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\diff --git a/a.js b/a.js
        \\--- a/a.js
        \\+++ b/a.js
        \\@@ -1 +1 @@
        \\-old
        \\+new
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const spans = [_]bbr.highlight.Span{.{ .line = 1, .start = 0, .end = 3, .capture = bbr.highlight.Capture.init(0, "keyword") }};
    const highlights = [_]bbr.highlight.FileHighlights{.{ .new = .{ .spans = &spans } }};
    const buf = try buffer_mod.buildWithComments(a, diff, .unified, &.{}, .{ .highlights = &highlights });

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    draw(a, win, diff, buf, theme_dark, Nav.init(buf.rows.len, 24), 0, &.{}, &.{});

    const cell = win.readCell(sidebar_width + 1 + gutter_cols, 3).?;
    try testing.expectEqual(theme_dark.syntax_keyword, cell.style.fg);
    try testing.expectEqual(theme_dark.added.bg, cell.style.bg);
}

test "zero-width Diff visual-row projection clips exactly like Buffer rendering" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line: bbr.diff.Line = .{ .old_no = 0, .new_no = 1, .kind = .added, .text = "long highlighted source" };
    const runs = [_]bbr.highlight.decoration.Run{
        .{ .text = line.text[0..4], .capture = bbr.highlight.Capture.init(0, "keyword") },
        .{ .text = line.text[4..], .emphasis = true },
    };
    const rows = [_]Row{.{ .line = .{ .line = &line, .decoration = .{ .runs = &runs } } }};
    const buf: Buffer = .{ .rows = &rows, .layout = .unified };
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, .bytes, .{ .layout = .unified, .width = 0 });
    var buffer_screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 14, .x_pixel = 0, .y_pixel = 0 });
    defer buffer_screen.deinit(a);
    var frame_screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 14, .x_pixel = 0, .y_pixel = 0 });
    defer frame_screen.deinit(a);
    const buffer_window = headlessWindow(&buffer_screen);
    const frame_window = headlessWindow(&frame_screen);
    const nav = Nav.init(1, 1);

    drawPane(a, buffer_window, buf, theme_dark, nav);
    drawVisualPane(a, frame_window, buf, visual_rows, theme_dark, nav);

    for (0..buffer_window.width) |col| {
        const expected = buffer_window.readCell(@intCast(col), 0).?;
        const actual = frame_window.readCell(@intCast(col), 0).?;
        try testing.expectEqualStrings(expected.char.grapheme, actual.char.grapheme);
        try testing.expectEqual(expected.style, actual.style);
    }
}

test "M21 Buffer Search overlays active and inactive ranges without erasing syntax" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line: bbr.diff.Line = .{ .old_no = 0, .new_no = 1, .kind = .added, .text = "long highlighted" };
    const runs = [_]bbr.highlight.decoration.Run{.{ .text = line.text, .capture = bbr.highlight.Capture.init(0, "keyword") }};
    const rows = [_]Row{.{ .line = .{ .line = &line, .decoration = .{ .runs = &runs } } }};
    const buf: Buffer = .{ .rows = &rows, .layout = .unified };
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, .bytes, .{ .layout = .unified, .width = 40 });
    const ranges = [_]@import("frame.zig").ProjectedSourceRange{
        .{ .visual_row = 0, .relation = .new, .source = .{ .start = 0, .end = 4 }, .row = .{ .start = 0, .end = 4 }, .active = true },
        .{ .visual_row = 0, .relation = .new, .source = .{ .start = 5, .end = 16 }, .row = .{ .start = 5, .end = 16 }, .active = false },
    };
    const nav = Nav.init(1, 1);
    const frame: @import("frame.zig").Projection = .{
        .revision = 1,
        .visual_rows_revision = 1,
        .geometry = .{ .cols = 40, .rows = 1 },
        .panes = @import("frame.zig").paneRects(.{ .cols = 40, .rows = 1 }),
        .visual_rows = visual_rows,
        .buffer = buf,
        .navigation = nav,
        .search_ranges = &ranges,
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawVisualPane(a, win, buf, visual_rows, theme_dark, nav);
    drawSearchRanges(win, frame, theme_dark);

    try testing.expectEqual(theme_dark.search_active, win.readCell(gutter_cols, 0).?.style.bg);
    try testing.expectEqual(theme_dark.search_match, win.readCell(gutter_cols + 5, 0).?.style.bg);
    try testing.expectEqual(theme_dark.syntax_keyword, win.readCell(gutter_cols, 0).?.style.fg);
}

test "sorted Buffer Search ranges paint only the visible row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line: bbr.diff.Line = .{ .old_no = 0, .new_no = 1, .kind = .added, .text = "needle" };
    const runs = [_]bbr.highlight.decoration.Run{.{ .text = line.text }};
    const rows = [_]Row{ .{ .line = .{ .line = &line, .decoration = .{ .runs = &runs } } }, .{ .line = .{ .line = &line, .decoration = .{ .runs = &runs } } } };
    const buf: Buffer = .{ .rows = &rows, .layout = .unified };
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, .bytes, .{ .layout = .unified, .width = 30 });
    const ranges = [_]@import("frame.zig").ProjectedSourceRange{
        .{ .visual_row = 0, .relation = .new, .source = .{ .start = 0, .end = 6 }, .row = .{ .start = 0, .end = 6 }, .active = true },
        .{ .visual_row = 1, .relation = .new, .source = .{ .start = 0, .end = 6 }, .row = .{ .start = 0, .end = 6 }, .active = false },
    };
    var nav = Nav.init(2, 1);
    nav.jumpTo(1);
    const frame: @import("frame.zig").Projection = .{
        .revision = 1,
        .visual_rows_revision = 1,
        .geometry = .{ .cols = 30, .rows = 1 },
        .panes = @import("frame.zig").paneRects(.{ .cols = 30, .rows = 1 }),
        .visual_rows = visual_rows,
        .buffer = buf,
        .navigation = nav,
        .search_ranges = &ranges,
    };
    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 30, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win = headlessWindow(&screen);
    drawVisualPane(a, win, buf, visual_rows, theme_dark, nav);
    drawSearchRanges(win, frame, theme_dark);
    try testing.expectEqual(theme_dark.search_match, win.readCell(gutter_cols, 0).?.style.bg);
}

test "Buffer Search clips matches outside a narrow DiffPane" {
    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win = headlessWindow(&screen);

    paintSearchCells(win, 0, 3, 2, true, theme_dark);
    paintSearchCells(win, 0, 4, 2, true, theme_dark);
    try testing.expect(!std.meta.eql(theme_dark.search_active, win.readCell(2, 0).?.style.bg));

    paintSearchCells(win, 0, 2, 4, true, theme_dark);
    try testing.expectEqual(theme_dark.search_active, win.readCell(2, 0).?.style.bg);
    try testing.expect(!std.meta.eql(theme_dark.search_active, win.readCell(1, 0).?.style.bg));
}

test "zero-width SideBySide visual rows clip exactly like Buffer rendering" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const left: bbr.diff.Line = .{ .old_no = 1, .new_no = 0, .kind = .removed, .text = "long old source" };
    const right: bbr.diff.Line = .{ .old_no = 0, .new_no = 1, .kind = .added, .text = "long new source" };
    const rows = [_]Row{.{ .line_pair = .{
        .left = .{ .line = &left, .decoration = .{ .runs = &.{.{ .text = left.text }} } },
        .right = .{ .line = &right, .decoration = .{ .runs = &.{.{ .text = right.text }} } },
    } }};
    const buf: Buffer = .{ .rows = &rows, .layout = .side_by_side };
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, .bytes, .{ .layout = .side_by_side, .width = 0 });
    var buffer_screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 19, .x_pixel = 0, .y_pixel = 0 });
    defer buffer_screen.deinit(a);
    var frame_screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 19, .x_pixel = 0, .y_pixel = 0 });
    defer frame_screen.deinit(a);
    const buffer_window = headlessWindow(&buffer_screen);
    const frame_window = headlessWindow(&frame_screen);
    const nav = Nav.init(1, 1);

    drawPane(a, buffer_window, buf, theme_dark, nav);
    drawVisualPane(a, frame_window, buf, visual_rows, theme_dark, nav);

    for (0..buffer_window.width) |col| {
        const expected = buffer_window.readCell(@intCast(col), 0).?;
        const actual = frame_window.readCell(@intCast(col), 0).?;
        try testing.expectEqualStrings(expected.char.grapheme, actual.char.grapheme);
        try testing.expectEqual(expected.style, actual.style);
    }
}

test "Unified continuation rows keep decoration and use a blank gutter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line: bbr.diff.Line = .{ .old_no = 0, .new_no = 7, .kind = .added, .text = "alpha beta" };
    const rows = [_]Row{.{ .line = .{ .line = &line, .decoration = .{ .runs = &.{
        .{ .text = line.text[0..3], .capture = bbr.highlight.Capture.init(0, "keyword") },
        .{ .text = line.text[3..8], .emphasis = true },
        .{ .text = line.text[8..] },
    } } } }};
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, .bytes, .{
        .layout = .unified,
        .width = gutter_cols + 6,
    });
    var screen = try vaxis.Screen.init(a, .{ .rows = 2, .cols = gutter_cols + 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    var nav = Nav.init(visual_rows.len, 2);
    nav.mark = 0;
    drawVisualPane(a, win, .{ .rows = &rows, .layout = .unified }, visual_rows, theme_dark, nav);

    try testing.expectEqualStrings("7", win.readCell(gutter_cols - 2, 0).?.char.grapheme);
    for (0..gutter_cols) |col| try testing.expectEqualStrings(" ", win.readCell(@intCast(col), 1).?.char.grapheme);
    try testing.expectEqualStrings("b", win.readCell(gutter_cols, 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.cursorBg(theme_dark.added_emphasis.bg), win.readCell(gutter_cols, 1).?.style.bg);
    try testing.expectEqual(theme_dark.cursorBg(theme_dark.added.bg), win.readCell(gutter_cols + 2, 1).?.style.bg);
}

test "SideBySide continuation rows keep halves inside the fixed divider" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const left: bbr.diff.Line = .{ .old_no = 7, .new_no = 0, .kind = .removed, .text = "old one two" };
    const right: bbr.diff.Line = .{ .old_no = 0, .new_no = 9, .kind = .added, .text = "new" };
    const rows = [_]Row{.{ .line_pair = .{
        .left = .{ .line = &left, .decoration = .{ .runs = &.{.{ .text = left.text, .emphasis = true }} } },
        .right = .{ .line = &right, .decoration = .{ .runs = &.{.{ .text = right.text }} } },
    } }};
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, .bytes, .{
        .layout = .side_by_side,
        .width = 29,
    });
    var screen = try vaxis.Screen.init(a, .{ .rows = 2, .cols = 29, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    var nav = Nav.init(visual_rows.len, 2);
    nav.mark = 0;
    drawVisualPane(a, win, .{ .rows = &rows, .layout = .side_by_side, .selected_version = .old }, visual_rows, theme_dark, nav);

    try testing.expectEqualStrings("7", win.readCell(side_gutter - 2, 0).?.char.grapheme);
    try testing.expectEqualStrings("9", win.readCell(15 + side_gutter - 2, 0).?.char.grapheme);
    try testing.expectEqualStrings("t", win.readCell(side_gutter, 1).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(15 + side_gutter - 2, 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.cursorBg(theme_dark.removed_emphasis.bg), win.readCell(side_gutter, 1).?.style.bg);
}

test "cursor and Selection paint only Selected Version across complete wrapped source Lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a,
        \\diff --git a/a.zig b/a.zig
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -1 +1 @@
        \\-const value = old source that wraps through several rows
        \\+const value = new
    );
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for ([_]buffer_mod.SelectedVersion{ .old, .new }) |version| {
        const buf = try buffer_mod.buildWithComments(a, diff, layout, &.{}, .{ .selected_version = version });
        const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = layout, .width = 40 });
        const cursor = for (visual_rows, 0..) |row, index| {
            if (@import("frame.zig").selectedSource(row, version) != null) break index;
        } else return error.MissingSourceLine;
        const line = @import("frame.zig").selectedSource(visual_rows[cursor], version).?;
        var screen = try vaxis.Screen.init(a, .{ .rows = 20, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        var backgrounds: [20][2]@TypeOf(theme_dark.context.bg) = undefined;
        drawVisualPane(a, win, buf, visual_rows, theme_dark, Nav.init(visual_rows.len, 20));
        for (visual_rows, 0..) |row, index| {
            if (row.owner != .line) continue;
            backgrounds[index][0] = win.readCell(if (layout == .unified) gutter_cols else side_gutter, @intCast(index)).?.style.bg;
            if (layout == .side_by_side) backgrounds[index][1] = win.readCell(21 + side_gutter, @intCast(index)).?.style.bg;
        }
        for ([_]bool{ false, true }) |selection| {
            var nav = Nav.init(visual_rows.len, 20);
            nav.cursor = cursor;
            if (selection) nav.mark = cursor;
            drawVisualPane(a, win, buf, visual_rows, theme_dark, nav);
            for (visual_rows, 0..) |row, index| {
                if (row.owner != .line) continue;
                if (layout == .unified) {
                    const candidate = row.owner.line.hunk_line;
                    const band = backgrounds[index][0];
                    const expected = if (candidate == line) theme_dark.cursorBg(band) else band;
                    try testing.expectEqual(expected, win.readCell(gutter_cols, @intCast(index)).?.style.bg);
                } else {
                    for ([_]buffer_mod.SelectedVersion{ .old, .new }) |side| {
                        const candidate = @import("frame.zig").selectedSource(row, side);
                        const band = backgrounds[index][if (side == .old) 0 else 1];
                        const expected = if (side == version and candidate == line) theme_dark.cursorBg(band) else band;
                        const column: u16 = if (side == .old) side_gutter else 21 + side_gutter;
                        try testing.expectEqual(expected, win.readCell(column, @intCast(index)).?.style.bg);
                    }
                }
            }
        }
    };
}

test "Selection leaves skipped File headers unhighlighted in both layouts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a,
        \\diff --git a/added.zig b/added.zig
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/added.zig
        \\@@ -0,0 +1 @@
        \\+new
        \\diff --git a/deleted.zig b/deleted.zig
        \\deleted file mode 100644
        \\--- a/deleted.zig
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-old
    );
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for ([_]buffer_mod.SelectedVersion{ .old, .new }) |version| {
        const buf = try buffer_mod.buildWithComments(a, diff, layout, &.{}, .{ .selected_version = version });
        const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = layout, .width = 60 });
        var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 60, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        var nav = Nav.init(visual_rows.len, 12);
        nav.mark = 0;
        nav.cursor = visual_rows.len - 1;
        drawVisualPane(a, win, buf, visual_rows, theme_dark, nav);
        for (visual_rows, 0..) |row, index| {
            if (row.kind != .file_header) continue;
            const expected = if (buf.hasFileVersion(row.buffer_index, version)) theme_dark.cursorBg(theme_dark.file_header.bg) else theme_dark.file_header.bg;
            try testing.expectEqual(expected, win.readCell(0, @intCast(index)).?.style.bg);
        }
    };
}

test "Status Placeholder renders side, reason, and known or unavailable size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file: bbr.diff.File = .{ .old_path = "a.txt", .new_path = "a.txt", .status = .modified, .hunks = &.{} };
    const rows = [_]buffer_mod.Row{
        .{ .status_placeholder = .{
            .file = &file,
            .old = .{ .unavailable = .{ .unavailable = .{ .byte_size = 27, .reason = .{ .acquisition_failed = error.NotFound } } } },
        } },
        .{ .status_placeholder = .{
            .file = &file,
            .new = .{ .unavailable = .{ .unavailable = .{ .reason = .{ .acquisition_failed = error.NetworkError } } } },
        } },
    };
    const buf: Buffer = .{ .rows = &rows, .layout = .unified };
    var screen = try vaxis.Screen.init(a, .{ .rows = 2, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawPane(a, win, buf, theme_dark, Nav.init(rows.len, rows.len));

    try expectScreenText(win, 0, "Old content unavailable: acquisition failed (NotFound), 27 bytes");
    try expectScreenText(win, 1, "New content unavailable: acquisition failed (NetworkError), size unavailable");
}

test "SideBySide Status Placeholders render each side independently" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file: bbr.diff.File = .{ .old_path = "a.bin", .new_path = "a.bin", .status = .modified, .hunks = &.{} };
    const rows = [_]buffer_mod.Row{.{ .status_placeholder = .{
        .file = &file,
        .old = .{ .binary = 3 },
        .new = .{ .unavailable = .{ .unavailable = .{ .reason = .{ .acquisition_failed = error.NotFound } } } },
    } }};
    const buf: Buffer = .{ .rows = &rows, .layout = .side_by_side, .selected_version = .old, .selected_column = .{ .version = .old, .inner_gutter_edge = .right } };
    var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawPane(a, win, buf, theme_dark, Nav.init(1, 1));

    try testing.expectEqualStrings(" ", win.readCell(0, 0).?.char.grapheme);
    const left = win.child(.{ .x_off = 1, .width = win.width / 2 - 1, .height = 1 });
    try expectScreenText(left, 0, "Old content binary, 3 bytes");
    const right = win.child(.{ .x_off = win.width / 2 + 1, .width = win.width - (win.width / 2 + 1), .height = 1 });
    try expectScreenText(right, 0, "New content unavailable: acquisition failed");
}

test "binary Status Placeholder renders an unknown size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const added: bbr.diff.File = .{ .old_path = "/dev/null", .new_path = "a.bin", .status = .added, .hunks = &.{} };
    const removed: bbr.diff.File = .{ .old_path = "b.bin", .new_path = "/dev/null", .status = .removed, .hunks = &.{} };
    const rows = [_]buffer_mod.Row{
        .{ .status_placeholder = .{ .file = &added, .new = .{ .binary = null } } },
        .{ .status_placeholder = .{ .file = &removed, .old = .{ .binary = 7 } } },
    };
    const buf: Buffer = .{ .rows = &rows, .layout = .side_by_side };
    var screen = try vaxis.Screen.init(a, .{ .rows = 2, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawPane(a, win, buf, theme_dark, Nav.init(2, 2));

    const left = win.child(.{ .x_off = 1, .width = win.width / 2 - 1, .height = 2 });
    try expectScreenText(left, 0, "Old content absent");
    const right = win.child(.{ .x_off = win.width / 2 + 1, .width = win.width - (win.width / 2 + 1), .height = 2 });
    try expectScreenText(right, 0, "New content binary, size unavailable");
    try expectScreenText(left, 1, "Old content binary, 7 bytes");
    try expectScreenText(right, 1, "New content absent");
}

test "a modified line paints only its changed run with the emphasis band" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1 +1 @@
        \\-let value = 1;
        \\+let value = 2;
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.build(a, diff, .unified);

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{});

    // Pane rows: 0 header, 1 hunk, 2 removed, 3 added. Body starts after gutter.
    const px = sidebar_width + 1;
    const body_x = px + gutter_cols;
    // "let value = " is common (base band); the digit at the end is emphasized.
    // Column of the common prefix keeps the base removed band...
    try testing.expectEqual(theme_dark.removed.bg, win.readCell(body_x, 2).?.style.bg);
    // ...while the changed "1" (13 chars in: "let value = " is 12) gets the brighter band.
    try testing.expectEqual(theme_dark.removed_emphasis.bg, win.readCell(body_x + 12, 2).?.style.bg);
    // Same on the added side for "2".
    try testing.expectEqual(theme_dark.added_emphasis.bg, win.readCell(body_x + 12, 3).?.style.bg);
}

test "side-by-side draws old on the left, new on the right" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,2 @@
        \\ keep
        \\-let x = 1;
        \\+let x = 2;
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.build(a, diff, .side_by_side);

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{});

    // Pane starts at sidebar_width+1. Rows: 0 header, 1 hunk, 2 ctx, 3 modified.
    // Read the first body cell of each half (after its line-number gutter) — the
    // gutter cells and the col-0 cursor marker carry their own styles.
    const px = sidebar_width + 1;
    const pane_w = 80 - px;
    const half = pane_w / 2;
    const body_l = px + side_gutter;
    const body_r = px + (half + 1) + side_gutter;

    // Modified row (3): the common leading run keeps the base band — removed on
    // the left, added on the right.
    try testing.expectEqual(theme_dark.removed.bg, win.readCell(body_l, 3).?.style.bg);
    try testing.expectEqual(theme_dark.added.bg, win.readCell(body_r, 3).?.style.bg);

    // Context row (2): both halves are neutral.
    try testing.expect(win.readCell(body_l, 2).?.style.bg == .default);
    try testing.expect(win.readCell(body_r, 2).?.style.bg == .default);
}

test "the cursor source row is highlighted only for Selected Version, keeping band hue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,2 @@
        \\ keep
        \\-old
        \\+new
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.buildWithComments(a, diff, .unified, &.{}, .{ .selected_version = .old });

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    // Put the cursor on the removed line (pane row 3).
    var nav = Nav.init(buf.rows.len, 24);
    nav.cursor = 3;
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{});

    const px = sidebar_width + 1;
    const body_x = px + gutter_cols;

    // The removed band keeps its hue but is nudged to the cursor variant.
    const expected = theme_dark.cursorBg(theme_dark.removed.bg);
    try testing.expectEqual(expected, win.readCell(body_x, 3).?.style.bg);
    // The tint reaches the far edge of the row (whole-line highlight).
    try testing.expectEqual(expected, win.readCell(79, 3).?.style.bg);

    // The gutter carries the same cursor band, so the row is tinted from its
    // first cell.
    try testing.expectEqual(expected, win.readCell(px, 3).?.style.bg);

    // An off-cursor line keeps its untinted band.
    try testing.expectEqual(theme_dark.added.bg, win.readCell(body_x, 4).?.style.bg);
    var opposite = buf;
    opposite.selected_version = .new;
    draw(a, win, diff, opposite, theme_dark, nav, 0, &.{}, &.{});
    try testing.expectEqual(theme_dark.removed.bg, win.readCell(body_x, 3).?.style.bg);
}

test "a folded context run renders as a fold row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,12 +1,12 @@
        \\-a
        \\+A
        \\ c1
        \\ c2
        \\ c3
        \\ c4
        \\ c5
        \\ c6
        \\ c7
        \\ c8
        \\ c9
        \\ c10
        \\-b
        \\+B
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.buildWithComments(a, diff, .unified, &.{}, .{ .fold_context = true });

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{});

    // Find the fold row's screen position by scanning the buffer.
    var fold_row: ?u16 = null;
    for (buf.rows, 0..) |row, idx| {
        if (row == .disclosure and row.disclosure.kind == .fold) fold_row = @intCast(idx);
    }
    const fr = fold_row.?;
    const px = sidebar_width + 1;
    try testing.expectEqual(theme_dark.fold.bg, win.readCell(px + gutter_cols, fr).?.style.bg);
    // "  ⋯ …" — the ellipsis sits two columns into the body.
    try testing.expectEqualStrings("⋯", win.readCell(px + gutter_cols + 2, fr).?.char.grapheme);
}

test "sidebar highlights the selected file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/one.txt b/one.txt
        \\--- a/one.txt
        \\+++ b/one.txt
        \\@@ -1 +1 @@
        \\-a
        \\+b
        \\diff --git a/two.txt b/two.txt
        \\--- a/two.txt
        \\+++ b/two.txt
        \\@@ -1 +1 @@
        \\-c
        \\+d
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.build(a, diff, .unified);

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 1, &.{}, &.{}); // select second file

    // Selected row (sidebar row 1) carries the selected background.
    const sel = win.readCell(0, 1).?;
    try testing.expectEqual(theme_dark.sidebar_selected.bg, sel.style.bg);
    // The unselected row does not.
    const unsel = win.readCell(0, 0).?;
    try testing.expect(unsel.style.bg == .default);
}

const theme_dark = @import("theme.zig").dark;

test "the sidebar tallies comments per file and hides a zero count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/one.txt b/one.txt
        \\--- a/one.txt
        \\+++ b/one.txt
        \\@@ -1 +1 @@
        \\-a
        \\+b
        \\diff --git a/two.txt b/two.txt
        \\--- a/two.txt
        \\+++ b/two.txt
        \\@@ -1 +1 @@
        \\-c
        \\+d
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.build(a, diff, .unified);

    // Two comments on one.txt, none on two.txt.
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Ada", .body = "x", .anchor = .{ .path = "one.txt", .to = 1 } },
        .{ .id = 2, .author = "Bo", .body = "y", .anchor = .{ .path = "one.txt", .to = 1 } },
    };
    const threads = try bbr.review.buildThreads(a, &comments);
    // One pending draft on two.txt.
    const drafts = [_]bbr.review.Draft{
        .{ .local_id = 1, .kind = .comment, .body = "wip", .anchor = .{ .path = "two.txt", .to = 1 } },
    };

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, threads, &drafts);

    // Row 0 (one.txt) shows the comment tally bubble and the count "2", no drafts.
    try testing.expect(rowHasGrapheme(win, 0, "🗨"));
    try testing.expect(rowHasGrapheme(win, 0, "2"));
    try testing.expect(!rowHasGrapheme(win, 0, "✎"));
    // Row 1 (two.txt) has no comments (no bubble) but one draft (✎).
    try testing.expect(!rowHasGrapheme(win, 1, "🗨"));
    try testing.expect(rowHasGrapheme(win, 1, "✎"));
}

/// True if any cell in sidebar-width row `r` renders `g`.
fn rowHasGrapheme(win: Canvas, r: u16, g: []const u8) bool {
    var c: u16 = 0;
    while (c < sidebar_width) : (c += 1) {
        if (win.readCell(c, r)) |cell| {
            if (std.mem.eql(u8, cell.char.grapheme, g)) return true;
        }
    }
    return false;
}

test "the Composer Overlay draws its projected header and body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawComposerProjection(a, win, .{ .label = "New comment", .body = "looks good" }, theme_dark);

    // Modal geometry: 72×14 centered on 80×24 → origin (4, 5). Header row 0.
    const mx: u16 = (80 - 72) / 2;
    const my: u16 = (24 - 14) / 2;
    try testing.expectEqualStrings("✎", win.readCell(mx, my).?.char.grapheme);
    try testing.expectEqual(theme_dark.context.bg, win.readCell(mx, my).?.style.bg);
    // The body's first line sits one column in on the first body row.
    try testing.expectEqualStrings("l", win.readCell(mx + 1, my + 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.context.bg, win.readCell(mx + 1, my + 1).?.style.bg);
}

test "a pending draft renders in the draft band with its marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1 +1 @@
        \\-old
        \\+new
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const drafts = [_]bbr.review.Draft{
        .{ .local_id = 1, .kind = .comment, .body = "author it", .anchor = .{ .path = "a.txt", .to = 1, .commit = "c0" } },
    };
    const buf = try buffer_mod.buildWithComments(a, diff, .unified, &.{}, .{ .drafts = &drafts });

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{});

    // Find the draft row's screen position.
    var draft_row: ?u16 = null;
    for (buf.rows, 0..) |row, idx| {
        if (row == .draft and row.draft.part == .header) draft_row = @intCast(idx);
    }
    const dr = draft_row.?;
    const px = sidebar_width + 1;
    try testing.expectEqualStrings("✎", win.readCell(px + 4, dr).?.char.grapheme);
    try testing.expectEqual(theme_dark.draft.bg, win.readCell(px + 4, dr).?.style.bg);
}

test "picker overlay draws the query line and highlights the selection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const prs = [_]bbr.bitbucket.PullRequestSummary{
        .{ .id = 10, .title = "Add diff parser", .state = "OPEN", .author_display_name = "Ada", .source_branch = "feature/diff", .destination_branch = "main" },
        .{ .id = 11, .title = "Fix navigation", .state = "OPEN", .author_display_name = "Grace", .source_branch = "feature/nav", .destination_branch = "main" },
    };
    var picker = ListOverlay.openPullRequestPicker(a, 1, .{});
    defer picker.deinit();
    const summaries = try list_overlay_mod.PullRequestSummaries.create(a);
    summaries.prs = &prs;
    try picker.populatePullRequests(1, summaries);
    picker.moveDown(); // select the second entry

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawListOverlay(a, win, &picker, .{ .remote = true }, .system, &.{}, theme_dark);

    // Surface geometry: 62×20, centered on 80×24 → origin (9, 2). The query
    // row sits inside the input box at (10, 3). The entries start inside the
    // result box at (10, 6).
    const mx: u16 = 10;
    const qy: u16 = 3;
    const ey: u16 = 6;
    try testing.expectEqualStrings("›", win.readCell(mx, qy).?.char.grapheme);
    try testing.expectEqual(theme_dark.context.bg, win.readCell(mx, qy).?.style.bg);
    // The selected (second) entry carries the ▸ marker and the selected
    // background. The first entry does not.
    try testing.expectEqualStrings("▸", win.readCell(mx, ey + 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.picker_selected.bg, win.readCell(mx, ey + 1).?.style.bg);
    try testing.expectEqual(theme_dark.context.bg, win.readCell(mx, ey).?.style.bg);
}

test "Command Palette rows show a bold title, a regular description, and grey an unavailable Action" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const mx: u16 = 10;
    const qy: u16 = 3;
    const ey: u16 = 6;
    const local_review: presentation.ActionAvailability = .{ .remote = false };

    for ([_]struct { query: []const u8, title: []const u8, available: bool }{
        .{ .query = "toggle layout", .title = "Toggle Layout", .available = true },
        .{ .query = "submit review", .title = "Submit Review", .available = false },
    }) |case| {
        var palette = try ListOverlay.openCommandPalette(a, .diff);
        defer palette.deinit();
        palette.insert(case.query, &.{});
        win.clear();
        drawListOverlay(a, win, &palette, local_review, .system, &.{}, theme_dark);

        try testing.expectEqualStrings("›", win.readCell(mx, qy).?.char.grapheme);
        const title = win.readCell(mx + 2, ey).?;
        try testing.expectEqualStrings(case.title[0..1], title.char.grapheme);
        try testing.expect(title.style.bold);
        const description = win.readCell(mx + 2 + @as(u16, @intCast(case.title.len)) + 2, ey).?;
        try testing.expect(!description.style.bold);
        try testing.expect(!std.mem.eql(u8, " ", description.char.grapheme));
        const expected_fg = if (case.available) theme_dark.picker_selected.fg else theme_dark.gutter.fg;
        try testing.expectEqual(expected_fg, title.style.fg);
        try testing.expectEqual(expected_fg, description.style.fg);
        try testing.expectEqual(theme_dark.picker_selected.bg, title.style.bg);
    }
}

test "the Theme Overlay marks the Configured Theme and the screen repaints in the previewed Theme" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1);
    const session = try @import("session.zig").create(testing.allocator);
    session.source = .{ .remote = .{ .id = 1, .title = "Theme", .state = "OPEN", .author_display_name = "Ada", .source_branch = "feature", .destination_branch = "main", .source_commit = "source", .destination_commit = "base" } };
    session.header = .{ .title = "Theme", .source_ref = "feature", .base_ref = "main", .source_commit = "source", .base_commit = "base", .locator = "repo", .source_label = "Bitbucket" };
    session.diff = try bbr.diff.parse(session.arena.allocator(), "diff --git a/a.zig b/a.zig\n--- a/a.zig\n+++ b/a.zig\n@@ -1 +1 @@\n-old\n+new\n");
    try session.initializeEnrichment();
    var state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .configured_theme = .dark }, .{
        .initial = .{ .key = key, .session = session },
        .geometry = .{ .cols = 60, .rows = 24 },
    });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 60, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const themes = @import("theme.zig");

    try state.dispatch(.{ .action = .open_theme_overlay });
    try state.dispatch(.{ .key = .{ .codepoint = keymap.special.down } });
    var projection = state.projection();
    try testing.expectEqual(ThemeId.light, projection.theme);
    drawReview(a, win, projection.review.?, themes.value(projection.theme), 0);
    try testing.expect(screenHasBackground(win, themes.light.added.bg));
    try testing.expect(!screenHasBackground(win, themes.dark.added.bg));

    drawListOverlay(a, win, projection.list_overlay.?, projection.action_availability, projection.configured_theme, &.{}, themes.value(projection.theme));
    // "dark" is the first Theme row after "system".
    const themes_at = @import("frame.zig").listOverlayTarget(.{ .cols = 60, .rows = 24 }, projection.list_overlay.?.box()).?.entries;
    try testing.expectEqualStrings("d", win.readCell(themes_at.x + 2, themes_at.y + 1).?.char.grapheme);
    try testing.expectEqualStrings("(", win.readCell(themes_at.x + 8, themes_at.y + 1).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(themes_at.x + 8, themes_at.y).?.char.grapheme);

    try state.dispatch(.{ .key = .{ .codepoint = keymap.special.escape } });
    projection = state.projection();
    try testing.expectEqual(ThemeId.dark, projection.theme);
    win.clear();
    drawReview(a, win, projection.review.?, themes.value(projection.theme), 0);
    try testing.expect(screenHasBackground(win, themes.dark.added.bg));

    try state.dispatch(.{ .action = .open_file_finder });
    projection = state.projection();
    win.clear();
    drawListOverlay(a, win, projection.list_overlay.?, projection.action_availability, projection.configured_theme, projection.review.?.diff.files, themes.value(projection.theme));
    const files_at = @import("frame.zig").listOverlayTarget(.{ .cols = 60, .rows = 24 }, projection.list_overlay.?.box()).?.entries;
    try expectScreenText(win.child(.{ .x_off = files_at.x + 2, .y_off = files_at.y }), 0, "a.zig");
}

fn screenHasBackground(win: Canvas, bg: vaxis.Cell.Color) bool {
    for (0..win.height) |row| for (0..win.width) |col| {
        if (std.meta.eql(win.readCell(@intCast(col), @intCast(row)).?.style.bg, bg)) return true;
    };
    return false;
}

test "a loading picker shows its single-glyph spinner beside the placeholder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var picker = ListOverlay.openPullRequestPicker(a, 1, .{});
    defer picker.deinit();

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawListOverlay(a, win, &picker, .{ .remote = true }, .system, &.{}, theme_dark);

    // The first entry row, at (10, 6), carries "  loading…".
    const mx: u16 = 10;
    const ey: u16 = 6;
    try testing.expectEqualStrings("L", win.readCell(mx + 2, ey).?.char.grapheme);
    try testing.expectEqualStrings(picker.pull_request_picker.spinnerGlyph(), win.readCell(mx, ey).?.char.grapheme);
}

test "every Overlay surface has a rounded border" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Check = struct {
        fn corners(win: Canvas, rect: @import("frame.zig").Rect) !void {
            try testing.expect(!rect.isEmpty());
            const right = rect.x + rect.width - 1;
            const bottom = rect.y + rect.height - 1;
            try testing.expectEqualStrings("╭", win.readCell(rect.x, rect.y).?.char.grapheme);
            try testing.expectEqualStrings("╮", win.readCell(right, rect.y).?.char.grapheme);
            try testing.expectEqualStrings("╰", win.readCell(rect.x, bottom).?.char.grapheme);
            try testing.expectEqualStrings("╯", win.readCell(right, bottom).?.char.grapheme);
        }
    };
    for ([_][2]u16{ .{ 120, 40 }, .{ 50, 12 } }) |size| {
        var screen = try vaxis.Screen.init(a, .{ .rows = size[1], .cols = size[0], .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        try Check.corners(win, view_paint.paint(layouts.ListSlot, layouts.listOverlay, layouts.ListOverlay{ .box = .{ .width = 60, .height = 16 } }, win, theme_dark).get(.surface).border);
        for ([_]layouts.Dialog{ layouts.composer, layouts.submit_progress, layouts.submit_result }) |dialog|
            try Check.corners(win, view_paint.paint(layouts.DialogSlot, layouts.dialog, dialog, win, theme_dark).get(.surface).border);
        try Check.corners(win, view_paint.paint(layouts.LoadingSlot, layouts.loading, {}, win, theme_dark).get(.surface).border);
        try Check.corners(win, view_paint.paint(layouts.HelpSlot, layouts.help, layouts.Help{ .rows = 20 }, win, theme_dark).get(.surface).border);
        try Check.corners(win, view_paint.paint(layouts.SubmissionSlot, layouts.submission, {}, win, theme_dark).get(.surface).border);
        try Check.corners(win, view_paint.paint(layouts.SearchSlot, layouts.reviewSearch, layouts.ReviewSearch{}, win, theme_dark).get(.surface).border);
    }
}

test "an input Overlay is a bordered input box above a bordered result list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frame = @import("frame.zig");
    const Check = struct {
        fn shape(win: Canvas, surface: frame.Rect, query: frame.Rect, title: []const u8) !void {
            try testing.expect(!surface.isEmpty());
            const bottom = surface.y + surface.height - 1;
            try testing.expectEqualStrings("╭", win.readCell(surface.x, surface.y).?.char.grapheme);
            try testing.expectEqualStrings("╰", win.readCell(surface.x, surface.y + 2).?.char.grapheme);
            try testing.expectEqualStrings("╭", win.readCell(surface.x, surface.y + 3).?.char.grapheme);
            try testing.expectEqualStrings("╰", win.readCell(surface.x, bottom).?.char.grapheme);
            try testing.expectEqual(surface.x + 1, query.x);
            try testing.expectEqual(surface.y + 1, query.y);
            var top: [1024]u8 = undefined;
            var len: usize = 0;
            for (0..surface.width) |col| {
                const grapheme = win.readCell(surface.x + @as(u16, @intCast(col)), surface.y).?.char.grapheme;
                @memcpy(top[len..][0..grapheme.len], grapheme);
                len += grapheme.len;
            }
            try testing.expect(std.mem.indexOf(u8, top[0..len], title) != null);
        }
    };
    var overlays = [_]struct { overlay: ListOverlay, title: []const u8 }{
        .{ .overlay = ListOverlay.openPullRequestPicker(a, 1, .{}), .title = " Pull Requests " },
        .{ .overlay = try ListOverlay.openFileFinder(a, &.{}), .title = " File Finder " },
        .{ .overlay = try ListOverlay.openCommandPalette(a, .diff), .title = " Command Palette " },
        .{ .overlay = try ListOverlay.openTheme(a, .dark), .title = " Theme " },
    };
    for ([_][2]u16{ .{ 120, 40 }, .{ 50, 12 } }) |size| {
        var screen = try vaxis.Screen.init(a, .{ .rows = size[1], .cols = size[0], .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        for (&overlays) |*case| {
            win.clear();
            drawListOverlay(a, win, &case.overlay, .{ .remote = true }, .system, &.{}, theme_dark);
            const target = frame.listOverlayTarget(.{ .cols = size[0], .rows = size[1] }, case.overlay.box()).?;
            try testing.expectEqualStrings("›", win.readCell(target.rect.x + 1, target.rect.y + 1).?.char.grapheme);
            try Check.shape(win, target.rect, .{ .x = target.rect.x + 1, .y = target.rect.y + 1 }, case.title);
            try testing.expectEqual(target.rect.y + 4, target.entries.y);
        }
        win.clear();
        const rects = view_paint.paint(layouts.SearchSlot, layouts.reviewSearch, layouts.ReviewSearch{}, win, theme_dark);
        try Check.shape(win, rects.get(.surface).border, rects.get(.query).content, " Review Search ");
    }
}

test "every Overlay paints the Theme base background" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frame = @import("frame.zig");
    const view = view_mod;
    const geometry: frame.Geometry = .{ .cols = 120, .rows = 40 };
    const area: view.Rect = .{ .width = geometry.cols, .height = geometry.rows };
    const backdrop: vaxis.Cell.Color = .{ .rgb = .{ 1, 2, 3 } };
    const Check = struct {
        fn surface(win: Canvas, rect: frame.Rect, base: vaxis.Cell.Color, highlight: frame.Rect) !void {
            try testing.expect(!rect.isEmpty());
            for (rect.y..rect.y + rect.height) |row| for (rect.x..rect.x + rect.width) |col| {
                const inside_highlight = row >= highlight.y and row < highlight.y + highlight.height and col >= highlight.x and col < highlight.x + highlight.width;
                if (!inside_highlight) {
                    const style = win.readCell(@intCast(col), @intCast(row)).?.style;
                    try testing.expectEqual(base, style.bg);
                    try testing.expect(!style.reverse);
                }
            };
        }
    };
    const prs = [_]bbr.bitbucket.PullRequestSummary{
        .{ .id = 10, .title = "Add diff parser", .state = "OPEN", .author_display_name = "Ada", .source_branch = "feature/diff", .destination_branch = "main" },
        .{ .id = 11, .title = "Fix navigation", .state = "OPEN", .author_display_name = "Grace", .source_branch = "feature/nav", .destination_branch = "main" },
    };
    var picker = ListOverlay.openPullRequestPicker(a, 1, .{});
    defer picker.deinit();
    const summaries = try list_overlay_mod.PullRequestSummaries.create(a);
    summaries.prs = &prs;
    try picker.populatePullRequests(1, summaries);
    picker.moveDown();
    const target = frame.listOverlayTarget(geometry, picker.box()).?;
    const selected: frame.Rect = .{ .x = target.entries.x, .y = target.entries.y + 1, .width = target.entries.width, .height = 1 };
    const search = frame.reviewSearchGeometry(geometry).?;
    const key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1);

    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        const base = theme.context.bg;

        win.fill(.{ .style = .{ .bg = backdrop } });
        drawListOverlay(a, win, &picker, .{ .remote = true }, .system, &.{}, theme);
        try Check.surface(win, target.rect, base, selected);

        win.fill(.{ .style = .{ .bg = backdrop } });
        drawReviewSearch(a, win, .{ .query = "needle", .occurrences = &.{}, .results = &.{}, .candidate_count = 0, .selected = null, .list_scroll = 0, .list_total = 0, .preview_scroll = 0, .pending = false, .geometry = search }, theme);
        try Check.surface(win, search.rect, base, .{});

        win.fill(.{ .style = .{ .bg = backdrop } });
        drawComposerProjection(a, win, .{ .label = "New comment", .body = "looks good" }, theme);
        try Check.surface(win, view.solve(layouts.DialogSlot, layouts.dialog, layouts.composer, area).get(.surface).border, base, .{});

        win.fill(.{ .style = .{ .bg = backdrop } });
        drawSubmit(a, win, theme, 1, 3);
        try Check.surface(win, view.solve(layouts.DialogSlot, layouts.dialog, layouts.submit_progress, area).get(.surface).border, base, .{});

        win.fill(.{ .style = .{ .bg = backdrop } });
        drawSubmitResult(a, win, theme, 2, 1, 0, null, false);
        try Check.surface(win, view.solve(layouts.DialogSlot, layouts.dialog, layouts.submit_result, area).get(.surface).border, base, .{});

        win.fill(.{ .style = .{ .bg = backdrop } });
        var help = try help_mod.State.init(a, .default);
        defer help.deinit();
        drawHelp(a, win, theme, help.view(), .{ .remote = true });
        try Check.surface(win, view.solve(layouts.HelpSlot, layouts.help, help.view().layout(), area).get(.surface).border, base, .{});

        win.fill(.{ .style = .{ .bg = backdrop } });
        drawLoading(a, win, 42, theme, null);
        try Check.surface(win, view.solve(layouts.LoadingSlot, layouts.loading, {}, area).get(.surface).border, base, .{});

        win.fill(.{ .style = .{ .bg = backdrop } });
        drawSubmissionTree(a, win, theme, .{ .operation_id = 1, .key = key, .items = &.{}, .selected = 0, .completion = null, .posted = 0, .failed = 0, .skipped = 0, .outcome_unknown = 0 });
        try Check.surface(win, view.solve(layouts.SubmissionSlot, layouts.submission, {}, area).get(.surface).border, base, .{});
    }
}

test "the boot loading view floats a Loading PR dialog" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawLoading(a, win, 42, theme_dark, null);

    // Dialog: 48×3 centered on 80×24 → x=16, y=10. The text sits inside the
    // rounded border on row 11 after one leading space, so 'L' is at col 18.
    try testing.expectEqualStrings("╭", win.readCell(16, 10).?.char.grapheme);
    try testing.expectEqualStrings("L", win.readCell(18, 11).?.char.grapheme);
    try testing.expectEqualStrings("#", win.readCell(29, 11).?.char.grapheme);

    // With a status message the id-prefixed error takes its place.
    var screen2 = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen2.deinit(a);
    const win2 = headlessWindow(&screen2);
    drawLoading(a, win2, 42, theme_dark, "NotFound");
    try testing.expectEqualStrings("P", win2.readCell(18, 11).?.char.grapheme);
}

test "sidebar prefix shows selection marker and status, borrowing no stack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/one.txt b/one.txt
        \\--- a/one.txt
        \\+++ b/one.txt
        \\@@ -1 +1 @@
        \\-a
        \\+b
        \\diff --git a/gone.txt b/gone.txt
        \\deleted file mode 100644
        \\--- a/gone.txt
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-x
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const buf = try buffer_mod.build(a, diff, .unified);

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{}); // first file selected

    // Row 0: selected → ">", modified → "M". Read back after draw (the bug this
    // guards against was borrowing a per-iteration stack buffer, which showed
    // the *last* file's prefix on every row).
    try testing.expectEqualStrings(">", win.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("M", win.readCell(2, 0).?.char.grapheme);
    // Row 1: not selected → " ", deleted → "D".
    try testing.expectEqualStrings(" ", win.readCell(0, 1).?.char.grapheme);
    try testing.expectEqualStrings("D", win.readCell(2, 1).?.char.grapheme);

    // A deleted file shows its real name, NOT the diff's `/dev/null` new side.
    try testing.expectEqualStrings("g", win.readCell(4, 1).?.char.grapheme);

    // The name is colored by change kind: modified → yellow, removed → red.
    try testing.expectEqual(theme_dark.status_modified, win.readCell(4, 0).?.style.fg);
    try testing.expectEqual(theme_dark.status_removed, win.readCell(4, 1).?.style.fg);
}

test "focused Pane frames and File Tree tallies use Frame-owned geometry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 32, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const panes = @import("frame.zig").paneRects(.{ .cols = 32, .rows = 8 });
    _ = view_paint.paint(layouts.PaneSlot, layouts.panes, layouts.Panes{ .sidebar_focused = true }, win, theme_dark);
    try testing.expectEqualStrings("╭", win.readCell(panes.sidebar.x, 0).?.char.grapheme);
    try testing.expect(win.readCell(panes.sidebar.x, 0).?.style.bold);
    try testing.expect(!win.readCell(panes.diff.x, 0).?.style.bold);
    try testing.expectEqualStrings("│", win.readCell(panes.sidebar.x, 1).?.char.grapheme);
    try testing.expectEqualStrings("│", win.readCell(panes.diff.x, 1).?.char.grapheme);
    try testing.expectEqual(@as(u16, 1), panes.sidebar_content.y);
    try testing.expectEqual(@as(u16, 1), panes.diff_content.y);

    const entries = [_]@import("file_tree.zig").Entry{.{
        .identity = .{ .file = 0 },
        .parent = null,
        .depth = 0,
        .label = "long-name…",
        .active = true,
        .status = .modified,
        .comments = 3,
        .drafts = 1,
        .tally = "●3 ✎1",
        .tally_width = 5,
    }};
    const content = childRect(win, panes.sidebar_content);
    drawFileTree(content, .{ .entries = &entries, .cursor = 0, .scroll = 0, .viewport = content.height }, .diff_pane, theme_dark);
    try testing.expectEqualStrings("1", content.readCell(content.width - 1, 0).?.char.grapheme);
    try testing.expectEqualStrings("●", content.readCell(content.width - 5, 0).?.char.grapheme);
}

test "M22 read the File Tree weight follows File Read State on every row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 4, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const Entry = @import("file_tree.zig").Entry;
    for (@import("theme.zig").builtins) |builtin| for ([_]bool{ false, true }) |unread| {
        const theme = builtin.value;
        // Row 0 is the active row, row 1 the cursor row, and row 2 a plain row with the opposite state.
        const entries = [_]Entry{
            .{ .identity = .{ .file = 0 }, .parent = null, .depth = 0, .label = "a.zig", .active = true, .unread = unread, .status = .modified, .tally = "●1", .tally_width = 2 },
            .{ .identity = .{ .file = 1 }, .parent = null, .depth = 0, .label = "b.zig", .unread = unread, .status = .added },
            .{ .identity = .{ .file = 2 }, .parent = null, .depth = 0, .label = "c.zig", .unread = !unread, .status = .removed },
        };
        win.clear();
        drawFileTree(win, .{ .entries = &entries, .cursor = 1, .scroll = 0, .viewport = 4 }, .diff_pane, theme);
        for (entries, 0..) |entry, row| {
            const row_style = if (row < 2) theme.sidebar_selected else theme.sidebar_item;
            for (0..win.width) |col| {
                const cell = win.readCell(@intCast(col), @intCast(row)).?;
                try testing.expectEqual(entry.unread, cell.style.bold);
                try testing.expectEqual(row_style.bg, cell.style.bg);
            }
            try testing.expectEqual(row_style.fg, win.readCell(3, @intCast(row)).?.style.fg);
            try testing.expectEqual(theme.statusColor(entry.status.?), win.readCell(1, @intCast(row)).?.style.fg);
        }
    };
}

test "M22 read Directory row weight follows descendants in every Theme including selected rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 3, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const Entry = @import("file_tree.zig").Entry;
    for (@import("theme.zig").builtins) |builtin| for ([_]bool{ false, true }) |unread| {
        const theme = builtin.value;
        const entries = [_]Entry{
            .{ .identity = .{ .directory = "src" }, .parent = null, .depth = 0, .label = "src/", .expanded = true, .active_descendant = true, .unread = unread },
            .{ .identity = .{ .directory = "docs" }, .parent = null, .depth = 0, .label = "docs/", .unread = unread },
            .{ .identity = .{ .directory = "test" }, .parent = null, .depth = 0, .label = "test/", .unread = !unread },
        };
        for (0..entries.len) |cursor| {
            win.clear();
            drawFileTree(win, .{ .entries = &entries, .cursor = cursor, .viewport = 3 }, .diff_pane, theme);
            for (entries, 0..) |entry, row| {
                const row_style = if (row == cursor) theme.sidebar_selected else theme.sidebar_item;
                for (0..win.width) |col| {
                    const cell = win.readCell(@intCast(col), @intCast(row)).?;
                    try testing.expectEqual(entry.unread, cell.style.bold);
                    try testing.expectEqual(row_style.fg, cell.style.fg);
                    try testing.expectEqual(row_style.bg, cell.style.bg);
                }
            }
        }
    };
}

test "File header junctions keep the DiffPane border style" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file: bbr.diff.File = .{ .old_path = "a.zig", .new_path = "a.zig", .status = .modified, .hunks = &.{} };
    const rows = [_]Row{.{ .file_header = .{ .file = &file, .path = file.new_path } }};
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, &rows, .bytes, .{ .layout = .unified, .width = 10 });
    var screen = try vaxis.Screen.init(a, .{ .rows = 6, .cols = 16, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const outer: @import("frame.zig").Rect = .{ .x = 2, .y = 0, .width = 12, .height = 6 };
    const content: @import("frame.zig").Rect = .{ .x = 3, .y = 2, .width = 10, .height = 3 };

    const BodySlot = enum { body };
    const framed = struct {
        fn tree(focused: bool, area: @import("view.zig").Rect, visitor: anytype) void {
            const V = @import("view.zig").View(BodySlot);
            const stroke: @import("view.zig").Stroke = .{ .focused = focused };
            const root: V = .{
                .margin = @import("view.zig").Edges.sides(2),
                .border = .{ .stroke = stroke },
                .composition = .{ .flow = .{} },
                .children = &.{ .{ .composition = .{ .rule = stroke } }, .{ .slot = .body } },
            };
            @import("view.zig").walk(BodySlot, &root, area, visitor);
        }
    };
    for ([_]bool{ false, true }) |focused| {
        const body = view_paint.paint(BodySlot, framed.tree, focused, win, theme_dark).get(.body).content;
        try testing.expectEqual(content, body);
        joinSectionRules(win, outer, content, visual_rows, Nav.init(visual_rows.len, content.height));

        try testing.expectEqualStrings("├", win.readCell(outer.x, content.y).?.char.grapheme);
        try testing.expectEqualStrings("┤", win.readCell(outer.x + outer.width - 1, content.y).?.char.grapheme);
        try testing.expectEqual(win.readCell(outer.x, content.y + 1).?.style, win.readCell(outer.x, content.y).?.style);
        try testing.expectEqual(win.readCell(outer.x + outer.width - 1, content.y + 1).?.style, win.readCell(outer.x + outer.width - 1, content.y).?.style);
    }
}

test "File and PR Comment headers end in DiffPane border rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file: bbr.diff.File = .{ .old_path = "a.zig", .new_path = "a.zig", .status = .modified, .hunks = &.{} };
    var theme = theme_dark;
    theme.section_rule = theme.pane_border_focused;
    var screen = try vaxis.Screen.init(a, .{ .rows = 2, .cols = 30, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawRow(a, win, 0, .unified, null, .{ .file_header = .{ .file = &file, .path = file.new_path } }, theme, .{});
    drawRow(a, win, 1, .unified, null, .{ .section = .{ .kind = .pr_comments, .count = 2 } }, theme, .{});

    try testing.expectEqualStrings("─", win.readCell(win.width - 1, 0).?.char.grapheme);
    try testing.expectEqual(theme.pane_border_focused.fg, win.readCell(win.width - 1, 0).?.style.fg);
    try testing.expectEqualStrings("P", win.readCell(3, 1).?.char.grapheme);
    try testing.expectEqual(theme.file_header.fg, win.readCell(3, 1).?.style.fg);
    try testing.expectEqualStrings("─", win.readCell(win.width - 1, 1).?.char.grapheme);
    try testing.expectEqual(theme.pane_border_focused.fg, win.readCell(win.width - 1, 1).?.style.fg);
}

test "M23 ancestry renders shared offsets and visible capped depth with search cells" {
    const cases = [_]struct { width: u16, depth: usize, indent: usize }{
        .{ .width = 100, .depth = 2, .indent = 9 },
        .{ .width = 60, .depth = 2, .indent = 5 },
        .{ .width = 40, .depth = 2, .indent = 1 },
        .{ .width = 60, .depth = 20, .indent = 16 },
    };
    for (cases) |case| for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var comments: [21]bbr.review.Comment = undefined;
        for (comments[0 .. case.depth + 1], 0..) |*comment, index| comment.* = .{
            .id = index + 1,
            .parent_id = if (index == 0) null else index,
            .author = "author with a name longer than the available header width at the indentation cap",
            .body = "bodyabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" ** 3,
        };
        const threads = try bbr.review.buildThreads(a, comments[0 .. case.depth + 1]);
        const diff: bbr.diff.Diff = .{ .files = &.{} };
        const buf = try buffer_mod.buildWithComments(a, diff, layout, threads, .{ .card_width = case.width, .collapsed_rows = 1 });
        var screen = try vaxis.Screen.init(a, .{ .rows = 120, .cols = case.width + 29, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        for (@import("theme.zig").builtins) |builtin| {
            draw(a, win, diff, buf, builtin.value, Nav.init(buf.rows.len, 120), 0, threads, &.{});
            for (buf.rows, 0..) |row, index| if (row == .comment and row.comment.owner.comment == case.depth + 1) {
                const card = row.comment;
                if (card.hidden_indicator) continue;
                const left = 29 + case.indent;
                const start = left + 2;
                if (card.part == .header and (case.indent == 1 or case.depth == 20)) {
                    var text: std.ArrayList(u8) = .empty;
                    for (start..win.width) |col| try text.appendSlice(a, win.readCell(@intCast(col), @intCast(index)).?.char.grapheme);
                    const label = try std.fmt.allocPrint(a, "depth {d}", .{case.depth});
                    try testing.expect(std.mem.indexOf(u8, text.items, label) != null);
                } else {
                    const cell: struct { col: usize, text: []const u8 } = switch (card.part) {
                        .header => .{ .col = left + 3, .text = "a" },
                        .body => .{ .col = start, .text = "b" },
                        .disclosure_footer => .{ .col = left, .text = "╰" },
                        else => unreachable,
                    };
                    try testing.expectEqualStrings(cell.text, win.readCell(@intCast(cell.col), @intCast(index)).?.char.grapheme);
                }
                if (card.part == .body) {
                    const pane = win.child(.{ .x_off = 29, .width = case.width, .height = 120 });
                    drawReviewCardSearchRange(pane, @intCast(index), card, .{
                        .visual_row = index,
                        .relation = .neutral,
                        .source = .{ .start = 0, .end = 4 },
                        .row = .{ .start = 0, .end = 4 },
                        .active = true,
                    }, true, builtin.value);
                    try testing.expectEqualDeep(builtin.value.search_active, win.readCell(@intCast(start), @intCast(index)).?.style.bg);
                    try testing.expect(!std.meta.eql(builtin.value.search_active, win.readCell(@intCast(start - 1), @intCast(index)).?.style.bg));
                }
            };
        }
    };
}

test "ReviewCard wide grapheme keeps the DiffPane right border" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const session = try @import("session.zig").create(testing.allocator);
    const a = session.arena.allocator();
    session.source = .{ .remote = .{
        .id = 1,
        .title = "Border test",
        .state = "OPEN",
        .author_display_name = "Reviewer",
        .source_branch = "feature",
        .destination_branch = "main",
        .source_commit = "source",
        .destination_commit = "destination",
    } };
    session.header = .{
        .title = "Border test",
        .source_ref = "feature",
        .base_ref = "main",
        .source_commit = "source",
        .base_commit = "destination",
        .author = "Reviewer",
        .locator = "repo",
        .source_label = "Bitbucket",
        .pull_request_id = 1,
    };
    session.diff = try bbr.diff.parse(a,
        \\diff --git a/a.zig b/a.zig
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -1 +1 @@
        \\-old
        \\+new
    );
    const comments = try a.alloc(bbr.review.Comment, 1);
    comments[0] = .{ .id = 1, .author = "Ada", .body = "aaaaaaaaaaaaaaaaaaaaaaaa⚠️" };
    session.threads = try bbr.review.buildThreads(a, comments);
    try session.initializeEnrichment();

    var state = try presentation.Presentation.init(testing.allocator, .{
        .reviews = store.store(),
        .cell_metrics = terminal_cell_metrics,
    }, .{
        .initial = .{ .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1), .session = session },
        .geometry = .{ .cols = 60, .rows = 16 },
    });
    defer state.deinit();
    const review = state.projection().review.?;

    var projected_body_rows: usize = 0;
    for (review.buffer.rows) |row| if (row == .comment and row.comment.part == .body) {
        projected_body_rows += 1;
    };
    try testing.expectEqual(@as(usize, 2), projected_body_rows);

    var screen = try vaxis.Screen.init(a, .{ .rows = 16, .cols = 60, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    drawReview(a, win, review, theme_dark, 0);

    var body_row: ?usize = null;
    for (review.frame.visual_rows, 0..) |visual, index| {
        const row = review.buffer.rows[visual.buffer_index];
        if (row == .comment and row.comment.part == .body) {
            body_row = index;
            break;
        }
    }
    const screen_row: u16 = review.frame.panes.diff_content.y + @as(u16, @intCast(body_row.? - review.navigation.scroll));
    const right = review.frame.panes.diff.x + review.frame.panes.diff.width - 1;
    try testing.expectEqualStrings("│", win.readCell(right, screen_row).?.char.grapheme);
    try testing.expectEqualStrings("│", win.readCell(right - 2, screen_row).?.char.grapheme);
}

test "M23 highlighting syntax foreground preserves tab cells and interaction backgrounds in every Theme" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const card_mod = @import("review_card.zig");
    const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = "```TS\na\tb\n```" };
    const body = try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, comment.body));
    const rows = try card_mod.project(a, body, .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = .comment, .header = "Ada", .content_width = 60, .metrics = terminal_cell_metrics, .collapsed_rows = 0 });
    var screen = try vaxis.Screen.init(a, .{ .rows = 4, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const spans = [_]@import("code_highlighting.zig").SourceSpan{.{ .source = .{ .start = 6, .end = 9 }, .capture = bbr.highlight.Capture.init(1, "keyword") }};
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewCard(a, win, 1, rows[1], cursorRowTheme(theme), .{});
        drawReviewCardSyntax(win, 1, rows[1], &spans, theme);
        drawReviewCardSearchRange(win, 1, rows[1], .{ .visual_row = 1, .relation = .neutral, .source = .{ .start = 7, .end = 8 }, .row = .{ .start = 0, .end = 1 }, .active = true }, true, theme);
        for (3..6) |col| {
            try testing.expectEqual(theme.search_active, win.readCell(@intCast(col), 1).?.style.bg);
            try expectComposedForeground(theme, theme.syntax_keyword, win.readCell(@intCast(col), 1).?.style);
        }
        try testing.expectEqual(theme.cursorBg(theme.code_background), win.readCell(2, 1).?.style.bg);
        try expectComposedForeground(theme, theme.syntax_keyword, win.readCell(2, 1).?.style);
        try testing.expectEqualStrings("b", win.readCell(6, 1).?.char.grapheme);
    }
}

test "M23 highlighting selected Suggestion Preview uses shared syntax and retains its label background and search foreground" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1);
    try store.store().put(key.identity().remote, .{ .local_id = 7, .kind = .comment, .scope = .{ .@"inline" = .{ .path = "before.js", .to = 1 } }, .body = "```suggestion\nconst\tvalue = 1; // :mask: **literal**\n```" });
    const session = try @import("session.zig").create(testing.allocator);
    session.source = .{ .remote = .{ .id = 1, .title = "Code", .state = "OPEN", .author_display_name = "Ada", .source_branch = "feature", .destination_branch = "main", .source_commit = "source", .destination_commit = "base" } };
    session.header = .{ .title = "Code", .source_ref = "feature", .base_ref = "main", .source_commit = "source", .base_commit = "base", .locator = "repo", .source_label = "Bitbucket" };
    session.diff = try bbr.diff.parse(session.arena.allocator(), "diff --git a/a.zig b/a.zig\n--- a/a.zig\n+++ b/a.zig\n@@ -1 +1 @@\n-old\n+new\n");
    try session.initializeEnrichment();
    var state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .cell_metrics = terminal_cell_metrics }, .{
        .initial = .{ .key = key, .session = session },
        .geometry = .{ .cols = 120, .rows = 40 },
    });
    defer state.deinit();
    try state.dispatch(.{ .action = .open_review_search });
    try state.dispatch(.{ .key = .{ .codepoint = 'c', .text = "const" } });
    var scan = state.takeCommand().?;
    while (scan == .build_buffer_disclosure) {
        scan.build_buffer_disclosure.build();
        try state.dispatch(.{ .buffer_disclosure_built = scan.build_buffer_disclosure });
        scan = state.takeCommand().?;
    }
    const completed = presentation.executeBufferSearchScan(testing.allocator, &scan.scan_buffer_search);
    scan.deinit();
    try state.dispatch(.{ .buffer_search_scanned = completed });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 40, .cols = 120, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const before = state.projection();
    const preview = childRect(win, before.review_search.?.geometry.preview);
    drawReviewSearch(a, win, before.review_search.?, theme_dark);
    try testing.expectEqualStrings("s", preview.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("c", preview.readCell(0, 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.suggestion.fg, preview.readCell(0, 1).?.style.fg);
    var command = state.takeCommand().?;
    while (command == .enrich_file) command = state.takeCommand().?;
    const job = command.highlight_code;
    try testing.expectEqualStrings("before.js", job.path);
    var highlighter = @import("../highlight/tree_sitter_highlighter.zig").TreeSitterHighlighter.init(testing.allocator, testing.io, null, null, .{});
    defer highlighter.deinit();
    try state.dispatch(.{ .code_highlight_completed = job.execute(highlighter.highlighter()) });
    const after = state.projection();
    try testing.expectEqual(before.review.?.frame.visual_rows.ptr, after.review.?.frame.visual_rows.ptr);
    try testing.expectEqualDeep(before.review.?.navigation, after.review.?.navigation);
    try testing.expectEqualDeep(before.review_search.?.occurrences[0], after.review_search.?.occurrences[0]);
    try testing.expectEqual(after.review.?.frame.code_highlights[0].spans.ptr, after.review_search.?.code_highlights[0].spans.ptr);
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        drawReviewSearch(a, win, after.review_search.?, theme);
        try testing.expectEqualStrings("s", preview.readCell(0, 0).?.char.grapheme);
        try testing.expectEqual(theme.suggestion.bg, preview.readCell(0, 0).?.style.bg);
        try expectComposedForeground(theme, theme.syntax_keyword, preview.readCell(0, 1).?.style);
        try testing.expectEqual(theme.search_active, preview.readCell(0, 1).?.style.bg);
        try testing.expectEqual(theme.cursorBg(theme.suggestion.bg), preview.readCell(10, 1).?.style.bg);
    }
}

test "M23 highlighting published Frame renders real syntax through wrapping Selection search and Theme changes" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1);
    try store.store().put(key.identity().remote, .{ .local_id = 1, .kind = .comment, .scope = .review, .body = "```TS\nconst\tx = 1; // enough code to wrap across several rows\n```" });
    const session = try @import("session.zig").create(testing.allocator);
    session.source = .{ .remote = .{ .id = 1, .title = "Code", .state = "OPEN", .author_display_name = "Ada", .source_branch = "feature", .destination_branch = "main", .source_commit = "source", .destination_commit = "base" } };
    session.header = .{ .title = "Code", .source_ref = "feature", .base_ref = "main", .source_commit = "source", .base_commit = "base", .locator = "repo", .source_label = "Bitbucket" };
    session.diff = try bbr.diff.parse(session.arena.allocator(), "diff --git a/a.zig b/a.zig\n--- a/a.zig\n+++ b/a.zig\n@@ -1 +1 @@\n-old\n+new\n");
    try session.initializeEnrichment();
    var state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .comments_collapsed_rows = 0, .cell_metrics = terminal_cell_metrics }, .{
        .initial = .{ .key = key, .session = session },
        .geometry = .{ .cols = 48, .rows = 24 },
    });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 48, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const plain = state.projection().review.?;
    var code_row: ?usize = null;
    var wrapped_rows: usize = 0;
    for (plain.frame.visual_rows, 0..) |visual, index| {
        const row = plain.buffer.rows[visual.buffer_index];
        if (row == .draft and row.draft.part == .code_body) {
            if (code_row == null) code_row = index;
            wrapped_rows += 1;
        }
    }
    try testing.expect(wrapped_rows > 1);
    for (0..code_row.?) |_| try state.dispatch(.{ .action = .down });
    const x = plain.frame.panes.diff_content.x + 3;
    const y = plain.frame.panes.diff_content.y + @as(u16, @intCast(code_row.?));
    drawReview(a, win, state.projection().review.?, theme_dark, 0);
    try testing.expectEqualStrings("c", win.readCell(x, y).?.char.grapheme);
    try testing.expectEqual(theme_dark.context.fg, win.readCell(x, y).?.style.fg);
    var highlighter = @import("../highlight/tree_sitter_highlighter.zig").TreeSitterHighlighter.init(testing.allocator, testing.io, null, null, .{});
    defer highlighter.deinit();
    const job = state.takeCommand().?.highlight_code;
    try state.dispatch(.{ .code_highlight_completed = job.execute(highlighter.highlighter()) });
    const spans = state.projection().review.?.frame.code_highlights[0].spans.ptr;
    try state.dispatch(.{ .action = .toggle_select });
    try state.dispatch(.{ .action = .down });
    for (@import("theme.zig").builtins) |builtin| {
        drawReview(a, win, state.projection().review.?, builtin.value, 0);
        try expectComposedForeground(builtin.value, builtin.value.syntax_keyword, win.readCell(x, y).?.style);
        try testing.expectEqual(builtin.value.cursorBg(builtin.value.code_background), win.readCell(x, y).?.style.bg);
    }
    try state.dispatch(.{ .action = .clear_selection });
    try state.dispatch(.{ .action = .open_buffer_search });
    try state.dispatch(.{ .key = .{ .codepoint = 'c', .text = "const" } });
    var scan = state.takeCommand().?;
    const completed = presentation.executeBufferSearchScan(testing.allocator, &scan.scan_buffer_search);
    scan.deinit();
    try state.dispatch(.{ .buffer_search_scanned = completed });
    for (@import("theme.zig").builtins) |builtin| {
        drawReview(a, win, state.projection().review.?, builtin.value, 0);
        try expectComposedForeground(builtin.value, builtin.value.syntax_keyword, win.readCell(x, y).?.style);
        try testing.expectEqual(builtin.value.search_active, win.readCell(x, y).?.style.bg);
    }
    try testing.expectEqual(spans, state.projection().review.?.frame.code_highlights[0].spans.ptr);
    try testing.expect(state.takeCommand() == null);
}

test "M23 literal code cells keep foreground under cursor Selection and search in every Theme and role" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const card_mod = @import("review_card.zig");
    const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = "```zig\na\tb **x** :mask:\n```" };
    const body = try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, comment.body));
    var screen = try vaxis.Screen.init(a, .{ .rows = 4, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for (@import("theme.zig").builtins) |builtin| inline for (std.meta.tags(card_mod.CardRole)) |role| {
        const theme = builtin.value;
        const rows = try card_mod.project(a, body, .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = role, .header = "Ada", .content_width = 60, .metrics = terminal_cell_metrics, .collapsed_rows = 0, .indent = 7 });
        const buffer_rows = [_]buffer_mod.Row{ .{ .comment = rows[0] }, .{ .comment = rows[1] } };
        const buf: Buffer = .{ .rows = &buffer_rows, .layout = .unified };
        for ([_]bool{ false, true }) |selected| {
            var nav = Nav.init(2, 4);
            nav.cursor = if (selected) 0 else 1;
            if (selected) nav.mark = 1;
            drawPane(a, win, buf, theme, nav);
            try testing.expectEqualStrings("a", win.readCell(9, 1).?.char.grapheme);
            try testing.expectEqualStrings("b", win.readCell(13, 1).?.char.grapheme);
            try testing.expectEqualStrings("*", win.readCell(15, 1).?.char.grapheme);
            const cell = win.readCell(9, 1).?;
            try expectComposedForeground(theme, theme.context.fg, cell.style);
            try testing.expectEqual(theme.cursorBg(theme.code_background), cell.style.bg);
            try testing.expect(!cell.style.bold and !cell.style.italic);
            drawReviewCardSearchRange(win, 1, rows[1], .{ .visual_row = 1, .relation = .neutral, .source = .{ .start = 8, .end = 9 }, .row = .{ .start = 0, .end = 1 }, .active = true }, true, theme);
            for (10..13) |col| {
                try testing.expectEqual(theme.search_active, win.readCell(@intCast(col), 1).?.style.bg);
                try expectComposedForeground(theme, theme.context.fg, win.readCell(@intCast(col), 1).?.style);
            }
        }
    };
}

test "M23 acceptance narrow lists tables links and compound emoji retain styles under Selection and search" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const card_mod = @import("review_card.zig");
    const raw = "# ***Heading***\n\n> 4. ***[x](url)*** **:woman_technologist::skin-tone-2:**\n>     - ~~gone~~ `a\tb`\n\n| Name | State |\n| --- | --- |\n| ~~Ada~~ | `Ready` |";
    const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = raw };
    const draft: bbr.review.Draft = .{ .local_id = 1, .kind = .comment, .body = raw };
    const body = try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
    var screen = try vaxis.Screen.init(a, .{ .rows = 128, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    screen.width_method = .unicode;
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    inline for (std.meta.tags(card_mod.CardRole)) |role| {
        const is_draft = switch (role) {
            .draft, .draft_reply, .outcome_unknown, .outcome_unknown_reply => true,
            else => false,
        };
        const rows = try card_mod.project(a, body, .{ .owner = if (is_draft) .{ .draft = 1 } else .{ .comment = 1 }, .source = if (is_draft) .{ .draft = &draft } else .{ .comment = &comment }, .role = role, .header = "Ada", .content_width = 14, .indent = 7, .metrics = terminal_cell_metrics, .collapsed_rows = 0 });
        const buffer_rows = try a.alloc(buffer_mod.Row, rows.len);
        for (rows, buffer_rows) |row, *target| target.* = if (is_draft) .{ .draft = row } else .{ .comment = row };
        for (@import("theme.zig").builtins) |builtin| {
            const theme = builtin.value;
            var nav = Nav.init(rows.len, 128);
            nav.mark = rows.len - 1;
            drawPane(a, win, .{ .rows = buffer_rows, .layout = .unified }, theme, nav);
            var seen = [_]bool{false} ** 5;
            for (rows[1..], 1..) |row, index| {
                const y: u16 = @intCast(index);
                drawReviewCardSearchRange(win, y, row, .{ .visual_row = index, .relation = .neutral, .source = .{ .start = 0, .end = raw.len }, .row = .{ .start = 0, .end = 1 }, .active = true }, true, theme);
                var col: u16 = @intCast(row.contentColumn());
                for (row.segments) |segment| {
                    const width: u16 = @intCast(terminal_cell_metrics.width(segment.text));
                    const cell = win.readCell(col, y).?;
                    if (!segment.authored) {
                        try testing.expect(!std.meta.eql(theme.search_active, cell.style.bg));
                    } else if (std.mem.eql(u8, segment.text, "x")) {
                        seen[0] = true;
                        try testing.expectEqual(theme.markdown_bold, cell.style.fg);
                        try testing.expect(cell.style.bold and cell.style.italic and cell.style.ul_style == .single);
                    } else if (std.mem.eql(u8, segment.text, "👩🏻‍💻")) {
                        seen[1] = true;
                        try testing.expectEqualStrings("👩🏻‍💻", cell.char.grapheme);
                        try testing.expectEqual(theme.markdown_bold, cell.style.fg);
                        try testing.expect(cell.style.bold);
                        for (col..col + width) |emoji_col| try testing.expectEqual(theme.search_active, win.readCell(@intCast(emoji_col), y).?.style.bg);
                    } else if (segment.source.start == std.mem.indexOf(u8, raw, "gone").?) {
                        seen[2] = true;
                        try testing.expect(cell.style.strikethrough);
                    } else if (segment.source.start == std.mem.indexOf(u8, raw, "Ready").?) {
                        seen[3] = true;
                        try expectComposedForeground(theme, theme.markdown_inline_code, cell.style);
                        try testing.expect(!cell.style.bold and !cell.style.italic);
                    } else if (segment.source.start == std.mem.indexOf(u8, raw, "Heading").?) {
                        seen[4] = true;
                        try testing.expect(cell.style.bold and cell.style.italic);
                    }
                    if (segment.authored and segment.source.start < segment.source.end) try testing.expectEqual(theme.search_active, cell.style.bg);
                    col += width;
                }
            }
            for (seen) |found| try testing.expect(found);
        }
    }
}

test "M23 inline system light terminal keeps composed dark surfaces readable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const theme = @import("theme.zig").system;
    // Catppuccin Latte has dark default and ANSI foregrounds.
    const palette = [_]u24{
        0x5c5f77, 0xd20f39, 0x40a02b, 0xdf8e1d,
        0x1e66f5, 0x8839ef, 0x179299, 0xacb0be,
        0x6c6f85, 0xd20f39, 0x40a02b, 0xdf8e1d,
        0x1e66f5, 0x8839ef, 0x179299, 0xbcc0cc,
    };
    var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for ([_]bbr.diff.LineKind{ .context, .added, .removed }) |kind| {
        const line: bbr.diff.Line = .{ .old_no = 1, .new_no = 1, .kind = kind, .text = "abcd" };
        const runs = [_]bbr.highlight.decoration.Run{
            .{ .text = line.text[0..1] },
            .{ .text = line.text[1..2], .emphasis = true },
            .{ .text = line.text[2..3], .capture = bbr.highlight.Capture.init(0, "variable") },
            .{ .text = line.text[3..4], .capture = bbr.highlight.Capture.init(1, "keyword") },
        };
        for ([_]bool{ false, true }) |focused| {
            drawRow(a, win, 0, .unified, null, .{ .line = .{ .line = &line, .decoration = .{ .runs = &runs } } }, if (focused) cursorRowTheme(theme) else theme, .{});
            for (0..4) |column| {
                const style = win.readCell(gutter_cols + @as(u16, @intCast(column)), 0).?.style;
                if (kind != .context or focused) try testing.expect(style.bg == .rgb);
                if (style.bg == .rgb) try expectLightTerminalContrast(style, palette);
            }
            if (kind == .context and !focused) try testing.expectEqual(vaxis.Cell.Color.default, win.readCell(gutter_cols, 0).?.style.fg);
            for ([_]bool{ false, true }) |active| {
                paintSearchCells(win, 0, gutter_cols, 4, active, theme);
                for (0..4) |column| try expectLightTerminalContrast(win.readCell(gutter_cols + @as(u16, @intCast(column)), 0).?.style, palette);
            }
        }
    }
    const card_mod = @import("review_card.zig");
    const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = "```text\nabcd\n```" };
    const cards = try card_mod.project(a, try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, comment.body)), .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = .comment, .header = "Ada", .content_width = 36, .metrics = .bytes, .collapsed_rows = 0 });
    var saw_code = false;
    for (cards) |card| {
        if (card.part != .code_body) continue;
        saw_code = true;
        for ([_]bool{ false, true }) |focused| {
            drawReviewCard(a, win, 0, card, if (focused) cursorRowTheme(theme) else theme, .{});
            const column: u16 = @intCast(card.contentColumn());
            try expectLightTerminalContrast(win.readCell(column, 0).?.style, palette);
            drawReviewCardSyntax(win, 0, card, &.{.{ .source = .{ .start = 8, .end = 12 }, .capture = bbr.highlight.Capture.init(0, "variable") }}, theme);
            try expectLightTerminalContrast(win.readCell(column, 0).?.style, palette);
            paintSearchCells(win, 0, column, 4, true, theme);
            try expectLightTerminalContrast(win.readCell(column, 0).?.style, palette);
        }
    }
    try testing.expect(saw_code);
    const ranges = [_]@import("search.zig").Range{.{ .start = 8, .end = 9 }};
    var result: presentation.ReviewSearchResult = .{
        .kind = "COMMENT",
        .source = "Ada",
        .body = comment.body,
        .scope = .review,
        .scope_state = .current,
        .occurrence = .{ .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 2 } }, .ranges = @constCast(&ranges), .column = 1, .candidate_scalars = 4, .corpus_order = 0, .session_epoch = 1 },
    };
    drawReviewSearchPreview(a, win, result, 0, theme, terminal_cell_metrics);
    try testing.expectEqual(theme.search_active, win.readCell(0, 0).?.style.bg);
    for (0..4) |column| try expectLightTerminalContrast(win.readCell(@intCast(column), 0).?.style, palette);
    const source_ranges = [_]@import("search.zig").Range{.{ .start = 1, .end = 2 }};
    result.occurrence.location = .{ .source = .{ .file_index = 0, .relation = .new, .old_path = "a", .new_path = "a", .new_line = 1 } };
    result.occurrence.ranges = @constCast(&source_ranges);
    win.fill(.{ .style = theme.picker });
    drawReviewSourcePreview(a, win.child(.{ .height = 0 }), win, result, .{
        .old = .absent,
        .new = .{ .content = .{ .blob = "abcd", .highlighting = .{ .ready = .{ .spans = &.{.{ .line = 1, .start = 0, .end = 1, .capture = bbr.highlight.Capture.init(0, "keyword") }} } } } },
    }, 0, 0, theme);
    try testing.expectEqual(theme.search_active, win.readCell(1, 0).?.style.bg);
    for (0..4) |column| try expectLightTerminalContrast(win.readCell(@intCast(column), 0).?.style, palette);
}

fn expectComposedForeground(theme: Theme, foreground: vaxis.Cell.Color, style: vaxis.Style) !void {
    try testing.expectEqual(theme.resolveStyle(.{ .fg = foreground, .bg = style.bg }).fg, style.fg);
}

fn expectLightTerminalContrast(style: vaxis.Style, palette: [16]u24) !void {
    const colors = [_]vaxis.Cell.Color{ style.fg, style.bg };
    var luminance: [2]f64 = undefined;
    for (colors, 0..) |color, i| {
        const channels = switch (color) {
            .default => vaxis.Cell.Color.rgbFromUint(0x4c4f69).rgb,
            .rgb => |channels| channels,
            .index => |index| vaxis.Cell.Color.rgbFromUint(if (index < 16) palette[index] else 0xff8700).rgb,
        };
        luminance[i] = 0;
        for (channels, [_]f64{ 0.2126, 0.7152, 0.0722 }) |channel, weight| {
            const srgb = @as(f64, @floatFromInt(channel)) / 255;
            luminance[i] += weight * if (srgb <= 0.04045) srgb / 12.92 else @exp(2.4 * @log((srgb + 0.055) / 1.055));
        }
    }
    try testing.expect((@max(luminance[0], luminance[1]) + 0.05) / (@min(luminance[0], luminance[1]) + 0.05) >= 3);
}

test "M23 inline headless cells retain combined marks under overlapping interaction backgrounds in every Theme and role" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const card_mod = @import("review_card.zig");
    const comment: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = "plain ***~~[x](url)~~*** **_`a\tb`_**" };
    const body = try card_mod.ReviewBody.parse(a, try terminal_text.sanitize(a, comment.body));
    var screen = try vaxis.Screen.init(a, .{ .rows = 4, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    for (@import("theme.zig").builtins) |builtin| inline for (std.meta.tags(card_mod.CardRole)) |role| {
        const theme = builtin.value;
        const rows = try card_mod.project(a, body, .{ .owner = .{ .comment = 1 }, .source = .{ .comment = &comment }, .role = role, .header = "Ada", .content_width = 76, .metrics = .bytes, .collapsed_rows = 0 });
        try testing.expectEqual(@as(usize, 3), rows.len);
        for ([_]bool{ false, true }) |focused| {
            drawReviewCard(a, win, 0, rows[1], if (focused) cursorRowTheme(theme) else theme, .{});
            try testing.expectEqualStrings("p", win.readCell(2, 0).?.char.grapheme);
            try testing.expect(!win.readCell(2, 0).?.style.bold);
            try testing.expectEqualStrings("x", win.readCell(8, 0).?.char.grapheme);
            try testing.expectEqualStrings("a", win.readCell(16, 0).?.char.grapheme);
            const link = win.readCell(8, 0).?.style;
            try testing.expectEqual(theme.markdown_bold, link.fg);
            try testing.expect(link.bold and link.italic and link.strikethrough and link.ul_style == .single);
            const code = win.readCell(16, 0).?.style;
            try expectComposedForeground(theme, theme.markdown_inline_code, code);
            try testing.expect(code.bold and code.italic and !code.strikethrough);
            for ([_]bool{ false, true }) |active| {
                drawReviewCardSearchRange(win, 0, rows[1], .{ .visual_row = 0, .relation = .neutral, .source = .{ .start = 12, .end = 13 }, .row = .{ .start = 0, .end = 1 }, .active = active }, active, theme);
                const matched = win.readCell(8, 0).?.style;
                try testing.expectEqual(if (active) theme.search_active else theme.search_match, matched.bg);
                try testing.expectEqual(link.fg, matched.fg);
                try testing.expect(matched.bold and matched.italic and matched.strikethrough and matched.ul_style == .single);
            }
        }
    };
}

test "DiffPane title reserves and renders published Selected Version targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(arena.allocator());
    const win = headlessWindow(&screen);
    const panes = @import("frame.zig").paneRects(.{ .cols = 80, .rows = 8 });
    const targets = @import("frame.zig").versionTitleTargets(panes.diff, .old);
    const frame: @import("frame.zig").Projection = .{
        .revision = 1,
        .visual_rows_revision = 1,
        .geometry = .{ .cols = 80, .rows = 8 },
        .panes = panes,
        .visual_rows = &.{},
        .buffer = .{ .rows = &.{}, .layout = .unified },
        .navigation = Nav.init(0, panes.diff_content.height),
        .focus = .sidebar,
        .selected_version = .old,
        .version_title_targets = targets,
    };

    _ = view_paint.paint(layouts.PaneSlot, layouts.panes, layouts.Panes{ .sidebar_focused = true }, win, theme_dark);
    drawDiffPaneTitle(arena.allocator(), win, frame, "src/a-very-long-file-name.zig", .whole, theme_dark);

    try testing.expectEqualStrings("h", win.readCell(targets.old.?.x, 0).?.char.grapheme);
    try testing.expectEqualStrings("D", win.readCell(targets.old.?.x + 5, 0).?.char.grapheme);
    try testing.expectEqualStrings("N", win.readCell(targets.new.?.x, 0).?.char.grapheme);
    try testing.expectEqual(theme_dark.accent, win.readCell(targets.old.?.x, 0).?.style.fg);
    try testing.expect(win.readCell(targets.old.?.x, 0).?.style.bold);
    try testing.expect(!std.meta.eql(win.readCell(targets.new.?.x, 0).?.style.fg, theme_dark.accent));
    try testing.expectEqualStrings(" ", win.readCell(targets.old.?.x - 1, 0).?.char.grapheme);
    try testing.expectEqualStrings("─", win.readCell(targets.old.?.x - 2, 0).?.char.grapheme);
    try testing.expectEqualStrings("─", win.readCell(targets.new.?.x - 1, 0).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(targets.new.?.x + targets.new.?.width, 0).?.char.grapheme);
    try testing.expectEqualStrings("─", win.readCell(targets.new.?.x + targets.new.?.width + 1, 0).?.char.grapheme);
    for ([_]struct { x: u16, text: []const u8 }{
        .{ .x = panes.sidebar.x + 1, .text = "─" },
        .{ .x = panes.sidebar.x + 2, .text = " " },
        .{ .x = panes.sidebar.x + 3, .text = "F" },
        .{ .x = panes.sidebar.x + 8, .text = " " },
        .{ .x = panes.sidebar.x + 9, .text = "─" },
        .{ .x = panes.diff.x + 1, .text = "─" },
        .{ .x = panes.diff.x + 2, .text = " " },
        .{ .x = panes.diff.x + 3, .text = "s" },
    }) |cell| try testing.expectEqualStrings(cell.text, win.readCell(cell.x, 0).?.char.grapheme);
}

test "Selected Version markers stay left of their SideBySide column and off Unified rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a,
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1 +1 @@
        \\-old source that wraps over several rows
        \\+new source that wraps over several rows
    );
    const blobs = [_]bbr.diff.FileBlob{.{ .old = "old source that wraps over several rows\n", .new = "new source that wraps over several rows\n" }};
    for ([_]u16{ 40, 41 }) |width| for ([_]bool{ false, true }) |whole_file| for ([_]buffer_mod.Layout{ .side_by_side, .unified }) |layout| for ([_]buffer_mod.SelectedVersion{ .old, .new }) |version| {
        const buf = try buffer_mod.buildWithComments(a, diff, layout, &.{}, .{ .whole_file = whole_file, .selected_version = version, .blobs = &blobs });
        const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = layout, .width = width });
        var screen = try vaxis.Screen.init(a, .{ .rows = 16, .cols = width + 1, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const pane = drawMarkedDiffPane(a, headlessWindow(&screen), buf, visual_rows, theme_dark);
        for (0..visual_rows.len) |row| {
            const y: u16 = @intCast(row);
            if (layout == .side_by_side) {
                const marker = if (version == .old) pane.marker.readCell(0, y).? else pane.body.readCell(width / 2, y).?;
                try testing.expectEqualStrings(if (version == .old) "▐" else "▌", marker.char.grapheme);
                try testing.expectEqual(theme_dark.accent, marker.style.fg);
            } else {
                try testing.expect(!isVersionMarker(pane.marker.readCell(0, y).?.char.grapheme));
            }
            for (0..width) |col| {
                const expected_marker = layout == .side_by_side and version == .new and col == width / 2;
                try testing.expectEqual(expected_marker, isVersionMarker(pane.body.readCell(@intCast(col), y).?.char.grapheme));
            }
        }
        if (layout == .side_by_side) {
            const left = pane.body.child(.{ .x_off = 1, .width = width / 2 - 1, .height = pane.body.height });
            const right = pane.body.child(.{ .x_off = width / 2 + 1, .width = width - (width / 2 + 1), .height = pane.body.height });
            try expectScreenText(left, 0, "OLD a.txt");
            try expectScreenText(right, 0, "NEW a.txt");
            if (!whole_file) try expectScreenText(left, 1, "@@ -1 +1 @@");
        }
    };
}

test "the old version marker and the Anchor Indicator keep separate columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a, card_test_diff);
    const comments = [_]bbr.review.Comment{.{ .id = 1, .author = "Ada", .body = "root", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 2, .to = 4 } } }};
    const threads = try bbr.review.buildThreads(a, &comments);
    const width: u16 = 80;
    const buf = try buffer_mod.buildWithComments(a, diff, .side_by_side, threads, .{ .card_width = width, .selected_version = .old });
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = .side_by_side, .width = width });
    var screen = try vaxis.Screen.init(a, .{ .rows = @intCast(visual_rows.len), .cols = width + 1, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    var nav = Nav.init(visual_rows.len, visual_rows.len);
    const probe: CardTestPane = .{ .win = headlessWindow(&screen), .buf = buf, .visual_rows = visual_rows };
    nav.jumpTo(probe.cardRow(.{ .comment = 1 }, .body));
    const pane = drawMarkedDiffPaneAt(a, headlessWindow(&screen), buf, visual_rows, theme_dark, nav);

    const top = probe.lineRow(2);
    const corner = probe.cardRow(.{ .comment = 1 }, .header);
    try testing.expectEqualStrings("╭", pane.body.readCell(0, @intCast(top)).?.char.grapheme);
    try testing.expectEqualStrings("╰", pane.body.readCell(0, @intCast(corner)).?.char.grapheme);
    for (top..corner) |row| try testing.expectEqualStrings("▐", pane.marker.readCell(0, @intCast(row)).?.char.grapheme);
}

const MarkedDiffPane = struct { marker: Canvas, body: Canvas };

/// The Selected Version marker column and the DiffPane body, side by side
/// as `layouts.panes` places them, painted as `drawReview` paints them.
fn drawMarkedDiffPane(a: std.mem.Allocator, win: Canvas, buf: Buffer, visual_rows: []const @import("frame.zig").VisualRow, theme: Theme) MarkedDiffPane {
    return drawMarkedDiffPaneAt(a, win, buf, visual_rows, theme, Nav.init(visual_rows.len, win.height));
}

fn drawMarkedDiffPaneAt(a: std.mem.Allocator, win: Canvas, buf: Buffer, visual_rows: []const @import("frame.zig").VisualRow, theme: Theme, nav: Nav) MarkedDiffPane {
    const pane: MarkedDiffPane = .{
        .marker = win.child(.{ .width = 1, .height = win.height }),
        .body = win.child(.{ .x_off = 1, .width = win.width - 1, .height = win.height }),
    };
    drawVisualPane(a, pane.body, buf, visual_rows, theme, nav);
    drawVersionMarkerColumn(pane.marker, pane.body, buf, visual_rows, nav, theme);
    return pane;
}

fn isVersionMarker(glyph: []const u8) bool {
    return std.mem.eql(u8, glyph, "▐") or std.mem.eql(u8, glyph, "▌");
}

test "SideBySide WholeFile accents only the selected header and left gutter edge" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a,
        \\diff --git a/old.txt b/new.txt
        \\similarity index 80%
        \\rename from old.txt
        \\rename to new.txt
        \\--- a/old.txt
        \\+++ b/new.txt
        \\@@ -1 +1 @@
        \\-let value = 1
        \\+let value = 2
    );
    const blobs = [_]bbr.diff.FileBlob{.{ .old = "let value = 1\n", .new = "let value = 2\n" }};
    const buf = try buffer_mod.buildWithComments(a, diff, .side_by_side, &.{}, .{ .whole_file = true, .selected_version = .old, .blobs = &blobs });
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = .side_by_side, .width = 40 });
    var screen = try vaxis.Screen.init(a, .{ .rows = 6, .cols = 41, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const pane = drawMarkedDiffPane(a, headlessWindow(&screen), buf, visual_rows, theme_dark);
    const win = pane.body;

    const half = win.width / 2;
    try testing.expectEqual(theme_dark.accent, pane.marker.readCell(0, 0).?.style.fg);
    try testing.expectEqual(theme_dark.accent, win.readCell(anchor_cols, 0).?.style.fg);
    try testing.expect(!std.meta.eql(win.readCell(half + 1, 0).?.style.fg, theme_dark.accent));
    try testing.expectEqualStrings("▐", pane.marker.readCell(0, 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.accent, pane.marker.readCell(0, 1).?.style.fg);
    try testing.expectEqualStrings(" ", win.readCell(half, 1).?.char.grapheme);
    try testing.expectEqual(theme_dark.removed.bg, win.readCell(side_gutter, 1).?.style.bg);
    try testing.expectEqual(theme_dark.added.bg, win.readCell(half + 1 + side_gutter, 1).?.style.bg);
}

test "M23 ancestry woven Comment and Suggestion retain distinct markers and styles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1 +1 @@
        \\-old
        \\+new
        \\
    ;
    const diff = try bbr.diff.parse(a, raw);
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Ada", .body = "please rename", .anchor = .{ .path = "a.txt", .to = 1 } },
        .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "```suggestion\nrenamed\n```" },
    };
    const threads = try bbr.review.buildThreads(a, &comments);
    const buf = try buffer_mod.buildWithComments(a, diff, .unified, threads, .{ .card_width = 51 });

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    const nav = Nav.init(buf.rows.len, 24);
    draw(a, win, diff, buf, theme_dark, nav, 0, &.{}, &.{});

    // Pane rows: the root top border, body, and bottom border, then the
    // Suggestion reply top border, semantic label, and literal code body.
    // Fences themselves are structural, not displayed.
    const px = sidebar_width + 1;
    // The root Title "Ada" sits in the top border after "╭─ ".
    try testing.expectEqualStrings("A", win.readCell(px + 4, 4).?.char.grapheme);
    try testing.expectEqual(theme_dark.comment.bg, win.readCell(px + 4, 4).?.style.bg);
    var title: std.ArrayList(u8) = .empty;
    for (px + 5..px + 20) |col| try title.appendSlice(a, win.readCell(@intCast(col), 7).?.char.grapheme);
    try testing.expectEqualStrings("Bo (suggestion)", title.items);
    try testing.expectEqual(theme_dark.comment_reply.bg, win.readCell(px + 5, 7).?.style.bg);
    try testing.expectEqualStrings("s", win.readCell(px + 4, 8).?.char.grapheme);
    try testing.expectEqual(theme_dark.suggestion.bg, win.readCell(px + 4, 8).?.style.bg);
    try testing.expectEqualStrings("r", win.readCell(px + 4, 9).?.char.grapheme);
    try testing.expectEqual(theme_dark.suggestion.bg, win.readCell(px + 4, 9).?.style.bg);
}

const CardTestCursor = enum { plain_line, reply_draft };

const CardTestPane = struct {
    win: Canvas,
    buf: Buffer,
    visual_rows: []const @import("frame.zig").VisualRow,

    fn lineRow(self: CardTestPane, new_no: u32) u16 {
        for (self.visual_rows, 0..) |visual, index| {
            if (visual.owner == .line and visual.owner.line.newNo() == new_no and !visual.continuation) return @intCast(index);
        }
        unreachable;
    }

    /// The first visual row of the `part` of the card that `owner` names.
    fn cardRow(self: CardTestPane, owner: @import("review_card.zig").Owner, part: @import("review_card.zig").Part) u16 {
        for (self.visual_rows, 0..) |visual, index| switch (self.buf.rows[visual.buffer_index]) {
            .comment, .draft => |card| if (std.meta.eql(card.owner, owner) and card.part == part) return @intCast(index),
            else => {},
        };
        unreachable;
    }

    /// The left border column of the card that `owner` names.
    fn cardIndent(self: CardTestPane, owner: @import("review_card.zig").Owner) usize {
        return switch (self.buf.rows[self.visual_rows[self.cardRow(owner, .header)].buffer_index]) {
            .comment, .draft => |card| card.indent,
            else => unreachable,
        };
    }

    fn glyph(self: CardTestPane, col: usize, row: u16) []const u8 {
        return self.win.readCell(@intCast(col), row).?.char.grapheme;
    }

    fn text(self: CardTestPane, a: std.mem.Allocator, row: u16) ![]const u8 {
        var result: std.ArrayList(u8) = .empty;
        for (0..self.win.width) |col| try result.appendSlice(a, self.glyph(col, row));
        return result.items;
    }

    fn bg(self: CardTestPane, col: usize, row: u16) vaxis.Cell.Color {
        return self.win.readCell(@intCast(col), row).?.style.bg;
    }
};

/// A root Comment on new lines 2 to 4, a Suggestion Reply, and a reply Draft
/// to that Reply, painted through the DiffPane path.
fn paintCardThread(a: std.mem.Allocator, layout: buffer_mod.Layout, width: u16, cursor: CardTestCursor, theme: Theme) !CardTestPane {
    const comments = try a.dupe(bbr.review.Comment, &.{
        .{ .id = 1, .author = "Ada", .body = "one\n\ntwo\n\nthree", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 2, .to = 4 } } },
        .{ .id = 2, .parent_id = 1, .author = "Bob", .body = "```suggestion\nfour!\n```" },
    });
    const drafts = try a.dupe(bbr.review.Draft, &.{
        .{ .local_id = 1, .kind = .comment, .body = "draft reply", .parent = .{ .comment = 2 } },
    });
    return paintCards(a, comments, drafts, layout, width, switch (cursor) {
        .plain_line => .{ .line = 5 },
        .reply_draft => .{ .card = .{ .draft = 1 } },
    }, theme);
}

/// Paint the cards of `comments` and `drafts` on `card_test_diff` through the
/// DiffPane path, with the cursor on a new line or on the first body row of a card.
fn paintCards(a: std.mem.Allocator, comments: []const bbr.review.Comment, drafts: []const bbr.review.Draft, layout: buffer_mod.Layout, width: u16, focus: CardTestFocus, theme: Theme) !CardTestPane {
    return paintCardsOn(a, card_test_diff, comments, drafts, layout, width, focus, theme, &.{});
}

const CardTestFocus = union(enum) { line: u32, card: @import("review_card.zig").Owner };

fn paintCardsOn(a: std.mem.Allocator, diff_text: []const u8, comments: []const bbr.review.Comment, drafts: []const bbr.review.Draft, layout: buffer_mod.Layout, width: u16, focus: CardTestFocus, theme: Theme, expanded_disclosures: []const buffer_mod.DisclosureKey) !CardTestPane {
    const diff = try bbr.diff.parse(a, diff_text);
    const threads = try bbr.review.buildThreads(a, comments);
    const buf = try buffer_mod.buildWithComments(a, diff, layout, threads, .{ .drafts = drafts, .card_width = width, .collapsed_rows = 2, .expanded_disclosures = expanded_disclosures });
    const visual_rows = try @import("frame.zig").buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = layout, .width = width });
    const screen = try a.create(vaxis.Screen);
    screen.* = try vaxis.Screen.init(a, .{ .rows = @intCast(visual_rows.len), .cols = width, .x_pixel = 0, .y_pixel = 0 });
    var pane: CardTestPane = .{ .win = headlessWindow(screen), .buf = buf, .visual_rows = visual_rows };
    var nav = Nav.init(visual_rows.len, visual_rows.len);
    nav.jumpTo(switch (focus) {
        .line => |line| pane.lineRow(line),
        .card => |owner| pane.cardRow(owner, .body),
    });
    drawVisualPane(a, pane.win, buf, visual_rows, theme, nav);
    return pane;
}

test "M23 ancestry expanded resolved Threads keep their Anchor Indicator" {
    const comments = [_]bbr.review.Comment{
        .{ .id = 4, .author = "Dee", .body = "collapsed root", .resolved = true, .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 4 } } },
        .{ .id = 1, .author = "Ada", .body = "root", .resolved = true, .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 2, .to = 4 } } },
        .{ .id = 2, .parent_id = 1, .author = "Bob", .body = "reply" },
        .{ .id = 3, .author = "Cy", .body = "other root", .resolved = true, .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 4 } } },
    };
    const drafts = [_]bbr.review.Draft{.{ .local_id = 1, .kind = .comment, .body = "draft reply", .parent = .{ .comment = 2 } }};
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for ([_]CardTestFocus{
        .{ .card = .{ .comment = 1 } },
        .{ .card = .{ .comment = 2 } },
        .{ .card = .{ .draft = 1 } },
        .{ .card = .{ .comment = 3 } },
        .{ .line = 5 },
    }) |focus| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pane = try paintCardsOn(a, card_test_diff, &comments, &drafts, layout, 120, focus, theme_dark, &.{ .{ .resolved_thread = 1 }, .{ .resolved_thread = 3 } });
        if (focus == .line) {
            for (pane.lineRow(2)..pane.cardRow(.{ .comment = 3 }, .bottom) + 1) |row| try testing.expectEqualStrings(" ", pane.glyph(0, @intCast(row)));
            continue;
        }
        const other_root = std.meta.eql(focus.card, @import("review_card.zig").Owner{ .comment = 3 });
        const top = pane.lineRow(if (other_root) 4 else 2);
        const root = pane.cardRow(.{ .comment = if (other_root) 3 else 1 }, .header);
        try testing.expectEqualStrings("╭", pane.glyph(0, top));
        for (top + 1..root) |row| try testing.expectEqualStrings("│", pane.glyph(0, @intCast(row)));
        try testing.expectEqualStrings("╰", pane.glyph(0, root));
        try testing.expectEqualStrings("┬", pane.glyph(1, root));
        if (!other_root) try testing.expectEqualStrings(" ", pane.glyph(0, pane.cardRow(.{ .comment = 3 }, .header)));
    };
}

test "M23 ancestry resolved Thread disclosure names its author in bold green text" {
    const themes = @import("theme.zig");
    for (std.enums.values(ThemeId)) |id| for ([_]bool{ false, true }) |expanded| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const comments = [_]bbr.review.Comment{
            .{ .id = 1, .author = "Ada", .body = "root", .resolved = true },
            .{ .id = 2, .parent_id = 1, .author = "Bob", .body = "reply" },
        };
        const threads = try bbr.review.buildThreads(a, &comments);
        const buf = try buffer_mod.buildWithComments(a, .{ .files = &.{} }, .unified, threads, .{
            .card_width = 120,
            .expanded_disclosures = if (expanded) &.{.{ .resolved_thread = 1 }} else &.{},
        });
        const theme = themes.value(id);
        var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 120, .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        var found = false;
        for (buf.rows) |row| if (if (buffer_mod.disclosureKey(row)) |key| key == .resolved_thread else false) {
            found = true;
            if (expanded) {
                try testing.expect(row == .comment);
                try testing.expectEqual(@import("review_card.zig").Part.header, row.comment.part);
            }
            drawRow(a, win, 0, .unified, null, row, theme, .{});
        };
        try testing.expect(found);
        const pane: CardTestPane = .{ .win = win, .buf = buf, .visual_rows = &.{} };
        const text = try pane.text(a, 0);
        try testing.expect(std.mem.startsWith(u8, text, if (expanded) " ╭─ ▾ ✓ Resolved · Ada · 1 replies " else " ── ▸ ✓ Resolved · Ada · 1 replies "));
        try testing.expectEqualStrings(if (expanded) "╮" else "─", pane.glyph(win.width - 1, 0));
        try testing.expect(std.mem.indexOf(u8, text, "1 replies") != null);
        const cell = win.readCell(anchor_cols + 3, 0).?;
        try testing.expect(cell.style.bold);
        try testing.expect(!cell.style.dim);
        try testing.expectEqual(theme.status_added, cell.style.fg);
        try testing.expectEqual(theme.context.bg, cell.style.bg);
    };
}

test "M23 ancestry ReviewCards have rounded borders, Titles, an anchor indicator, and no Reply gaps" {
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for ([_]struct { width: u16, reply: usize, nested: usize }{
        .{ .width = 100, .reply = 5, .nested = 9 },
        .{ .width = 60, .reply = 3, .nested = 5 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pane = try paintCardThread(a, layout, case.width, .reply_draft, theme_dark);
        const right = case.width - 1;

        try testing.expectEqualStrings(" ", pane.glyph(0, pane.lineRow(1)));
        try testing.expectEqualStrings("╭", pane.glyph(0, pane.lineRow(2)));
        try testing.expectEqualStrings("│", pane.glyph(0, pane.lineRow(3)));
        try testing.expectEqualStrings("│", pane.glyph(0, pane.lineRow(4)));
        try testing.expectEqualStrings(" ", pane.glyph(0, pane.lineRow(5)));

        const root = pane.cardRow(.{ .comment = 1 }, .header);
        try testing.expectEqual(pane.lineRow(4) + 1, root);
        try testing.expect(std.mem.startsWith(u8, try pane.text(a, root), "╰┬─ Ada ─"));
        try testing.expectEqualStrings("╮", pane.glyph(right, root));
        try testing.expect(std.mem.startsWith(u8, try pane.text(a, root + 1), " │ one "));
        try testing.expectEqualStrings("│", pane.glyph(right, root + 1));
        const footer = pane.cardRow(.{ .comment = 1 }, .disclosure_footer);
        const footer_text = try pane.text(a, footer);
        try testing.expect(std.mem.startsWith(u8, footer_text, " ╰─"));
        try testing.expect(std.mem.endsWith(u8, footer_text, " ▸ 3 hidden rows · 5 total · enter to expand ─╯"));

        try testing.expectEqualStrings("┬", pane.glyph(case.reply, footer));
        const reply = pane.cardRow(.{ .comment = 2 }, .header);
        try testing.expectEqual(footer + 1, reply);
        try testing.expect(std.mem.startsWith(u8, (try pane.text(a, reply))[case.reply..], "├─ Bob (suggestion) ─"));
        try testing.expectEqualStrings("╮", pane.glyph(right, reply));
        const reply_bottom = pane.cardRow(.{ .comment = 2 }, .bottom);
        try testing.expectEqualStrings("╰", pane.glyph(case.reply, reply_bottom));
        try testing.expectEqualStrings("┬", pane.glyph(case.nested, reply_bottom));
        try testing.expectEqualStrings("╯", pane.glyph(right, reply_bottom));

        const draft = pane.cardRow(.{ .draft = 1 }, .header);
        try testing.expectEqual(reply_bottom + 1, draft);
        try testing.expectEqualStrings("├", pane.glyph(case.nested, draft));
        try testing.expectEqualStrings("✎", pane.glyph(case.nested + 3, draft));
        try testing.expectEqualStrings(" ", pane.glyph(case.nested + 4, draft));
        try testing.expectEqualStrings("d", pane.glyph(case.nested + 5, draft));
        try testing.expectEqualStrings(" ", pane.glyph(case.nested + 10, draft));
        try testing.expectEqualStrings("─", pane.glyph(case.nested + 11, draft));
        try testing.expectEqualStrings("│", pane.glyph(case.nested, draft + 1));
        try testing.expectEqualStrings("d", pane.glyph(case.nested + 2, draft + 1));
        const draft_bottom = pane.cardRow(.{ .draft = 1 }, .bottom);
        try testing.expectEqualStrings("╰", pane.glyph(case.nested, draft_bottom));
        try testing.expectEqualStrings("╯", pane.glyph(right, draft_bottom));
        try testing.expectEqual(pane.lineRow(5), draft_bottom + 1);
    };
}

test "M23 ancestry a Reply joins the border above with ┬ and its own top-left corner with ├" {
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Ada", .body = "root", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 2, .to = 4 } } },
        .{ .id = 2, .parent_id = 1, .author = "Bob", .body = "first" },
        .{ .id = 3, .parent_id = 2, .author = "Cy", .body = "nested" },
        .{ .id = 4, .parent_id = 1, .author = "Dee", .body = "second" },
        .{ .id = 5, .parent_id = 1, .author = "Eve", .body = "third" },
    };
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pane = try paintCards(a, &comments, &.{}, layout, 100, .{ .line = 5 }, theme_dark);
        const reply = pane.cardIndent(.{ .comment = 2 });
        const nested = pane.cardIndent(.{ .comment = 3 });
        try testing.expect(reply > 0 and nested > reply);
        const root_bottom = pane.cardRow(.{ .comment = 1 }, .bottom);
        try testing.expectEqualStrings("╰", pane.glyph(1, root_bottom));
        try testing.expectEqualStrings("┬", pane.glyph(reply, root_bottom));
        try testing.expectEqual(root_bottom + 1, pane.cardRow(.{ .comment = 2 }, .header));
        try testing.expectEqualStrings("├", pane.glyph(reply, pane.cardRow(.{ .comment = 2 }, .header)));

        const first_bottom = pane.cardRow(.{ .comment = 2 }, .bottom);
        try testing.expectEqualStrings("┬", pane.glyph(nested, first_bottom));
        try testing.expectEqualStrings("├", pane.glyph(nested, pane.cardRow(.{ .comment = 3 }, .header)));

        const second_bottom = pane.cardRow(.{ .comment = 4 }, .bottom);
        try testing.expectEqualStrings("├", pane.glyph(reply, second_bottom));
        try testing.expectEqual(second_bottom + 1, pane.cardRow(.{ .comment = 5 }, .header));
        try testing.expectEqualStrings("├", pane.glyph(reply, second_bottom + 1));
        try testing.expectEqualStrings("╰", pane.glyph(reply, pane.cardRow(.{ .comment = 5 }, .bottom)));
    }
}

test "M23 ancestry a Reply with a later sibling keeps its line down to that sibling" {
    const Owner = @import("review_card.zig").Owner;
    const Case = struct {
        comments: []const bbr.review.Comment,
        drafts: []const bbr.review.Draft,
        siblings: []const [2]Owner,
        last: []const Owner,
    };
    const root: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = "root", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 2, .to = 4 } } };
    const cases = [_]Case{
        .{
            .comments = &.{ root, .{ .id = 2, .parent_id = 1, .author = "Bob", .body = "first" } },
            .drafts = &.{
                .{ .local_id = 1, .kind = .comment, .body = "nested", .parent = .{ .comment = 2 } },
                .{ .local_id = 2, .kind = .comment, .body = "second", .parent = .{ .comment = 1 } },
            },
            .siblings = &.{.{ .{ .comment = 2 }, .{ .draft = 2 } }},
            .last = &.{ .{ .draft = 1 }, .{ .draft = 2 } },
        },
        .{
            .comments = &.{
                root,
                .{ .id = 2, .parent_id = 1, .author = "Bob", .body = "first" },
                .{ .id = 3, .parent_id = 2, .author = "Cy", .body = "nested one" },
                .{ .id = 4, .parent_id = 2, .author = "Dee", .body = "nested two" },
            },
            .drafts = &.{
                .{ .local_id = 1, .kind = .comment, .body = "deepest", .parent = .{ .comment = 3 } },
                .{ .local_id = 2, .kind = .comment, .body = "second", .parent = .{ .comment = 1 } },
            },
            .siblings = &.{ .{ .{ .comment = 2 }, .{ .draft = 2 } }, .{ .{ .comment = 3 }, .{ .comment = 4 } } },
            .last = &.{ .{ .draft = 1 }, .{ .comment = 4 }, .{ .draft = 2 } },
        },
    };
    for (cases) |case| for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pane = try paintCards(a, case.comments, case.drafts, layout, 100, .{ .line = 5 }, theme_dark);
        for (case.siblings) |pair| {
            const column = pane.cardIndent(pair[0]);
            try testing.expectEqual(column, pane.cardIndent(pair[1]));
            const bottom = pane.cardRow(pair[0], .bottom);
            const next = pane.cardRow(pair[1], .header);
            try testing.expect(next > bottom + 2);
            try testing.expectEqualStrings("├", pane.glyph(column, bottom));
            for (bottom + 1..next) |row| try testing.expectEqualStrings("│", pane.glyph(column, @intCast(row)));
            try testing.expectEqualStrings("├", pane.glyph(column, next));
        }
        for (case.last) |owner| try testing.expectEqualStrings("╰", pane.glyph(pane.cardIndent(owner), pane.cardRow(owner, .bottom)));
    };
}

test "M23 ancestry a Reply join never overwrites the disclosure footer Title" {
    // At depth 6 of 60 columns the footer Title starts at the Reply's column.
    var comments: [8]bbr.review.Comment = undefined;
    for (&comments, 1..) |*comment, id| comment.* = .{
        .id = id,
        .parent_id = if (id > 1) id - 1 else null,
        .author = "Ada",
        .body = if (id == 7) "one\n\ntwo\n\nthree" else "x",
        .scope = if (id == 1) .{ .@"inline" = .{ .path = "a.zig", .start_to = 2, .to = 4 } } else null,
    };
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pane = try paintCards(a, &comments, &.{}, layout, 60, .{ .line = 5 }, theme_dark);
        const footer = pane.cardRow(.{ .comment = 7 }, .disclosure_footer);
        const reply = pane.cardIndent(.{ .comment = 8 });
        try testing.expectEqual(pane.cardIndent(.{ .comment = 7 }) + 2, reply);
        try testing.expectEqualStrings(" ", pane.glyph(reply, footer));
        try testing.expectEqualStrings("▸", pane.glyph(reply + 1, footer));
        try testing.expectEqual(footer + 1, pane.cardRow(.{ .comment = 8 }, .header));
        try testing.expectEqualStrings("├", pane.glyph(reply, footer + 1));
    }
}

test "a ReviewCard paints the Theme base background" {
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Ada", .body = "one\n\ntwo\n\nthree", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 2, .to = 4 } } },
        .{ .id = 2, .parent_id = 1, .author = "Bob", .body = "reply with `code`" },
        .{ .id = 3, .parent_id = 1, .author = "Cy", .body = "", .deleted = true },
        .{ .id = 4, .author = "Dee", .body = "", .deleted = true, .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 5 } } },
    };
    const drafts = [_]bbr.review.Draft{
        .{ .local_id = 1, .kind = .comment, .body = "draft reply", .parent = .{ .comment = 1 } },
        .{ .local_id = 2, .kind = .comment, .body = "unknown reply", .parent = .{ .comment = 1 }, .state = .outcome_unknown },
        .{ .local_id = 3, .kind = .comment, .body = "root draft", .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 1 } } },
        .{ .local_id = 4, .kind = .comment, .body = "unknown root", .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 1 } }, .state = .outcome_unknown },
    };
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for (@import("theme.zig").builtins) |builtin| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const theme = builtin.value;
        const pane = try paintCards(a, &comments, &drafts, layout, 100, .{ .line = 5 }, theme);
        var roles = std.EnumSet(@import("review_card.zig").CardRole).initEmpty();
        for (pane.visual_rows, 0..) |visual, row| switch (pane.buf.rows[visual.buffer_index]) {
            .comment, .draft => |card| if (!card.part.hasCodeBackground()) {
                roles.insert(card.role);
                for (0..pane.win.width) |col| {
                    errdefer std.debug.print("Theme {s} {t} {t} cell {d},{d}\n", .{ builtin.name, card.role, card.part, col, row });
                    try testing.expectEqual(theme.context.bg, pane.bg(col, @intCast(row)));
                }
            },
            else => {},
        };
        try testing.expectEqual(std.meta.tags(@import("review_card.zig").CardRole).len, roles.count());
    };
}

const card_test_diff =
    \\diff --git a/a.zig b/a.zig
    \\--- a/a.zig
    \\+++ b/a.zig
    \\@@ -1,2 +1,5 @@
    \\ one
    \\+two
    \\+three
    \\+four
    \\ five
    \\
;

test "M23 ancestry the dim band covers only anchored Diff Lines and leaves parent cards unchanged" {
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for (@import("theme.zig").builtins) |builtin| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const theme = builtin.value;
        const width: u16 = 100;
        const body: usize = if (layout == .unified) gutter_cols else width / 2 + 1 + side_gutter;

        const plain = try paintCardThread(a, layout, width, .plain_line, theme);
        try testing.expectEqual(theme.added.bg, plain.bg(body, plain.lineRow(3)));
        try testing.expectEqual(theme.comment.bg, plain.bg(2, plain.cardRow(.{ .comment = 1 }, .body)));

        const pane = try paintCardThread(a, layout, width, .reply_draft, theme);
        for ([_]u32{ 2, 3, 4 }) |line| try testing.expectEqual(theme.ancestryBg(theme.added.bg), pane.bg(body, pane.lineRow(line)));
        try testing.expectEqual(theme.context.bg, pane.bg(body, pane.lineRow(1)));
        try testing.expectEqual(theme.context.bg, pane.bg(body, pane.lineRow(5)));
        const root = pane.cardRow(.{ .comment = 1 }, .header);
        for (root..pane.cardRow(.{ .comment = 1 }, .disclosure_footer) + 1) |row| {
            for ([_]usize{ 0, 2, width - 1 }) |col| try testing.expectEqual(theme.comment.bg, pane.bg(col, @intCast(row)));
        }
        for ([_]u16{ pane.cardRow(.{ .comment = 2 }, .header), pane.cardRow(.{ .comment = 2 }, .bottom) }) |row| {
            try testing.expectEqual(theme.comment_reply.bg, pane.bg(5, row));
        }
        const draft = pane.cardRow(.{ .draft = 1 }, .header);
        try testing.expectEqual(theme.draft_reply.bg, pane.bg(9, draft));
        try testing.expectEqual(theme.cursorBg(theme.draft_reply.bg), pane.bg(10, draft + 1));
        try testing.expectEqual(theme.draft_reply.bg, pane.bg(9, pane.cardRow(.{ .draft = 1 }, .bottom)));

        const drafts = [_]bbr.review.Draft{
            .{ .local_id = 1, .kind = .comment, .body = "parent", .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 2 } } },
            .{ .local_id = 2, .kind = .comment, .body = "parent Reply", .parent = .{ .draft = 1 }, .state = .outcome_unknown },
            .{ .local_id = 3, .kind = .comment, .body = "cursor", .parent = .{ .draft = 2 } },
        };
        const draft_pane = try paintCards(a, &.{}, &drafts, layout, width, .{ .card = .{ .draft = 3 } }, theme);
        for ([_]u64{ 1, 2 }) |id| {
            const owner: @import("review_card.zig").Owner = .{ .draft = id };
            const header = draft_pane.cardRow(owner, .header);
            const bottom = draft_pane.cardRow(owner, .bottom);
            for (header..bottom + 1) |row| for (0..width) |col| {
                try testing.expectEqual(theme.context.bg, draft_pane.bg(col, @intCast(row)));
            };
        }
        const cursor = draft_pane.cardRow(.{ .draft = 3 }, .body);
        try testing.expectEqual(theme.cursorBg(theme.draft_reply.bg), draft_pane.bg(10, cursor));
    };
}

const stack_test_diff =
    \\diff --git a/a.zig b/a.zig
    \\--- a/a.zig
    \\+++ b/a.zig
    \\@@ -19,8 +19,8 @@
    \\ l19
    \\ l20
    \\ l21
    \\-old22
    \\+l22
    \\ l23
    \\ l24
    \\ l25
    \\ l26
    \\
;

test "M23 ancestry only the active path shows its Anchor Indicator" {
    const check = struct {
        fn isBoxGlyph(grapheme: []const u8) bool {
            for ([_][]const u8{ "╭", "╮", "╰", "╯", "│", "─", "├", "┤", "┬", "┴", "┼" }) |box| if (std.mem.eql(u8, grapheme, box)) return true;
            return false;
        }

        /// Every border cell and the Title of the card that `owner` names has the
        /// normal or the dim card border foreground. A `┬` right of the left border
        /// joins a Reply, so the caller checks it.
        fn expectCardChrome(pane: CardTestPane, theme: Theme, owner: @import("review_card.zig").Owner, normal: bool) !void {
            var seen = false;
            for (pane.visual_rows, 0..) |visual, row| switch (pane.buf.rows[visual.buffer_index]) {
                .comment, .draft => |card| if (std.meta.eql(card.owner, owner)) {
                    seen = true;
                    const expected = if (normal) theme.reviewCardStyle(card.role, .body, .{}).fg else theme.card_border_dim.fg;
                    for (card.indent..card.rightBorderColumn() + 1) |col| {
                        const cell = pane.win.readCell(@intCast(col), @intCast(row)).?;
                        const title = card.part == .header and col == card.indent + 3;
                        if (!title and !isBoxGlyph(cell.char.grapheme)) continue;
                        if (col > card.indent and std.mem.eql(u8, cell.char.grapheme, "┬")) continue;
                        errdefer std.debug.print("card {any} {t} cell {d},{d} '{s}'\n", .{ owner, card.part, col, row, cell.char.grapheme });
                        try testing.expectEqual(expected, cell.style.fg);
                    }
                },
                else => {},
            };
            try testing.expect(seen);
        }

        /// Column 0 holds `╭` on row `top`, `│` down to the root card's top border,
        /// and `╰` there, which joins the card's top-left corner `┬` in column 1.
        /// Every other Diff Line and card row has a blank column 0.
        fn expectIndicator(pane: CardTestPane, theme: Theme, indicator: ?struct { top: u16, root: u16 }) !void {
            for (pane.visual_rows, 0..) |visual, index| {
                const row: u16 = @intCast(index);
                switch (pane.buf.rows[visual.buffer_index]) {
                    .line, .line_pair, .comment, .draft => {},
                    else => continue,
                }
                const expected = if (indicator) |span|
                    (if (row == span.top) "╭" else if (row > span.top and row < span.root) "│" else if (row == span.root) "╰" else " ")
                else
                    " ";
                errdefer std.debug.print("indicator row {d}\n", .{row});
                try testing.expectEqualStrings(expected, pane.glyph(0, row));
                if (indicator != null and !std.mem.eql(u8, expected, " ")) {
                    try testing.expectEqual(theme.reviewCardStyle(.comment, .body, .{}).fg, pane.win.readCell(0, row).?.style.fg);
                }
            }
            if (indicator) |span| try testing.expectEqualStrings("┬", pane.glyph(1, span.root));
        }
    };
    const Owner = @import("review_card.zig").Owner;
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Ada", .body = "a", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 21, .to = 23 } } },
        .{ .id = 2, .author = "Bob", .body = "b", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 22, .to = 23 } } },
        .{ .id = 3, .author = "Cy", .body = "c", .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 23 } } },
        .{ .id = 4, .author = "Dee", .body = "d", .scope = .{ .@"inline" = .{ .path = "a.zig", .start_to = 22, .to = 25 } } },
        .{ .id = 5, .author = "Eve", .body = "e", .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 26 } } },
        .{ .id = 6, .parent_id = 5, .author = "Fay", .body = "reply" },
        .{ .id = 7, .parent_id = 6, .author = "Gus", .body = "nested" },
        .{ .id = 8, .parent_id = 5, .author = "Hal", .body = "sibling" },
        .{ .id = 9, .parent_id = 7, .author = "Ivy", .body = "child" },
    };
    const all = [_]Owner{ .{ .comment = 1 }, .{ .comment = 2 }, .{ .comment = 3 }, .{ .comment = 4 }, .{ .comment = 5 }, .{ .comment = 6 }, .{ .comment = 7 }, .{ .comment = 8 }, .{ .comment = 9 } };
    const Case = struct { focus: CardTestFocus, normal: []const u64, top: ?u32 = null };
    const cases = [_]Case{
        .{ .focus = .{ .line = 19 }, .normal = &.{} },
        .{ .focus = .{ .card = .{ .comment = 2 } }, .normal = &.{2}, .top = 22 },
        .{ .focus = .{ .card = .{ .comment = 4 } }, .normal = &.{4}, .top = 22 },
        .{ .focus = .{ .card = .{ .comment = 7 } }, .normal = &.{ 5, 6, 7 }, .top = 26 },
        .{ .focus = .{ .card = .{ .comment = 8 } }, .normal = &.{ 5, 8 }, .top = 26 },
    };
    const theme = theme_dark;
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        errdefer std.debug.print("layout {t} focus {any}\n", .{ layout, case.focus });
        const pane = try paintCardsOn(a, stack_test_diff, &comments, &.{}, layout, 140, case.focus, theme, &.{});
        const root_id: u64 = if (case.normal.len > 0) case.normal[0] else 0;
        try check.expectIndicator(pane, theme, if (case.top) |top| .{ .top = pane.lineRow(top), .root = pane.cardRow(.{ .comment = root_id }, .header) } else null);
        for (all) |owner| try check.expectCardChrome(pane, theme, owner, std.mem.indexOfScalar(u64, case.normal, owner.comment) != null);

        const dim = theme.card_border_dim.fg;
        const reply = pane.cardIndent(.{ .comment = 6 });
        const nested_join = pane.win.readCell(@intCast(pane.cardIndent(.{ .comment = 9 })), pane.cardRow(.{ .comment = 7 }, .bottom)).?;
        try testing.expectEqualStrings("┬", nested_join.char.grapheme);
        // A join cell is part of the border above it, so it takes that card's style.
        try testing.expectEqual(if (std.mem.indexOfScalar(u64, case.normal, 7) != null) theme.comment_reply.fg else dim, nested_join.style.fg);
        const reply_join = pane.win.readCell(@intCast(pane.cardIndent(.{ .comment = 7 })), pane.cardRow(.{ .comment = 6 }, .bottom)).?;
        try testing.expectEqualStrings("┬", reply_join.char.grapheme);
        try testing.expectEqual(if (std.mem.indexOfScalar(u64, case.normal, 6) != null) theme.comment_reply.fg else dim, reply_join.style.fg);
        const rail_fg = if (case.focus == .card and case.focus.card.comment == 8) theme.comment_reply.fg else dim;
        for (pane.cardRow(.{ .comment = 6 }, .bottom) + 1..pane.cardRow(.{ .comment = 8 }, .header) - 1) |row| {
            const rail = pane.win.readCell(@intCast(reply), @intCast(row)).?;
            errdefer std.debug.print("rail row {d}\n", .{row});
            try testing.expectEqualStrings("│", rail.char.grapheme);
            try testing.expectEqual(rail_fg, rail.style.fg);
        }
    };
}

test "sibling rails use the Active Path role past more than one sibling" {
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Root", .body = "x", .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 4 } } },
        .{ .id = 2, .parent_id = 1, .author = "A", .body = "x" },
        .{ .id = 3, .parent_id = 2, .author = "A child", .body = "x" },
        .{ .id = 4, .parent_id = 1, .author = "B", .body = "x" },
        .{ .id = 5, .parent_id = 4, .author = "B child", .body = "x" },
    };
    const drafts = [_]bbr.review.Draft{.{ .local_id = 1, .kind = .comment, .body = "x", .parent = .{ .comment = 1 }, .state = .outcome_unknown }};
    for ([_]buffer_mod.Layout{ .unified, .side_by_side }) |layout| for ([_]u16{ 60, 100 }) |width| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pane = try paintCards(arena.allocator(), &comments, &drafts, layout, width, .{ .card = .{ .draft = 1 } }, theme_dark);
        const expected = theme_dark.reviewCardStyle(.outcome_unknown_reply, .body, .{}).fg;
        for ([_][2]@import("review_card.zig").Owner{
            .{ .{ .comment = 2 }, .{ .comment = 4 } },
            .{ .{ .comment = 4 }, .{ .draft = 1 } },
        }) |pair| {
            const column = pane.cardIndent(pair[0]);
            for (pane.cardRow(pair[0], .bottom) + 1..pane.cardRow(pair[1], .header)) |row| {
                const cell = pane.win.readCell(@intCast(column), @intCast(row)).?;
                try testing.expectEqualStrings("│", cell.char.grapheme);
                try testing.expectEqual(expected, cell.style.fg);
            }
        }
    };
}

test "the help overlay floats a centered Keybindings modal from the Keymap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    var help = try help_mod.State.init(a, .default);
    defer help.deinit();
    drawHelp(a, win, theme_dark, help.view(), .{ .remote = true });

    const rows = help.view().lines;
    const rects = view_mod.solve(layouts.HelpSlot, layouts.help, layouts.Help{ .rows = rows.len }, .{ .width = 80, .height = 24 });
    const modal = rects.get(.surface).border;
    try testing.expectEqualStrings("╭", win.readCell(modal.x, modal.y).?.char.grapheme);
    try testing.expectEqualStrings("╯", win.readCell(modal.x + modal.width - 1, modal.y + modal.height - 1).?.char.grapheme);
    var top: std.ArrayList(u8) = .empty;
    for (modal.x..modal.x + modal.width) |col| try top.appendSlice(a, win.readCell(@intCast(col), modal.y).?.char.grapheme);
    try testing.expect(std.mem.indexOf(u8, top.items, " Keybindings ") != null);

    // The Motions heading, then `j ↓` in the bold accent, then at least three
    // blank cells before the description.
    const body = rects.get(.body).content;
    try testing.expectEqualStrings("M", win.readCell(body.x, body.y).?.char.grapheme);
    const key = win.readCell(body.x + 1, body.y + 1).?;
    try testing.expectEqualStrings("j", key.char.grapheme);
    try testing.expectEqual(theme_dark.accent, key.style.fg);
    try testing.expect(key.style.bold);
    const keys_end = body.x + 1 + 3;
    for (keys_end..keys_end + 3) |col| try testing.expectEqualStrings(" ", win.readCell(@intCast(col), body.y + 1).?.char.grapheme);
    try testing.expect(rows.len > body.height);
}

test "a wide help chord ends in an ellipsis, and a continued line has no description" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    var lines = [_]help_mod.Line{
        .{ .heading = "Motions" },
        .{ .entry = .{ .keys = "ctrl-a ctrl-b ctrl-c ctrl-d ctrl-e ctrl-f", .description = "long keys", .action = .down } },
        .{ .entry = .{ .keys = "k", .description = "short keys", .action = .up } },
        .{ .entry = .{ .keys = "K", .description = "", .action = .up, .continued = true } },
    };
    const help_view: help_mod.View = .{ .lines = &lines, .query = .none, .scroll = 0 };
    drawHelp(a, win, theme_dark, help_view, .{ .remote = true });
    const body = view_mod.solve(layouts.HelpSlot, layouts.help, help_view.layout(), .{ .width = 80, .height = 24 }).get(.body).content;
    const column = body.x + 1 + help_key_column_max + help_key_gap;
    try testing.expectEqualStrings("…", win.readCell(body.x + help_key_column_max, body.y + 1).?.char.grapheme);
    try testing.expectEqualStrings("l", win.readCell(column, body.y + 1).?.char.grapheme);
    try testing.expectEqualStrings("s", win.readCell(column, body.y + 2).?.char.grapheme);
    try testing.expectEqualStrings("K", win.readCell(body.x + 1, body.y + 3).?.char.grapheme);
    try testing.expectEqualStrings(" ", win.readCell(column, body.y + 3).?.char.grapheme);
}

test "the help overlay scrolls its lines and clamps the scroll at the end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    var help = try help_mod.State.init(a, .default);
    defer help.deinit();
    const rows = help.view().lines;
    const body = view_mod.solve(layouts.HelpSlot, layouts.help, layouts.Help{ .rows = rows.len }, .{ .width = 80, .height = 24 }).get(.body).content;

    // Scrolled one line, the body starts with the first `j ↓` entry.
    var help_view = help.view();
    help_view.scroll = 1;
    drawHelp(a, win, theme_dark, help_view, .{ .remote = true });
    try testing.expectEqualStrings("j", win.readCell(body.x + 1, body.y).?.char.grapheme);

    // A scroll past the end shows the last line on the last body row.
    win.clear();
    help_view.scroll = std.math.maxInt(usize);
    drawHelp(a, win, theme_dark, help_view, .{ .remote = true });
    const last = rows[rows.len - 1].entry.keys;
    try testing.expectEqualStrings(last[0..1], win.readCell(body.x + 1, body.y + body.height - 1).?.char.grapheme);
}

test "Selected Version help names horizontal keys and the absent File version" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var help = try help_mod.State.init(arena.allocator(), .default);
    defer help.deinit();
    var old_found = false;
    var new_found = false;
    for (help.view().lines) |line| {
        if (line != .entry) continue;
        const row = helpEntry(arena.allocator(), line.entry, .{ .remote = true, .old_version = false });
        if (std.mem.indexOf(u8, row.text, "select old File version") != null) {
            old_found = true;
            try testing.expect(!row.available);
            try testing.expectEqualStrings("h ←", line.entry.keys);
            try testing.expect(std.mem.indexOf(u8, row.text, "old File version absent") != null);
        }
        if (std.mem.indexOf(u8, row.text, "select new File version") != null) {
            new_found = true;
            try testing.expect(row.available);
            try testing.expectEqualStrings("l →", line.entry.keys);
        }
    }
    try testing.expect(old_found and new_found);
}

test "local help projection marks remote-only commands unavailable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var help = try help_mod.State.init(arena.allocator(), .default);
    defer help.deinit();
    var unavailable: usize = 0;
    for (help.view().lines) |line| {
        if (line != .entry) continue;
        const row = helpEntry(arena.allocator(), line.entry, .{ .remote = false });
        if (!row.available) unavailable += 1;
        if (line.entry.action) |action| if (keymap.isMotion(action)) try testing.expect(row.available);
    }
    // Remote-only commands, the Browser, plus edit, re-anchor, delete, and
    // the Overview Entry open without a selection, stay visible.
    try testing.expectEqual(@as(usize, 13), unavailable);
    try testing.expect(!try helpRowAvailable(arena.allocator(), .{ .remote = false }, "open entry in DiffPane"));
}

test "help keeps refused source Actions visible with typed reasons" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const availability: presentation.ActionAvailability = .{
        .remote = true,
        .selected_version = .old,
        .yank_refusal = .selected_content_unavailable,
        .inline_comment_refusal = .not_hunk_line,
        .suggestion_refusal = .old_version,
    };
    try testing.expect(!try helpRowAvailable(arena.allocator(), availability, "yank text (old content unavailable)"));
    try testing.expect(!try helpRowAvailable(arena.allocator(), availability, "inline comment (not a Hunk Line)"));
    try testing.expect(!try helpRowAvailable(arena.allocator(), availability, "suggestion (requires new File version)"));
}

test "delete stays discoverable in the help Overlay when it is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!try helpRowAvailable(arena.allocator(), .{ .remote = true, .delete_refusal = .descendant_locked }, "delete Comment or Draft"));
    try testing.expect(try helpRowAvailable(arena.allocator(), .{ .remote = true, .delete_refusal = null }, "delete Comment or Draft"));
}

test "re-anchor stays discoverable in the help Overlay when it is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!try helpRowAvailable(arena.allocator(), .{ .remote = true, .reanchor_refusal = .reply_inherits_scope }, "re-anchor local root Draft"));
    try testing.expect(try helpRowAvailable(arena.allocator(), .{ .remote = true, .reanchor_refusal = null }, "re-anchor local root Draft"));
}

test "edit stays discoverable in the help Overlay when it is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!try helpRowAvailable(arena.allocator(), .{ .remote = true, .edit_refusal = .submission_owns_draft }, "edit local Draft"));
    try testing.expect(try helpRowAvailable(arena.allocator(), .{ .remote = true, .edit_refusal = null }, "edit local Draft"));
}

test "M30 scrollbar the help Overlay Mouse section names the scroll bar drag" {
    var help = try help_mod.State.init(testing.allocator, .default);
    defer help.deinit();
    var section: []const u8 = "";
    var found = false;
    for (help.view().lines) |line| switch (line) {
        .heading => |title| section = title,
        .entry => |entry| if (std.mem.eql(u8, section, "Mouse") and std.mem.eql(u8, entry.keys, "track drag")) {
            try testing.expectEqualStrings("jump and drag scroll bar", entry.description);
            found = true;
        },
        else => {},
    };
    try testing.expect(found);
}

fn helpRowAvailable(allocator: std.mem.Allocator, availability: presentation.ActionAvailability, description: []const u8) !bool {
    var help = try help_mod.State.init(allocator, .default);
    defer help.deinit();
    for (help.view().lines) |line| if (line == .entry) {
        const row = helpEntry(allocator, line.entry, availability);
        if (std.mem.indexOf(u8, row.text, description) != null) return row.available;
    };
    return error.MissingHelpEntry;
}

test "help search paints rounded input boxes query and no matches from the same lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var help = try help_mod.State.init(testing.allocator, .default);
    defer help.deinit();
    _ = try help.applyKey(.default, .{ .codepoint = '/' }, 3);
    _ = try help.applyKey(.default, .{ .codepoint = 0, .text = "no-such-help-entry" }, 3);
    for ([_]u16{ 24, 40, 80 }) |width| {
        var screen = try vaxis.Screen.init(a, .{ .rows = 16, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win = headlessWindow(&screen);
        const projected = help.view();
        const rects = view_mod.solve(layouts.HelpSlot, layouts.help, projected.layout(), .{ .width = width, .height = 16 });
        drawHelp(a, win, theme_dark, projected, .{ .remote = true });
        try testing.expectEqual(@as(usize, 1), projected.lines.len);
        const query = rects.get(.query);
        const body = rects.get(.body).content;
        try testing.expectEqualStrings("╭", win.readCell(query.border.x, query.border.y).?.char.grapheme);
        try testing.expectEqualStrings("╭", win.readCell(query.border.x, body.y - 1).?.char.grapheme);
        try testing.expectEqualStrings("/", win.readCell(query.content.x, query.content.y).?.char.grapheme);
        var text: std.ArrayList(u8) = .empty;
        for (body.x..body.x + body.width) |col| try text.appendSlice(a, win.readCell(@intCast(col), body.y).?.char.grapheme);
        try testing.expect(std.mem.startsWith(u8, text.items, "No matches"));
    }
    _ = try help.applyKey(.default, .{ .codepoint = keymap.special.enter }, 3);
    try testing.expect(help.view().layout().query);
}

test "help clips long queries on grapheme boundaries and keeps the input tail visible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    var help = try help_mod.State.init(testing.allocator, .default);
    defer help.deinit();
    _ = try help.applyKey(.default, .{ .codepoint = '/' }, 3);
    _ = try help.applyKey(.default, .{ .codepoint = 0, .text = "👩‍💻" ** 20 ++ "needle" }, 3);
    const rect = view_mod.solve(layouts.HelpSlot, layouts.help, help.view().layout(), .{ .width = 24, .height = 12 }).get(.query).content;
    drawHelp(a, win, theme_dark, help.view(), .{ .remote = true });
    var text: std.ArrayList(u8) = .empty;
    for (rect.x..rect.x + rect.width) |col| {
        const grapheme = win.readCell(@intCast(col), rect.y).?.char.grapheme;
        try testing.expect(std.unicode.utf8ValidateSlice(grapheme));
        try text.appendSlice(a, grapheme);
    }
    try testing.expect(std.mem.indexOf(u8, text.items, "needle▏") != null);
}

test "help filtering keeps unavailable entries and paints their refusal after matching" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 16, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    var help = try help_mod.State.init(testing.allocator, .default);
    defer help.deinit();
    _ = try help.applyKey(.default, .{ .codepoint = '/' }, 3);
    _ = try help.applyKey(.default, .{ .codepoint = 0, .text = "select old File version" }, 3);
    try testing.expectEqual(@as(usize, 2), help.view().lines.len);
    const projected = help.view();
    const body = view_mod.solve(layouts.HelpSlot, layouts.help, projected.layout(), .{ .width = 100, .height = 16 }).get(.body).content;
    drawHelp(a, win, theme_dark, projected, .{ .remote = true, .old_version = false });
    const key = win.readCell(body.x + 1, body.y + 1).?;
    try testing.expectEqualStrings("h", key.char.grapheme);
    try testing.expectEqual(theme_dark.gutter.fg, key.style.fg);
    var text: std.ArrayList(u8) = .empty;
    for (body.x..body.x + body.width) |col| try text.appendSlice(a, win.readCell(@intCast(col), body.y + 1).?.char.grapheme);
    try testing.expect(std.mem.indexOf(u8, text.items, "old File version absent") != null);
    _ = try help.applyKey(.default, .{ .codepoint = 'u', .mods = .{ .ctrl = true } }, 3);
    _ = try help.applyKey(.default, .{ .codepoint = 0, .text = "absent" }, 3);
    try testing.expect(help.view().lines[0] == .no_matches);
}

fn browserRowText(a: std.mem.Allocator, win: Canvas, row: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..win.width) |col| try text.appendSlice(a, win.readCell(@intCast(col), row).?.char.grapheme);
    return std.mem.trimEnd(u8, text.items, " ");
}

fn browserTestNodes(a: std.mem.Allocator, title: []const u8) ![2]browser.RepositoryNode {
    const prs = try browser.PullRequestSummaries.create(a);
    prs.prs = try prs.arena.allocator().dupe(browser.PullRequestSummary, &.{.{
        .id = 7,
        .title = title,
        .state = "OPEN",
        .author_display_name = "Ada",
        .source_branch = "feature/cart",
        .destination_branch = "main",
        .updated_on = 1793318400,
        .approval_count = 2,
        .changes_requested_count = 1,
    }});
    return .{
        .{ .summary = .{ .slug = "sample", .name = "Sample", .updated_on = 1793318400 }, .expanded = true, .pull_requests = .{ .settled = .{ .loaded = prs } } },
        .{ .summary = .{ .slug = "api", .name = "api", .updated_on = null } },
    };
}

const browser_test_entries = [_]browser.Entry{
    .{ .repository = 0 },
    .{ .pull_request = .{ .repository = 0, .index = 0 } },
    .{ .repository = 1 },
    .{ .message = .{ .pull_requests_failed = .{ .repository = 1, .reason = error.Forbidden } } },
};

test "M24 startup the Detecting Frame names the branch in the loading dialog" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);

    drawDetecting(a, win, "feature/x", theme_dark);

    // The dialog matches the "Loading PR #N…" frame: 48×3 at x=16, y=10.
    try testing.expectEqualStrings("╭", win.readCell(16, 10).?.char.grapheme);
    const line = try browserRowText(a, win, 11);
    try testing.expect(std.mem.indexOf(u8, line, "│ Detecting PR for feature/x…") != null);
}

test "M24 browser the Browser Pane has rounded corners and the Workspace Title" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const nodes = try browserTestNodes(a, "Fix the cart");
    defer nodes[0].pull_requests.settled.loaded.destroy();
    drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &browser_test_entries, .cursor = 1, .scroll = 0 }, theme_dark);

    try testing.expectEqualStrings("╭", win.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("╮", win.readCell(79, 0).?.char.grapheme);
    try testing.expectEqualStrings("╰", win.readCell(0, 7).?.char.grapheme);
    try testing.expectEqualStrings("╯", win.readCell(79, 7).?.char.grapheme);
    const top = try browserRowText(a, win, 0);
    const title = std.mem.indexOf(u8, top, " check24 ").?;
    try testing.expect(title > 0);
    try testing.expectEqualStrings("│", win.readCell(0, 1).?.char.grapheme);

    drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &(browser_test_entries ++ browser_test_entries ++ browser_test_entries), .cursor = 1, .scroll = 0 }, theme_dark);
    try testing.expectEqualStrings("┃", win.readCell(79, 1).?.char.grapheme);
    try testing.expectEqualStrings("│", win.readCell(79, 6).?.char.grapheme);
}

test "M24 cache a cached count paints dim and a loaded count paints normal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    var nodes = try browserTestNodes(a, "Fix the cart");
    const summaries = nodes[0].pull_requests.settled.loaded;
    defer summaries.destroy();
    const content = childRect(win, @import("frame.zig").browserEntries(.{ .cols = 80, .rows = 8 }));
    const count_col = content.width - 1;
    const date_col = count_col - 3;

    nodes[0].pull_requests.settled = .{ .cached = summaries };
    drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &browser_test_entries, .cursor = 1, .scroll = 0 }, theme_dark);
    try testing.expectEqualStrings("1", content.readCell(count_col, 0).?.char.grapheme);
    try testing.expect(content.readCell(count_col, 0).?.style.dim);
    try testing.expect(!content.readCell(date_col, 0).?.style.dim);

    nodes[0].pull_requests.settled = .{ .loaded = summaries };
    drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &browser_test_entries, .cursor = 1, .scroll = 0 }, theme_dark);
    try testing.expectEqualStrings("1", content.readCell(count_col, 0).?.char.grapheme);
    try testing.expect(!content.readCell(count_col, 0).?.style.dim);
}

test "M24 cache cached PullRequest rows paint dim while their refresh runs and loaded rows paint normal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    var nodes = try browserTestNodes(a, "Fix the cart");
    const summaries = nodes[0].pull_requests.settled.loaded;
    defer summaries.destroy();
    const content = childRect(win, @import("frame.zig").browserEntries(.{ .cols = 80, .rows = 8 }));
    const title_col = 5;
    const author_col = content.width - @as(u16, @intCast(vaxis.gwidth.gwidth("Ada  2026-10-30  feature/cart → main  ✓2 ✗1", .unicode)));

    nodes[0].pull_requests = .{ .settled = .{ .cached = summaries }, .request = .{ .issued = 1 } };
    for ([_]?usize{ 1, null }) |cursor| {
        drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &browser_test_entries, .cursor = cursor, .scroll = 0 }, theme_dark);
        try testing.expectEqualStrings("#", content.readCell(2, 1).?.char.grapheme);
        try testing.expect(content.readCell(2, 1).?.style.dim);
        try testing.expectEqualStrings("F", content.readCell(title_col, 1).?.char.grapheme);
        try testing.expect(content.readCell(title_col, 1).?.style.dim);
        try testing.expectEqualStrings("A", content.readCell(author_col, 1).?.char.grapheme);
        try testing.expect(content.readCell(author_col, 1).?.style.dim);
    }

    nodes[0].pull_requests = .{ .settled = .{ .loaded = summaries } };
    drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &browser_test_entries, .cursor = 1, .scroll = 0 }, theme_dark);
    try testing.expect(!content.readCell(2, 1).?.style.dim);
    try testing.expect(!content.readCell(title_col, 1).?.style.dim);
    try testing.expect(!content.readCell(author_col, 1).?.style.dim);
}

test "M24 browser a PullRequest row keeps its title when a long Branch does not fit at 80 columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    const content = childRect(win, @import("frame.zig").browserEntries(.{ .cols = 80, .rows = 8 }));
    drawBrowserPullRequest(a, content, 0, .{
        .id = 7,
        .title = "Fix the cart",
        .state = "OPEN",
        .author_display_name = "Ada",
        .source_branch = "renovate/" ++ "x" ** 70,
        .destination_branch = "main",
        .updated_on = 1793318400,
    }, theme_dark.sidebar_item);
    try testing.expectEqualStrings("  #7 Fix the cart", try browserRowText(a, content, 0));

    drawBrowserPullRequest(a, content, 1, .{
        .id = 8,
        .title = "Fix the cart",
        .state = "OPEN",
        .author_display_name = "Ada",
        .source_branch = "feature/cart",
        .destination_branch = "main",
        .updated_on = 1793318400,
    }, theme_dark.sidebar_item);
    const row = try browserRowText(a, content, 1);
    try testing.expect(std.mem.startsWith(u8, row, "  #8 Fix the cart"));
    try testing.expect(std.mem.endsWith(u8, row, "feature/cart → main  ✓0 ✗0"));
}

test "M24 browser entries show their facts and truncate the title first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win = headlessWindow(&screen);
    var nodes = try browserTestNodes(a, "Fix the cart");
    defer nodes[0].pull_requests.settled.loaded.destroy();
    drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &browser_test_entries, .cursor = 1, .scroll = 0 }, theme_dark);

    const content = childRect(win, @import("frame.zig").browserEntries(.{ .cols = 80, .rows = 8 }));
    const repository = try browserRowText(a, content, 0);
    try testing.expect(std.mem.startsWith(u8, repository, "▾ Sample  sample"));
    try testing.expect(std.mem.endsWith(u8, repository, "2026-10-30  1"));
    const pull_request = try browserRowText(a, content, 1);
    try testing.expect(std.mem.startsWith(u8, pull_request, "  #7 Fix the cart"));
    try testing.expect(std.mem.endsWith(u8, pull_request, "Ada  2026-10-30  feature/cart → main  ✓2 ✗1"));
    try testing.expectEqual(theme_dark.sidebar_selected.bg, content.readCell(0, 1).?.style.bg);
    const unknown = try browserRowText(a, content, 2);
    try testing.expect(std.mem.startsWith(u8, unknown, "▸ api"));
    try testing.expect(std.mem.indexOf(u8, unknown, "api  api") == null);
    try testing.expect(std.mem.endsWith(u8, unknown, "?"));
    try testing.expectEqualStrings("  PullRequests not loaded: Forbidden", try browserRowText(a, content, 3));
    try testing.expect(!content.readCell(content.width - 1, 0).?.style.dim);

    const summaries = nodes[0].pull_requests.settled.loaded;
    nodes[0].pull_requests.settled = .{ .cached = summaries };
    drawBrowser(a, win, .{ .workspace = "check24", .nodes = &nodes, .entries = &browser_test_entries, .cursor = 1, .scroll = 0 }, theme_dark);
    try testing.expect(content.readCell(content.width - 1, 0).?.style.dim);
    nodes[0].pull_requests.settled = .{ .loaded = summaries };

    var narrow_screen = try vaxis.Screen.init(a, .{ .rows = 8, .cols = 60, .x_pixel = 0, .y_pixel = 0 });
    defer narrow_screen.deinit(a);
    const narrow = headlessWindow(&narrow_screen);
    const long = try browserTestNodes(a, "Fix the cart so that every checkout keeps its coupon");
    defer long[0].pull_requests.settled.loaded.destroy();
    drawBrowser(a, narrow, .{ .workspace = "check24", .nodes = &long, .entries = &browser_test_entries, .cursor = null, .scroll = 0 }, theme_dark);
    const narrow_content = childRect(narrow, @import("frame.zig").browserEntries(.{ .cols = 60, .rows = 8 }));
    const truncated = try browserRowText(a, narrow_content, 1);
    try testing.expect(std.mem.startsWith(u8, truncated, "  #7 Fix"));
    try testing.expect(std.mem.indexOf(u8, truncated, "…") != null);
    try testing.expect(std.mem.endsWith(u8, truncated, "Ada  2026-10-30  feature/cart → main  ✓2 ✗1"));
}

const overview_test_records = [_]comment_overview.Record{
    .{
        .owner = .{ .comment = 1 },
        .parent = null,
        .depth = 0,
        .role = .comment,
        .author = "Ada",
        .scope = .{ .@"inline" = .{ .path = "src/tui/render.zig", .to = 12, .start_to = 10 } },
        .file = null,
        .tree_path = "src/tui/render.zig",
        .scope_state = .current,
        .resolved = true,
        .mine = false,
        .excerpt = "Looks good to me",
        .haystack = "",
        .review_rank = 0,
        .recency_rank = 0,
    },
    .{
        .owner = .{ .comment = 2 },
        .parent = .{ .comment = 1 },
        .depth = 1,
        .role = .comment_reply,
        .author = "Grace",
        .scope = .{ .@"inline" = .{ .path = "src/tui/render.zig", .to = 12, .start_to = 10 } },
        .file = null,
        .tree_path = "src/tui/render.zig",
        .scope_state = .current,
        .resolved = true,
        .mine = false,
        .excerpt = "Agreed",
        .haystack = "",
        .review_rank = 1,
        .recency_rank = 1,
    },
    .{
        .owner = .{ .draft = 3 },
        .parent = null,
        .depth = 0,
        .role = .draft,
        .author = "You",
        .scope = .review,
        .file = null,
        .tree_path = "",
        .scope_state = .current,
        .resolved = false,
        .mine = true,
        .excerpt = "Ship it",
        .haystack = "",
        .review_rank = 2,
        .recency_rank = 2,
    },
};

const overview_test_entries = [_]comment_overview.Entry{
    .{ .record = 0, .context = false },
    .{ .record = 1, .context = false },
    .{ .record = 2, .context = false },
};

pub const overview_test_frame: comment_overview.Frame = .{
    .records = &overview_test_records,
    .listing = .{ .entries = &overview_test_entries, .matches = 3, .records = 3 },
    .selected = 1,
    .cell_metrics = terminal_cell_metrics,
};

const overview_test_diff: bbr.diff.Diff = .{ .files = &.{} };

/// drawCommentOverview reads only the Frame, so the other fields hold no Review.
pub fn overviewTestReview(geometry: @import("frame.zig").Geometry, overview: comment_overview.Frame) !ReviewProjection {
    const buffer: Buffer = .{ .rows = &.{}, .layout = .unified };
    return .{
        .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1),
        .identity = .{ .remote = .{ .workspace = "workspace", .repository = "repo", .pull_request_id = 1 } },
        .session_epoch = 1,
        .header = .{ .title = "Overview", .source_ref = "feature", .base_ref = "main", .source_commit = "source", .base_commit = "base", .locator = "repo", .source_label = "Bitbucket" },
        .pull_request = null,
        .reviewer_verdict = null,
        .diff = &overview_test_diff,
        .threads = &.{},
        .drafts = &.{},
        .buffer = buffer,
        .navigation = Nav.init(0, geometry.rows),
        .preferences = .{},
        .selected_version = .new,
        .isolated_file = null,
        .frame = .{
            .revision = 1,
            .visual_rows_revision = 1,
            .geometry = geometry,
            .panes = frame_mod.paneRects(geometry),
            .visual_rows = &.{},
            .buffer = buffer,
            .navigation = Nav.init(0, geometry.rows),
            .main_pane = .comment_overview,
            .overview = overview,
        },
    };
}

fn overviewRowText(a: std.mem.Allocator, win: Canvas, x: u16, row: u16, width: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (x..x + width) |col| try text.appendSlice(a, win.readCell(@intCast(col), row).?.char.grapheme);
    return text.items;
}

test "M29 overview the Comment Overview has rounded corners, its Title, and a rule that joins the border" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: @import("frame.zig").Geometry = .{ .cols = 80, .rows = 12 };
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    drawCommentOverview(a, win, try overviewTestReview(geometry, overview_test_frame), theme_dark);

    const rects = @import("frame.zig").overviewRects(geometry);
    const box = rects.overview;
    const right = box.x + box.width - 1;
    const bottom = box.y + box.height - 1;
    try testing.expectEqualStrings("╭", win.readCell(box.x, box.y).?.char.grapheme);
    try testing.expectEqualStrings("╮", win.readCell(right, box.y).?.char.grapheme);
    try testing.expectEqualStrings("╰", win.readCell(box.x, bottom).?.char.grapheme);
    try testing.expectEqualStrings("╯", win.readCell(right, bottom).?.char.grapheme);
    try testing.expectEqualStrings("─ Comment Overview 3/3 ─", try overviewRowText(a, win, box.x + 1, box.y, 24));
    try testing.expectEqual(rects.filter.y + 2, rects.entries.y);
    try testing.expectEqualStrings("├", win.readCell(box.x, rects.filter.y + 1).?.char.grapheme);
    try testing.expectEqualStrings("┤", win.readCell(right, rects.filter.y + 1).?.char.grapheme);
    try testing.expectEqualStrings("/filter", try overviewRowText(a, win, rects.filter.x, rects.filter.y, 7));
    try testing.expectEqualStrings("a mine", try overviewRowText(a, win, rects.filter.x + rects.filter.width - 6, rects.filter.y, 6));
}

test "M29 overview the filter row shows the query, the cursor cell, and the active chips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: @import("frame.zig").Geometry = .{ .cols = 120, .rows = 12 };
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const rects = @import("frame.zig").overviewRects(geometry);
    const chips = "u unresolved  d drafts  a mine  o newest first";
    const chips_x = rects.filter.x + rects.filter.width - chips.len;
    var overview = overview_test_frame;
    var state: comment_overview.State = .{ .unresolved_only = true, .mine_only = true, .order = .newest_first };
    state.setQuery("ada");
    overview.state = &state;
    overview.query_input = true;
    drawCommentOverview(a, win, try overviewTestReview(geometry, overview), theme_dark);

    try testing.expectEqualStrings("/ada▏ ", try overviewRowText(a, win, rects.filter.x, rects.filter.y, 6));
    try testing.expectEqualStrings(chips, try overviewRowText(a, win, @intCast(chips_x), rects.filter.y, chips.len));
    const style = struct {
        fn at(w: Canvas, x: usize, y: u16) vaxis.Style {
            return w.readCell(@intCast(x), y).?.style;
        }
    }.at;
    const active = theme_dark.overviewStyle(.chip_active, .comment);
    const muted = theme_dark.overviewStyle(.chip, .comment);
    try testing.expectEqual(theme_dark.overviewStyle(.query, .comment).fg, style(win, rects.filter.x + 1, rects.filter.y).fg);
    for ([_]struct { offset: usize, style: vaxis.Style }{
        .{ .offset = 0, .style = active },
        .{ .offset = 14, .style = muted },
        .{ .offset = 24, .style = active },
        .{ .offset = 32, .style = muted },
    }) |chip| {
        const cell = style(win, chips_x + chip.offset, rects.filter.y);
        try testing.expectEqual(chip.style.fg, cell.fg);
        try testing.expectEqual(chip.style.bold, cell.bold);
    }
    try testing.expect(!std.meta.eql(active.fg, muted.fg) or active.bold != muted.bold);

    state.setQuery("");
    overview.query_input = false;
    drawCommentOverview(a, win, try overviewTestReview(geometry, overview), theme_dark);
    try testing.expectEqualStrings("/filter", try overviewRowText(a, win, rects.filter.x, rects.filter.y, 7));
    try testing.expectEqual(theme_dark.overviewStyle(.placeholder, .comment).fg, style(win, rects.filter.x + 1, rects.filter.y).fg);
}

test "M29 overview an open long query drops its start so its end and the cursor cell stay visible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 1, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen).child(.{ .width = 50, .height = 1 });
    var overview = overview_test_frame;
    var state: comment_overview.State = .{};
    state.setQuery("a" ** 60 ++ "needle");
    overview.state = &state;
    overview.query_input = true;
    drawOverviewFilter(a, win, &overview, theme_dark);
    try testing.expectEqualStrings("/" ++ "a" ** 42 ++ "needle▏", try overviewRowText(a, win, 0, 0, 50));

    overview.query_input = false;
    drawOverviewFilter(a, win, &overview, theme_dark);
    try testing.expectEqualStrings("/" ++ "a" ** 48 ++ "…", try overviewRowText(a, win, 0, 0, 50));
}

test "M29 overview the Main Pane paints one Pane at a time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: frame_mod.Geometry = .{ .cols = 80, .rows = 12 };
    const diff = try a.create(bbr.diff.Diff);
    diff.* = try bbr.diff.parse(a,
        \\diff --git a/a.zig b/a.zig
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -1 +1 @@
        \\-old
        \\+needle
        \\
    );
    const buf = try buffer_mod.build(a, diff.*, .unified);
    var review = try overviewTestReview(geometry, overview_test_frame);
    review.diff = diff;
    review.buffer = buf;
    review.frame.buffer = buf;
    review.frame.visual_rows = try frame_mod.buildVisualRowsWithOptions(a, buf.rows, .bytes, .{ .layout = .unified, .width = review.frame.panes.diff_content.width });
    review.frame.navigation = Nav.init(review.frame.visual_rows.len, review.frame.panes.diff_content.height);
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const Text = struct {
        fn has(alloc: std.mem.Allocator, w: Canvas, needle: []const u8) !bool {
            for (0..w.height) |row| {
                const text = try overviewRowText(alloc, w, 0, @intCast(row), w.width);
                if (std.mem.indexOf(u8, text, needle) != null) return true;
            }
            return false;
        }
    };

    review.frame.main_pane = .diff_pane;
    drawReview(a, win, review, theme_dark, 0);
    try testing.expect(try Text.has(a, win, "needle"));
    try testing.expect(try Text.has(a, win, "a.zig · Changes"));
    try testing.expect(!try Text.has(a, win, "Comment Overview"));

    review.frame.main_pane = .comment_overview;
    drawCommentOverview(a, win, review, theme_dark);
    try testing.expect(try Text.has(a, win, "Comment Overview 3/3"));
    try testing.expect(!try Text.has(a, win, "needle"));
    try testing.expect(!try Text.has(a, win, "Changes"));
}

test "M29 overview paints the Theme base background" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: @import("frame.zig").Geometry = .{ .cols = 90, .rows = 14 };
    const rects = @import("frame.zig").overviewRects(geometry);
    var overview = overview_test_frame;
    overview.query_input = true;
    const contexts = [_]comment_overview.Entry{ .{ .record = 0, .context = true }, .{ .record = 1, .context = false }, .{ .record = 2, .context = false } };
    overview.listing.entries = &contexts;
    const review = try overviewTestReview(geometry, overview);
    const selected: @import("frame.zig").Rect = .{ .x = rects.entries.x, .y = rects.entries.y + 1, .width = rects.entries.width, .height = 1 };
    const backdrop: vaxis.Cell.Color = .{ .rgb = .{ 1, 2, 3 } };
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    for (@import("theme.zig").builtins) |builtin| {
        const theme = builtin.value;
        win.fill(.{ .style = .{ .bg = backdrop } });
        drawCommentOverview(a, win, review, theme);
        const box = rects.overview;
        for (box.y..box.y + box.height) |row| for (box.x..box.x + box.width) |col| {
            errdefer std.debug.print("Theme {s} cell {d},{d}\n", .{ builtin.name, col, row });
            const style = win.readCell(@intCast(col), @intCast(row)).?.style;
            const expected = if (selected.contains(@intCast(col), @intCast(row))) theme.cursorBg(theme.context.bg) else theme.context.bg;
            try testing.expectEqual(expected, style.bg);
            try testing.expect(!style.reverse);
        };
    }
}

test "M29 overview an entry row shows the indent, the resolved mark, the author, the scope label, and the excerpt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: @import("frame.zig").Geometry = .{ .cols = 100, .rows = 12 };
    const rects = @import("frame.zig").overviewRects(geometry);
    var records = overview_test_records ++ [_]comment_overview.Record{
        .{ .owner = .{ .comment = 4 }, .parent = null, .depth = 0, .role = .comment, .author = "Lin", .scope = .{ .@"inline" = .{ .path = "lib.zig", .from = 7 } }, .file = null, .tree_path = "lib.zig", .scope_state = null, .resolved = false, .mine = false, .excerpt = "Why?", .haystack = "", .review_rank = 3, .recency_rank = 3 },
        .{ .owner = .{ .comment = 5 }, .parent = null, .depth = 0, .role = .comment, .author = "Kim", .scope = .{ .file = .{ .path = "docs/a.md", .source_commit = "c" } }, .file = null, .tree_path = "docs/a.md", .scope_state = .outdated, .resolved = false, .mine = false, .excerpt = "Typo", .haystack = "", .review_rank = 4, .recency_rank = 4 },
    };
    records[0].scope_state = .moved;
    const entries = [_]comment_overview.Entry{ .{ .record = 0, .context = true }, .{ .record = 1, .context = false }, .{ .record = 2, .context = false }, .{ .record = 3, .context = false }, .{ .record = 4, .context = false } };
    var overview = overview_test_frame;
    overview.records = &records;
    overview.listing = .{ .entries = &entries, .matches = 4, .records = 5 };
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    drawCommentOverview(a, win, try overviewTestReview(geometry, overview), theme_dark);

    const x = rects.entries.x;
    const y = rects.entries.y;
    const expected = [_][]const u8{
        "✓ Ada  src/tui/render.zig:L10-L12 (moved)  Looks good to me",
        "  Grace  Agreed",
        "You  Review  Ship it",
        "Lin  lib.zig:L7 old (unavailable)  Why?",
        "Kim  docs/a.md (outdated)  Typo",
    };
    for (expected, 0..) |text, row| {
        const width: u16 = @intCast(try std.unicode.utf8CountCodepoints(text));
        try testing.expectEqualStrings(text, try overviewRowText(a, win, x, y + @as(u16, @intCast(row)), width));
    }
    try testing.expectEqualStrings("Comment Overview 4/5", try overviewRowText(a, win, rects.overview.x + 3, rects.overview.y, 20));

    for (0..try std.unicode.utf8CountCodepoints(expected[0])) |col| try testing.expectEqual(theme_dark.card_border_dim.fg, win.readCell(x + @as(u16, @intCast(col)), y).?.style.fg);
    try testing.expectEqual(theme_dark.cursorBg(theme_dark.context.bg), win.readCell(x + rects.entries.width - 1, y + 1).?.style.bg);
    try testing.expectEqual(theme_dark.reviewCardStyle(.comment_reply, .header, .{}).fg, win.readCell(x + 2, y + 1).?.style.fg);
    try testing.expectEqual(theme_dark.reviewCardStyle(.draft, .header, .{}).fg, win.readCell(x, y + 2).?.style.fg);
    try testing.expectEqual(theme_dark.section.fg, win.readCell(x + 5, y + 2).?.style.fg);
    try testing.expectEqual(theme_dark.context.fg, win.readCell(x + 13, y + 2).?.style.fg);
    try testing.expectEqual(theme_dark.context.bg, win.readCell(x, y + 2).?.style.bg);

    overview.listing.entries = &overview_test_entries;
    drawCommentOverview(a, win, try overviewTestReview(geometry, overview), theme_dark);
    try testing.expectEqualStrings("✓", win.readCell(x, y).?.char.grapheme);
    try testing.expectEqual(theme_dark.resolvedThreadStyle().fg, win.readCell(x, y).?.style.fg);
    try testing.expectEqual(theme_dark.reviewCardStyle(.comment, .header, .{}).fg, win.readCell(x + 2, y).?.style.fg);
}

test "M29 overview a narrow row cuts the path start and the row end with …" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "src/very/long/directory/structure/for/the/overview/file.zig";
    var records = [_]comment_overview.Record{overview_test_records[2]};
    records[0].scope = .{ .@"inline" = .{ .path = path, .to = 3 } };
    records[0].excerpt = "hello";
    const entries = [_]comment_overview.Entry{.{ .record = 0, .context = false }};
    var overview = overview_test_frame;
    overview.records = &records;
    overview.listing = .{ .entries = &entries, .matches = 1, .records = 1 };
    overview.selected = null;

    const wide: @import("frame.zig").Geometry = .{ .cols = 120, .rows = 8 };
    var screen = try vaxis.Screen.init(a, .{ .rows = wide.rows, .cols = wide.cols, .x_pixel = 0, .y_pixel = 0 });
    var win = headlessWindow(&screen);
    drawCommentOverview(a, win, try overviewTestReview(wide, overview), theme_dark);
    var rects = @import("frame.zig").overviewRects(wide);
    const label = "You  …" ++ path[path.len - 39 ..] ++ ":L3  hello";
    try testing.expectEqualStrings(label, try overviewRowText(a, win, rects.entries.x, rects.entries.y, @intCast(try std.unicode.utf8CountCodepoints(label))));

    const narrow: @import("frame.zig").Geometry = .{ .cols = 60, .rows = 8 };
    var narrow_screen = try vaxis.Screen.init(a, .{ .rows = narrow.rows, .cols = narrow.cols, .x_pixel = 0, .y_pixel = 0 });
    win = headlessWindow(&narrow_screen);
    drawCommentOverview(a, win, try overviewTestReview(narrow, overview), theme_dark);
    rects = @import("frame.zig").overviewRects(narrow);
    const row = try overviewRowText(a, win, rects.entries.x, rects.entries.y, rects.entries.width);
    try testing.expectEqual(@as(u16, 29), rects.entries.width);
    try testing.expectEqualStrings("You  …" ++ path[path.len - 39 ..][0..22] ++ "…", row);
}

test "M29 overview an empty Review shows the empty message" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: @import("frame.zig").Geometry = .{ .cols = 80, .rows = 10 };
    const rects = @import("frame.zig").overviewRects(geometry);
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);

    drawCommentOverview(a, win, try overviewTestReview(geometry, .{ .cell_metrics = terminal_cell_metrics }), theme_dark);
    const empty = "No Comments or Drafts in this Review";
    try testing.expectEqualStrings(empty, try overviewRowText(a, win, rects.entries.x, rects.entries.y, empty.len));
    try testing.expectEqual(theme_dark.gutter.fg, win.readCell(rects.entries.x, rects.entries.y).?.style.fg);
    try testing.expectEqualStrings("Comment Overview 0/0", try overviewRowText(a, win, rects.overview.x + 3, rects.overview.y, 20));

    var filtered = overview_test_frame;
    filtered.listing = .{ .matches = 0, .records = 3 };
    filtered.selected = null;
    drawCommentOverview(a, win, try overviewTestReview(geometry, filtered), theme_dark);
    const none = "No entry matches the filters";
    try testing.expectEqualStrings(none, try overviewRowText(a, win, rects.entries.x, rects.entries.y, none.len));
}

test "M29 overview the File Tree paints the root entry and the filter row shows the File Tree Filter chip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: @import("frame.zig").Geometry = .{ .cols = 120, .rows = 12 };
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const rects = @import("frame.zig").overviewRects(geometry);
    const sidebar = rects.sidebar_content;
    const diff = try bbr.diff.parse(a, "diff --git a/src/a.zig b/src/a.zig\n--- a/src/a.zig\n+++ b/src/a.zig\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/top.zig b/top.zig\n--- a/top.zig\n+++ b/top.zig\n@@ -1 +1 @@\n-a\n+b\n");
    const tree = try @import("file_tree.zig").build(a, diff, &.{ .{ .comments = 2 }, .{ .drafts = 1 } }, &.{ .{}, .{} }, &.{}, null, sidebar.width, sidebar.height, .{ .directory = "src" }, 0, terminal_cell_metrics, true);

    const cases = [_]struct { filter: @import("file_tree.zig").Identity, path: []const u8, chip: []const u8 }{
        .{ .filter = .{ .directory = "src" }, .path = "src", .chip = "in src/" },
        .{ .filter = .{ .file = 0 }, .path = "src/a.zig", .chip = "in src/a.zig" },
    };
    for (cases) |case| {
        var overview = overview_test_frame;
        const state: comment_overview.State = .{ .file_tree_filter = case.filter };
        overview.state = &state;
        overview.filter_path = case.path;
        var review = try overviewTestReview(geometry, overview);
        review.frame.file_tree = tree;
        drawCommentOverview(a, win, review, theme_dark);

        const chips = try std.fmt.allocPrint(a, "{s}  u unresolved  d drafts  a mine  o review order", .{case.chip});
        const chips_x: u16 = @intCast(rects.filter.x + rects.filter.width - chips.len);
        try testing.expectEqualStrings(chips, try overviewRowText(a, win, chips_x, rects.filter.y, @intCast(chips.len)));
        const cell = win.readCell(chips_x, rects.filter.y).?.style;
        try testing.expectEqual(theme_dark.overviewStyle(.chip_active, .comment).fg, cell.fg);
        try testing.expectEqual(theme_dark.overviewStyle(.chip_active, .comment).bold, cell.bold);
    }

    try testing.expectEqualStrings("  All Files", try overviewRowText(a, win, sidebar.x, sidebar.y, 11));
    try testing.expectEqualStrings("●2 ✎1", try overviewRowText(a, win, sidebar.x + sidebar.width - 5, sidebar.y, 5));
    try testing.expectEqualStrings(" ▾ src/", try overviewRowText(a, win, sidebar.x, sidebar.y + 1, 7));
    try testing.expectEqual(theme_dark.sidebar_selected.bg, win.readCell(sidebar.x, sidebar.y + 1).?.style.bg);
}

test "M29 overview the File Tree selects only the cursor and marks no active File" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const geometry: @import("frame.zig").Geometry = .{ .cols = 120, .rows = 12 };
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const sidebar = @import("frame.zig").overviewRects(geometry).sidebar_content;
    const diff = try bbr.diff.parse(a, "diff --git a/src/a.zig b/src/a.zig\n--- a/src/a.zig\n+++ b/src/a.zig\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/top.zig b/top.zig\n--- a/top.zig\n+++ b/top.zig\n@@ -1 +1 @@\n-a\n+b\n");
    // The hidden DiffPane's active File is top.zig, and the cursor is on the root entry.
    const tree = try @import("file_tree.zig").build(a, diff, &.{ .{}, .{} }, &.{ .{}, .{} }, &.{}, 1, sidebar.width, sidebar.height, .root, 0, terminal_cell_metrics, true);
    try testing.expect(tree.entries[3].active and tree.entries[1].active_descendant == false);
    var review = try overviewTestReview(geometry, overview_test_frame);
    review.frame.file_tree = tree;
    drawCommentOverview(a, win, review, theme_dark);

    try testing.expectEqual(theme_dark.sidebar_selected.bg, win.readCell(sidebar.x, sidebar.y).?.style.bg);
    for (1..tree.entries.len) |row| {
        const cell = win.readCell(sidebar.x, sidebar.y + @as(u16, @intCast(row))).?;
        try testing.expectEqual(theme_dark.sidebar_item.bg, cell.style.bg);
        try testing.expectEqualStrings(" ", cell.char.grapheme);
    }
}

test "M29 overview a cut excerpt keeps whole graphemes and ends with … on a wide row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const combining = "a" ** 199 ++ "e\u{301} more";
    const family = "a" ** 190 ++ "👨\u{200d}👩\u{200d}👧 more";
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Ada", .body = combining },
        .{ .id = 2, .author = "Bob", .body = family },
    };
    const index = try comment_overview.buildIndex(a, .{
        .diff = overview_test_diff,
        .threads = try bbr.review.buildThreads(a, &comments),
        .drafts = &.{},
        .scope_projections = &.{},
        .mention_names = &.{},
        .authenticated_account_uuid = null,
        .cell_metrics = terminal_cell_metrics,
    });
    const state: comment_overview.State = .{};
    var overview = overview_test_frame;
    overview.records = index.records;
    overview.listing = try comment_overview.buildListing(a, &index, &state);
    overview.selected = null;

    const geometry: @import("frame.zig").Geometry = .{ .cols = 300, .rows = 8 };
    var screen = try vaxis.Screen.init(a, .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    drawCommentOverview(a, win, try overviewTestReview(geometry, overview), theme_dark);
    const rects = @import("frame.zig").overviewRects(geometry);
    const expected = [_][]const u8{
        "Ada  Review  " ++ "a" ** 199 ++ "…",
        "Bob  Review  " ++ "a" ** 190 ++ "…",
    };
    for (expected, 0..) |line, row| {
        const painted = try overviewRowText(a, win, rects.entries.x, rects.entries.y + @as(u16, @intCast(row)), rects.entries.width);
        try testing.expectEqualStrings(line, std.mem.trimEnd(u8, painted, " "));
    }
}
/// A Session of `files` Files with `lines` added Lines each.
fn testScrollSession(files: usize, lines: usize) !*@import("session.zig").Session {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(testing.allocator);
    for (0..files) |file| {
        try raw.print(testing.allocator, "diff --git a/f{d}.zig b/f{d}.zig\n--- a/f{d}.zig\n+++ b/f{d}.zig\n@@ -0,0 +1,{d} @@\n", .{ file, file, file, file, lines });
        for (0..lines) |index| try raw.print(testing.allocator, "+line {d}\n", .{index});
    }
    return testRawSession(raw.items, &.{});
}

/// A Session of Pull Request 1 over the diff `raw` with `comments`.
fn testRawSession(raw: []const u8, comments: []const bbr.review.Comment) !*@import("session.zig").Session {
    const session = try @import("session.zig").create(testing.allocator);
    errdefer session.destroy();
    const a = session.arena.allocator();
    session.source = .{ .remote = .{ .id = 1, .title = "Scroll", .state = "OPEN", .author_display_name = "Ada", .source_branch = "feature", .destination_branch = "main", .source_commit = "source", .destination_commit = "base" } };
    session.header = .{ .title = "Scroll", .source_ref = "feature", .base_ref = "main", .source_commit = "source", .base_commit = "base", .locator = "repo", .source_label = "Bitbucket" };
    session.diff = try bbr.diff.parse(a, try a.dupe(u8, raw));
    if (comments.len > 0) session.threads = try bbr.review.buildThreads(a, try a.dupe(bbr.review.Comment, comments));
    try session.initializeEnrichment();
    return session;
}

fn testScrollPresentation(store: *bbr.review.InMemoryStore, files: usize, lines: usize, geometry: frame_mod.Geometry) !presentation.Presentation {
    return presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .cell_metrics = terminal_cell_metrics }, .{
        .initial = .{ .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1), .session = try testScrollSession(files, lines) },
        .geometry = geometry,
    });
}

/// Each Pane track paints the thumb of its `frame.scrollState` and no thumb
/// glyph outside it.
fn expectPaneThumbs(win: Canvas, frame: frame_mod.Projection) !void {
    for ([_]frame_mod.ScrollBar{ .sidebar, .diff_pane }) |bar| {
        const state = frame_mod.scrollState(frame, bar).?;
        const range = state.thumb();
        for (0..state.track.height) |cell| {
            const on_thumb = if (range) |thumb| cell >= thumb.first and cell < thumb.first + thumb.len else false;
            try testing.expectEqual(on_thumb, paintedThumb(win, state.track.x, @intCast(state.track.y + cell)));
        }
    }
}

fn paintedThumb(win: Canvas, col: u16, row: u16) bool {
    const cell = win.readCell(col, row).?;
    return std.mem.eql(u8, cell.char.grapheme, view_paint.vertical_thumbs[0]);
}

test "M30 scrollbar every scroll bar hit target matches the painted thumb" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]frame_mod.Geometry{ .{ .cols = 80, .rows = 12 }, .{ .cols = 60, .rows = 7 }, .{ .cols = 100, .rows = 30 }, .{ .cols = 140, .rows = 45 } }) |geometry| {
        var state = try testScrollPresentation(&store, 60, 2, geometry);
        defer state.deinit();
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        const review = state.projection().review.?;
        const panes = review.frame.panes;
        const diff_bottom = review.frame.visual_rows.len - panes.diff_track.height;
        const tree_bottom = review.frame.file_tree.entries.len - panes.sidebar_track.height;
        for ([_][2]usize{ .{ 0, 1 }, .{ 1, 3 }, .{ 1, 2 }, .{ 2, 3 }, .{ 1, 1 } }) |fraction| {
            var shifted = review;
            shifted.frame.navigation.scroll = diff_bottom * fraction[0] / fraction[1];
            shifted.frame.navigation.cursor = shifted.frame.navigation.scroll;
            shifted.frame.file_tree.scroll = tree_bottom * fraction[0] / fraction[1];
            shifted.frame.file_tree.cursor = shifted.frame.file_tree.scroll;
            drawReview(arena.allocator(), win, shifted, theme_dark, 0);
            for ([_]frame_mod.ScrollBar{ .sidebar, .diff_pane }) |bar| {
                const target = frame_mod.scrollTarget(shifted.frame, bar).?;
                const thumb = target.thumb().?;
                if (fraction[0] == 0) try testing.expectEqual(@as(u16, 0), thumb.first);
                if (fraction[0] == fraction[1]) try testing.expectEqual(target.track.height, thumb.first + thumb.len);
                for (0..target.track.height) |index| {
                    const cell: u16 = @intCast(index);
                    const row = target.track.y + cell;
                    try testing.expectEqual(frame_mod.HitTarget{ .scroll_bar = .{ .bar = bar, .cell = cell } }, frame_mod.hitTest(shifted.frame, target.track.x, row).?);
                    try testing.expectEqual(cell >= thumb.first and cell < thumb.first + thumb.len, paintedThumb(win, target.track.x, row));
                }
            }
        }
    }

    for ([_]frame_mod.Geometry{ .{ .cols = 100, .rows = 24 }, .{ .cols = 60, .rows = 70 } }) |geometry| {
        var state = try testScrollSearchPresentation(&store, geometry);
        defer state.deinit();
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        const projection = state.projection();
        const search = projection.review_search.?;
        try testing.expectEqual(geometry.cols >= geometry.rows, search.geometry.landscape);
        const bottom = search.list_total - search.geometry.list_track.height;
        for ([_][2]usize{ .{ 0, 1 }, .{ 1, 3 }, .{ 1, 2 }, .{ 2, 3 }, .{ 1, 1 } }) |fraction| {
            var shifted_search = search;
            shifted_search.list_scroll = bottom * fraction[0] / fraction[1];
            var frame = projection.review.?.frame;
            frame.overlay.?.scroll = shifted_search.list_scroll;
            drawReviewSearch(arena.allocator(), win, shifted_search, theme_dark);
            const target = frame_mod.scrollTarget(frame, .review_search_list).?;
            const thumb = target.thumb().?;
            if (fraction[0] == 0) try testing.expectEqual(@as(u16, 0), thumb.first);
            if (fraction[0] == fraction[1]) try testing.expectEqual(target.track.height, thumb.first + thumb.len);
            for (0..target.track.height) |index| {
                const cell: u16 = @intCast(index);
                const row = target.track.y + cell;
                try testing.expectEqual(frame_mod.HitTarget{ .scroll_bar = .{ .bar = .review_search_list, .cell = cell } }, frame_mod.hitTest(frame, target.track.x, row).?);
                const painted = std.mem.eql(u8, win.readCell(target.track.x, row).?.char.grapheme, "│");
                try testing.expectEqual(cell >= thumb.first and cell < thumb.first + thumb.len, painted);
            }
        }
    }

    var overview_comments: [60]bbr.review.Comment = undefined;
    for (&overview_comments, 0..) |*comment, index| comment.* = .{ .id = 100 + index, .author = "Ada", .body = "review", .scope = .review };
    for ([_]frame_mod.Geometry{ .{ .cols = 80, .rows = 12 }, .{ .cols = 100, .rows = 30 } }) |geometry| {
        var state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .cell_metrics = terminal_cell_metrics }, .{
            .initial = .{ .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1), .session = try testRawSession(m30_hit_diff, &overview_comments) },
            .geometry = geometry,
        });
        defer state.deinit();
        try state.dispatch(.{ .action = .show_comment_overview });
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        const review = state.projection().review.?;
        const diff_track = review.frame.panes.diff_track;
        const bottom = review.frame.overview.listing.entries.len - frame_mod.overviewRects(geometry).entries.height;
        for ([_][2]usize{ .{ 0, 1 }, .{ 1, 3 }, .{ 1, 2 }, .{ 2, 3 }, .{ 1, 1 } }) |fraction| {
            var overview_state = review.frame.overview.state.*;
            overview_state.scroll = bottom * fraction[0] / fraction[1];
            var shifted = review;
            shifted.frame.overview.state = &overview_state;
            drawCommentOverview(arena.allocator(), win, shifted, theme_dark);
            const target = frame_mod.scrollTarget(shifted.frame, .comment_overview_entries).?;
            const thumb = target.thumb().?;
            if (fraction[0] == 0) try testing.expectEqual(@as(u16, 0), thumb.first);
            if (fraction[0] == fraction[1]) try testing.expectEqual(target.track.height, thumb.first + thumb.len);
            for (0..target.track.height) |index| {
                const cell: u16 = @intCast(index);
                const row = target.track.y + cell;
                try testing.expectEqual(frame_mod.HitTarget{ .scroll_bar = .{ .bar = .comment_overview_entries, .cell = cell } }, frame_mod.hitTest(shifted.frame, target.track.x, row).?);
                try testing.expectEqual(cell >= thumb.first and cell < thumb.first + thumb.len, std.mem.eql(u8, win.readCell(target.track.x, row).?.char.grapheme, "│"));
            }
            for (0..diff_track.height) |index| {
                const row: u16 = @intCast(diff_track.y + index);
                try testing.expect(!paintedThumb(win, diff_track.x, row));
                try testing.expect(markOf(win.readCell(review.frame.panes.mark_column.x, row).?.char.grapheme) == null);
            }
        }
    }

    for ([_]frame_mod.Geometry{ .{ .cols = 100, .rows = 12 }, .{ .cols = 90, .rows = 40 } }) |geometry| {
        var state = try testScrollPresentation(&store, 60, 2, geometry);
        defer state.deinit();
        try state.dispatch(.{ .action = .help });
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = geometry.rows, .cols = geometry.cols, .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        const lines = state.projection().help.?.lines.len;
        for ([_]usize{ 0, lines / 3, lines / 2, lines }) |scroll| {
            state.help.?.setScroll(scroll);
            const projection = state.projection();
            drawHelp(arena.allocator(), win, theme_dark, projection.help.?, .{ .remote = true });
            const frame = projection.review.?.frame;
            const target = frame_mod.scrollTarget(frame, .help).?;
            const thumb = target.thumb().?;
            if (scroll == 0) try testing.expectEqual(@as(u16, 0), thumb.first);
            if (scroll == lines) try testing.expectEqual(target.track.height, thumb.first + thumb.len);
            for (0..target.track.height) |index| {
                const cell: u16 = @intCast(index);
                const row = target.track.y + cell;
                try testing.expectEqual(frame_mod.HitTarget{ .scroll_bar = .{ .bar = .help, .cell = cell } }, frame_mod.hitTest(frame, target.track.x, row).?);
                const painted = std.mem.eql(u8, win.readCell(target.track.x, row).?.char.grapheme, "│");
                try testing.expectEqual(cell >= thumb.first and cell < thumb.first + thumb.len, painted);
            }
        }
    }
}

/// Review Search with 60 results over the Session of `testScrollSession`.
fn testScrollSearchPresentation(store: *bbr.review.InMemoryStore, geometry: frame_mod.Geometry) !presentation.Presentation {
    const session = blk: {
        const s = try testScrollSession(30, 2);
        errdefer s.destroy();
        const comments = try s.arena.allocator().alloc(bbr.review.Comment, 60);
        for (comments, 0..) |*comment, index| comment.* = .{ .id = index + 1, .author = "Ada", .body = "note" };
        s.threads = try bbr.review.buildThreads(s.arena.allocator(), comments);
        break :blk s;
    };
    var state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .cell_metrics = terminal_cell_metrics }, .{
        .initial = .{ .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1), .session = session },
        .geometry = geometry,
    });
    errdefer state.deinit();
    try state.dispatch(.{ .action = .open_review_search });
    try state.dispatch(.{ .key = .{ .codepoint = 't', .text = "t" } });
    var scan = state.takeCommand().?;
    while (scan == .build_buffer_disclosure) {
        scan.build_buffer_disclosure.build();
        try state.dispatch(.{ .buffer_disclosure_built = scan.build_buffer_disclosure });
        scan = state.takeCommand().?;
    }
    const completed = presentation.executeBufferSearchScan(testing.allocator, &scan.scan_buffer_search);
    scan.deinit();
    try state.dispatch(.{ .buffer_search_scanned = completed });
    try testing.expectEqual(@as(usize, 60), state.projection().review_search.?.list_total);
    return state;
}

test "M30 scrollbar a Pane whose rows fit paints no thumb and keeps its border" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var state = try testScrollPresentation(&store, 1, 3, .{ .cols = 100, .rows = 30 });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 30, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const review = state.projection().review.?;
    drawReview(arena.allocator(), win, review, theme_dark, 0);
    try testing.expect(frame_mod.scrollState(review.frame, .diff_pane).?.thumb() == null);
    try testing.expect(frame_mod.scrollState(review.frame, .sidebar).?.thumb() == null);
    try expectPaneThumbs(win, review.frame);
    const track = review.frame.panes.diff_track;
    try testing.expectEqualStrings("│", win.readCell(track.x, track.y + track.height - 1).?.char.grapheme);
}

test "M30 scrollbar the DiffPane thumb paints at the top, the middle, the bottom, and past the bottom" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var state = try testScrollPresentation(&store, 1, 80, .{ .cols = 80, .rows = 12 });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const review = state.projection().review.?;
    const track = review.frame.panes.diff_track;
    const total = review.frame.visual_rows.len;
    const bottom = total - track.height;
    var painted: [4]@import("view.zig").Thumb = undefined;
    for ([_]usize{ 0, bottom / 2, bottom, total + 40 }, &painted) |offset, *thumb| {
        var shifted = review;
        shifted.frame.navigation.scroll = offset;
        shifted.frame.navigation.cursor = @min(offset, total - 1);
        drawReview(arena.allocator(), win, shifted, theme_dark, 0);
        try expectPaneThumbs(win, shifted.frame);
        thumb.* = frame_mod.scrollState(shifted.frame, .diff_pane).?.thumb().?;
    }
    try testing.expectEqual(@as(u16, 0), painted[0].first);
    try testing.expect(painted[1].first > 0 and painted[1].first + painted[1].len < track.height);
    try testing.expectEqual(track.height, painted[2].first + painted[2].len);
    try testing.expectEqual(painted[2], painted[3]);
}

test "M30 scrollbar a track of no cells paints nothing and a track of one cell paints one thumb cell" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 2, 3 }) |rows| {
        var state = try testScrollPresentation(&store, 1, 40, .{ .cols = 80, .rows = rows });
        defer state.deinit();
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = rows, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        const review = state.projection().review.?;
        drawReview(arena.allocator(), win, review, theme_dark, 0);
        try testing.expectEqual(rows - 2, review.frame.panes.diff_track.height);
        var thumbs: usize = 0;
        for (0..rows) |row| {
            if (paintedThumb(win, review.frame.panes.diff_track.x, @intCast(row))) thumbs += 1;
        }
        try testing.expectEqual(@as(usize, rows - 2), thumbs);
    }
}

fn markOf(grapheme: []const u8) ?view_mod.ScrollMark {
    for (std.meta.tags(view_mod.ScrollMark)) |mark| if (std.mem.eql(u8, grapheme, view_paint.scrollMarkGlyph(mark))) return mark;
    return null;
}

test "M30 scrollbar a rule row without a mark runs through the mark column into the border" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var state = try testScrollPresentation(&store, 3, 12, .{ .cols = 80, .rows = 12 });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const review = state.projection().review.?;
    const track = review.frame.panes.diff_track;
    const total = review.frame.visual_rows.len;
    var marked_rules: usize = 0;
    var plain_rules: usize = 0;
    const column = review.frame.panes.mark_column;
    for (0..total - track.height + 1) |offset| {
        var shifted = review;
        shifted.frame.navigation.scroll = offset;
        shifted.frame.navigation.cursor = offset;
        win.clear();
        drawReview(arena.allocator(), win, shifted, theme_dark, 0);
        const marks = try scroll_marks.project(arena.allocator(), track.height, total, review.frame.row_marks, &.{});
        try testing.expectEqual(@as(usize, track.height), marks.len);
        for (marks, 0..) |mark, cell| {
            const row: u16 = @intCast(column.y + cell);
            const grapheme = win.readCell(column.x, row).?.char.grapheme;
            try testing.expectEqual(mark, markOf(grapheme));
            const visual = shifted.frame.visual_rows[offset + cell];
            if (mark == null) {
                const beside = win.readCell(column.x - 1, row).?;
                const painted = win.readCell(column.x, row).?;
                try testing.expectEqual(beside.style.bg, painted.style.bg);
            }
            if (visual.kind != .file_header and visual.kind != .section) continue;
            if (mark) |kind| {
                try testing.expectEqualStrings(view_paint.scrollMarkGlyph(kind), grapheme);
                marked_rules += 1;
            } else {
                try testing.expectEqualStrings(win.readCell(column.x - 1, row).?.char.grapheme, grapheme);
                try testing.expectEqual(win.readCell(column.x - 1, row).?.style, win.readCell(column.x, row).?.style);
                const thumb = frame_mod.scrollState(shifted.frame, .diff_pane).?.thumb().?;
                if (cell < thumb.first or cell >= thumb.first + thumb.len) {
                    try testing.expectEqualStrings("┤", win.readCell(track.x, row).?.char.grapheme);
                    plain_rules += 1;
                }
            }
        }
        try expectPaneThumbs(win, shifted.frame);
    }
    try testing.expect(marked_rules > 0);
    try testing.expect(plain_rules > 0);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(testing.allocator);
    const long = "src/a/very/long/directory/path/that/fills/the/file/header/row/to/its/end";
    for (0..3) |file| {
        try raw.print(testing.allocator, "diff --git a/{s}{d}.zig b/{s}{d}.zig\n--- a/{s}{d}.zig\n+++ b/{s}{d}.zig\n@@ -0,0 +1,12 @@\n", .{ long, file, long, file, long, file, long, file });
        for (0..12) |index| try raw.print(testing.allocator, "+line {d}\n", .{index});
    }
    var long_state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .cell_metrics = terminal_cell_metrics }, .{
        .initial = .{ .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1), .session = try testRawSession(raw.items, &.{}) },
        .geometry = .{ .cols = 80, .rows = 12 },
    });
    defer long_state.deinit();
    const long_review = long_state.projection().review.?;
    const long_total = long_review.frame.visual_rows.len;
    const long_marks = try scroll_marks.project(arena.allocator(), track.height, long_total, long_review.frame.row_marks, &.{});
    var text_beside: usize = 0;
    for (0..long_total - track.height + 1) |offset| {
        var shifted = long_review;
        shifted.frame.navigation.scroll = offset;
        shifted.frame.navigation.cursor = offset;
        win.clear();
        drawReview(arena.allocator(), win, shifted, theme_dark, 0);
        for (long_marks, 0..) |mark, cell| {
            if (mark != null) continue;
            const visual = shifted.frame.visual_rows[offset + cell];
            if (visual.kind != .file_header and visual.kind != .section) continue;
            const row: u16 = @intCast(column.y + cell);
            const beside = win.readCell(column.x - 1, row).?;
            const painted = win.readCell(column.x, row).?;
            try testing.expectEqual(beside.style.bg, painted.style.bg);
            if (std.mem.eql(u8, beside.char.grapheme, "─")) {
                try testing.expectEqualStrings("─", painted.char.grapheme);
            } else {
                try testing.expectEqualStrings(" ", painted.char.grapheme);
                text_beside += 1;
            }
        }
    }
    try testing.expect(text_beside > 0);
}

test "M30 scrollbar a mark beside a thumb cell keeps its style and the track keeps the whole thumb" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var state = try testScrollPresentation(&store, 60, 2, .{ .cols = 80, .rows = 12 });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const review = state.projection().review.?;
    drawReview(arena.allocator(), win, review, theme_dark, 0);
    const scroll = frame_mod.scrollState(review.frame, .diff_pane).?;
    const thumb = scroll.thumb().?;
    const column = review.frame.panes.mark_column;
    var checked: usize = 0;
    for (thumb.first..thumb.first + thumb.len) |cell| {
        const row: u16 = @intCast(scroll.track.y + cell);
        try testing.expectEqualStrings("┃", win.readCell(scroll.track.x, row).?.char.grapheme);
        const painted = win.readCell(column.x, row).?;
        if (markOf(painted.char.grapheme)) |mark| {
            try testing.expectEqual(theme_dark.scrollMarkStyle(mark), painted.style);
            checked += 1;
        }
    }
    try testing.expect(checked > 0);
}

test "M30 scrollbar the File Tree scroll bar and a DiffPane whose rows fit paint no Scroll Mark" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][2]usize{ .{ 60, 2 }, .{ 1, 3 } }) |shape| {
        var state = try testScrollPresentation(&store, shape[0], shape[1], .{ .cols = 80, .rows = 12 });
        defer state.deinit();
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        const win = headlessWindow(&screen);
        const review = state.projection().review.?;
        try testing.expect(review.frame.row_marks.len > 0);
        drawReview(arena.allocator(), win, review, theme_dark, 0);
        const sidebar = review.frame.panes.sidebar_track;
        try testing.expect((frame_mod.scrollState(review.frame, .sidebar).?.thumb() != null) == (shape[0] > 1));
        for (0..sidebar.height) |cell| try testing.expectEqual(@as(?view_mod.ScrollMark, null), markOf(win.readCell(sidebar.x, @intCast(sidebar.y + cell)).?.char.grapheme));
        if (shape[0] > 1) continue;
        const diff = review.frame.panes.diff_track;
        for (0..diff.height) |cell| {
            const grapheme = win.readCell(diff.x, @intCast(diff.y + cell)).?.char.grapheme;
            try testing.expect(markOf(grapheme) == null and !std.mem.eql(u8, grapheme, "┃"));
            try testing.expect(markOf(win.readCell(review.frame.panes.mark_column.x, @intCast(diff.y + cell)).?.char.grapheme) == null);
        }
    }
}

test "M30 scrollbar an allocation failure in the mark projection paints the thumb without Scroll Marks" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var state = try testScrollPresentation(&store, 60, 2, .{ .cols = 80, .rows = 12 });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const review = state.projection().review.?;
    var failing = testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = 0 });
    drawReview(failing.allocator(), win, review, theme_dark, 0);
    try testing.expect(failing.has_induced_failure);
    const track = review.frame.panes.diff_track;
    const thumb = frame_mod.scrollState(review.frame, .diff_pane).?.thumb().?;
    for (0..track.height) |cell| {
        const grapheme = win.readCell(track.x, @intCast(track.y + cell)).?.char.grapheme;
        try testing.expectEqual(cell >= thumb.first and cell < thumb.first + thumb.len, std.mem.eql(u8, grapheme, "┃"));
        try testing.expectEqual(@as(?view_mod.ScrollMark, null), markOf(grapheme));
        try testing.expect(markOf(win.readCell(review.frame.panes.mark_column.x, @intCast(track.y + cell)).?.char.grapheme) == null);
    }
}

test "M30 scrollbar a Theme preview paints the Scroll Marks in the previewed Theme" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var state = try testScrollPresentation(&store, 60, 2, .{ .cols = 80, .rows = 12 });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(arena.allocator(), .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const themes = @import("theme.zig");
    try state.dispatch(.{ .action = .open_theme_overlay });
    try state.dispatch(.{ .key = .{ .codepoint = keymap.special.down } });
    try state.dispatch(.{ .key = .{ .codepoint = keymap.special.down } });
    const projection = state.projection();
    try testing.expectEqual(ThemeId.light, projection.theme);
    drawReview(arena.allocator(), win, projection.review.?, themes.value(projection.theme), 0);
    const column = projection.review.?.frame.panes.mark_column;
    var checked: usize = 0;
    for (0..column.height) |cell| {
        const painted = win.readCell(column.x, @intCast(column.y + cell)).?;
        const mark = markOf(painted.char.grapheme) orelse continue;
        try testing.expectEqual(themes.light.scrollMarkStyle(mark), painted.style);
        checked += 1;
    }
    try testing.expect(checked > 0);
}

/// A Presentation over `raw` with `comments` and `drafts` on Pull Request 1.
fn testHitPresentation(store: *bbr.review.InMemoryStore, raw: []const u8, comments: []const bbr.review.Comment, drafts: []const bbr.review.Draft) !presentation.Presentation {
    const key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1);
    for (drafts) |draft| try store.store().put(key.identity().remote, draft);
    return presentation.Presentation.init(testing.allocator, .{ .reviews = store.store(), .cell_metrics = terminal_cell_metrics }, .{
        .initial = .{ .key = key, .session = try testRawSession(raw, comments) },
        .geometry = .{ .cols = 80, .rows = 12 },
    });
}

/// Runs the disclosure builds and the Buffer Search scans that `state` asks for.
fn settleBufferSearch(state: *presentation.Presentation) !void {
    while (state.takeCommand()) |taken| {
        var command = taken;
        switch (command) {
            .build_buffer_disclosure => |build| {
                build.build();
                try state.dispatch(.{ .buffer_disclosure_built = build });
            },
            .scan_buffer_search => |*scan| {
                const completed = presentation.executeBufferSearchScan(testing.allocator, scan);
                command.deinit();
                try state.dispatch(.{ .buffer_search_scanned = completed });
            },
            else => {
                command.deinit();
                return error.UnexpectedCommand;
            },
        }
    }
}

fn typeBufferSearch(state: *presentation.Presentation, text: []const u8) !void {
    try state.dispatch(.{ .key = .{ .codepoint = text[0], .text = text } });
    try settleBufferSearch(state);
}

fn expectHitMarks(a: std.mem.Allocator, win: Canvas, review: ReviewProjection) !usize {
    const frame = review.frame;
    win.clear();
    drawReview(a, win, review, theme_dark, 0);
    const column = frame.panes.mark_column;
    const total = frame.visual_rows.len;
    try testing.expect(total > column.height);
    const row_cells = try scroll_marks.project(a, column.height, total, frame.row_marks, &.{});
    var hits: usize = 0;
    for (0..column.height) |cell| {
        var hit = false;
        if (frame.buffer_search_ranges) for (frame.search_ranges) |range| {
            hit = hit or (range.visual_row < total and view_mod.trackCell(column.height, total, range.visual_row) == cell);
        };
        const painted = markOf(win.readCell(column.x, @intCast(column.y + cell)).?.char.grapheme);
        try testing.expectEqual(if (hit) .buffer_search_hit else row_cells[cell], painted);
        hits += @intFromBool(hit);
    }
    return hits;
}

const m30_hit_diff = blk: {
    var raw: []const u8 = "diff --git a/h.txt b/h.txt\n--- a/h.txt\n+++ b/h.txt\n@@ -0,0 +1,40 @@\n";
    for (1..41) |line| raw = raw ++ std.fmt.comptimePrint("+line {d}\n", .{line});
    break :blk raw ++ "diff --git a/n.txt b/n.txt\n--- a/n.txt\n+++ b/n.txt\n@@ -1 +1 @@\n-old\n+a needle\n";
};

test "M30 scrollbar the mark column paints each Scroll Mark kind and the track only the border and the thumb" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Ada", .body = "open Thread", .anchor = .{ .path = "h.txt", .to = 5 } },
        .{ .id = 2, .author = "Bea", .body = "resolved Thread", .resolved = true, .anchor = .{ .path = "h.txt", .to = 20 } },
    };
    const drafts = [_]bbr.review.Draft{.{ .local_id = 1, .kind = .comment, .scope = .{ .@"inline" = .{ .path = "h.txt", .to = 30 } }, .body = "a Draft" }};
    var state = try testHitPresentation(&store, m30_hit_diff, &comments, &drafts);
    defer state.deinit();
    try state.dispatch(.{ .action = .open_buffer_search });
    try typeBufferSearch(&state, "needle");
    var review = state.projection().review.?;
    review.frame.navigation.scroll = 10;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    drawReview(a, win, review, theme_dark, 0);
    const frame = review.frame;
    const column = frame.panes.mark_column;
    const scroll = frame_mod.scrollState(frame, .diff_pane).?;
    const thumb = scroll.thumb().?;
    const marks = try scroll_marks.project(a, column.height, scroll.total, frame.row_marks, frame.search_ranges);
    var seen = std.EnumSet(view_mod.ScrollMark).initEmpty();
    for (marks, 0..) |mark, cell| {
        const row: u16 = @intCast(column.y + cell);
        const painted = win.readCell(column.x, row).?;
        if (mark) |kind| {
            seen.insert(kind);
            try testing.expectEqualStrings(view_paint.scrollMarkGlyph(kind), painted.char.grapheme);
            try testing.expectEqual(theme_dark.scrollMarkStyle(kind), painted.style);
        } else try testing.expect(markOf(painted.char.grapheme) == null);
        try testing.expectEqualStrings(if (cell >= thumb.first and cell < thumb.first + thumb.len) "┃" else "│", win.readCell(scroll.track.x, row).?.char.grapheme);
    }
    try testing.expectEqual(std.EnumSet(view_mod.ScrollMark).initFull(), seen);
}

test "M30 scrollbar a Buffer Search hit in a source Line and in a ReviewBody outranks the row marks of its cell" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const comments = [_]bbr.review.Comment{.{ .id = 1, .author = "Ada", .body = "a needle in a Thread", .anchor = .{ .path = "h.txt", .to = 5 } }};
    const drafts = [_]bbr.review.Draft{.{ .local_id = 1, .kind = .comment, .scope = .{ .@"inline" = .{ .path = "h.txt", .to = 30 } }, .body = "a needle in a Draft" }};
    var state = try testHitPresentation(&store, m30_hit_diff, &comments, &drafts);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    try testing.expectEqual(@as(usize, 0), try expectHitMarks(a, win, state.projection().review.?));
    try state.dispatch(.{ .action = .open_buffer_search });
    try typeBufferSearch(&state, "needle");
    const review = state.projection().review.?;
    const frame = review.frame;
    try testing.expectEqual(@as(usize, 3), state.projection().buffer_search.?.total);
    try testing.expectEqual(@as(usize, 3), try expectHitMarks(a, win, review));
    const track = frame.panes.diff_track;
    const row_cells = try scroll_marks.project(a, track.height, frame.visual_rows.len, frame.row_marks, &.{});
    var found = std.EnumSet(buffer_mod.RowKind).initEmpty();
    for (frame.search_ranges) |range| {
        const kind = std.meta.activeTag(frame.buffer.rows[frame.visual_rows[range.visual_row].buffer_index]);
        found.insert(kind);
        const outranked: ?view_mod.ScrollMark = switch (kind) {
            .comment => .unresolved_thread,
            .draft => .draft,
            else => null,
        };
        if (outranked) |mark| try testing.expectEqual(@as(?view_mod.ScrollMark, mark), row_cells[view_mod.trackCell(track.height, frame.visual_rows.len, range.visual_row)]);
    }
    try testing.expect(found.contains(.line) and found.contains(.comment) and found.contains(.draft));
}

test "M30 scrollbar a query edit changes the hit marks and clearing the query keeps the row marks" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const comments = [_]bbr.review.Comment{.{ .id = 1, .author = "Ada", .body = "a Thread", .anchor = .{ .path = "h.txt", .to = 5 } }};
    var state = try testHitPresentation(&store, m30_hit_diff, &comments, &.{});
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    try state.dispatch(.{ .action = .open_buffer_search });
    try typeBufferSearch(&state, "line 1");
    const broad = state.projection().review.?.frame.search_ranges;
    const broad_cells = try expectHitMarks(a, win, state.projection().review.?);
    try typeBufferSearch(&state, "5");
    try testing.expectEqualStrings("line 15", state.projection().buffer_search.?.query);
    const narrow = state.projection().review.?.frame.search_ranges;
    try testing.expectEqual(@as(usize, 1), narrow.len);
    try testing.expect(broad.len > narrow.len);
    try testing.expect(broad_cells > try expectHitMarks(a, win, state.projection().review.?));
    for ("line 15") |_| {
        try state.dispatch(.{ .key = .{ .codepoint = keymap.special.backspace } });
        try settleBufferSearch(&state);
    }
    const cleared = state.projection();
    try testing.expectEqualStrings("", cleared.buffer_search.?.query);
    try testing.expectEqual(@as(usize, 0), try expectHitMarks(a, win, cleared.review.?));
    const column = cleared.review.?.frame.panes.mark_column;
    var row_marked: usize = 0;
    for (0..column.height) |cell| row_marked += @intFromBool(markOf(win.readCell(column.x, @intCast(column.y + cell)).?.char.grapheme) != null);
    try testing.expect(row_marked > 0);
}

test "M30 scrollbar a Search Occurrence inside a closed Fold gives no mark" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const raw = "diff --git a/f.txt b/f.txt\n--- a/f.txt\n+++ b/f.txt\n@@ -1,25 +1,25 @@\n-a\n+A\n" ++
        " c1\n c2\n c3\n c4\n c5 needle\n c6\n c7\n c8\n c9\n c10\n-m\n+M\n" ++
        " d1\n d2\n d3\n d4\n d5 needle\n d6\n d7\n d8\n d9\n d10\n-b\n+B\n";
    var state = try testHitPresentation(&store, raw, &.{}, &.{});
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    try state.dispatch(.{ .action = .open_buffer_search });
    try typeBufferSearch(&state, "needle");
    const review = state.projection().review.?;
    try testing.expectEqual(@as(usize, 2), state.projection().buffer_search.?.total);
    var closed_folds: usize = 0;
    for (review.frame.visual_rows) |visual| {
        const row = review.frame.buffer.rows[visual.buffer_index];
        closed_folds += @intFromBool(row == .disclosure and row.disclosure.kind == .fold and !row.disclosure.expanded);
    }
    try testing.expectEqual(@as(usize, 1), closed_folds);
    try testing.expectEqual(@as(usize, 1), review.frame.search_ranges.len);
    try testing.expectEqual(@as(usize, 1), try expectHitMarks(a, win, review));
}

test "M30 scrollbar Review Search highlights in the DiffPane give no mark" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    var state = try testScrollSearchPresentation(&store, .{ .cols = 80, .rows = 12 });
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var screen = try vaxis.Screen.init(a, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    const win = headlessWindow(&screen);
    const review = state.projection().review.?;
    try testing.expect(!review.frame.buffer_search_ranges);
    try testing.expect(review.frame.search_ranges.len > 0);
    try testing.expectEqual(@as(usize, 0), try expectHitMarks(a, win, review));
}
