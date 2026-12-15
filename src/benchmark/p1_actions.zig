const std = @import("std");
const bbr = @import("bbr");
const tui = @import("benchmark_tui");

pub const line_size = @sizeOf(bbr.diff.Line);
pub const span_size = @sizeOf(bbr.highlight.Span);
pub const row_size = @sizeOf(tui.buffer.Row);
pub const visual_row_size = @sizeOf(tui.frame.VisualRow);

pub const ReviewBodiesContext = struct {
    body: []const u8,
    count: usize,
};

pub fn reviewBodies(allocator: std.mem.Allocator, context: *const ReviewBodiesContext) !u64 {
    var hash = std.hash.Wyhash.init(0);
    for (0..context.count) |_| {
        const body = try tui.review_body.ReviewBody.parse(allocator, try tui.terminal_text.sanitize(allocator, context.body));
        hash.update(std.mem.asBytes(&body.blocks.len));
        for (body.blocks) |block| hash.update(std.mem.asBytes(&block.source));
    }
    return hash.final();
}

pub fn scalarChecksum(value: u64) u64 {
    return value;
}

pub const SearchContext = struct {
    query: []const u8,
    candidate: []const u8,
};

pub fn fuzzySearch(allocator: std.mem.Allocator, context: *const SearchContext) !u64 {
    var query = try tui.search.Query.init(allocator, context.query);
    defer query.deinit(allocator);
    const candidates = [_]tui.search.Candidate{.{
        .text = context.candidate,
        .location = .{ .review_body = .{ .owner = .{ .comment = 1 }, .logical_line = 1 } },
    }};
    var batch = try tui.search.scan(allocator, query, &candidates, .fuzzy);
    defer batch.deinit(allocator);
    var hash = std.hash.Wyhash.init(0);
    for (batch.occurrences) |occurrence| {
        hash.update(std.mem.asBytes(&occurrence.score));
        hash.update(std.mem.asBytes(&occurrence.calculation));
        hash.update(std.mem.sliceAsBytes(occurrence.ranges));
    }
    return hash.final();
}

pub const WholeFileContext = struct {
    diff: bbr.diff.Diff,
    blobs: []const bbr.diff.FileBlob,
};

pub fn wholeFile(allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, context: *const WholeFileContext) !tui.buffer.Buffer {
    return tui.buffer.buildWithComments(allocator, context.diff, .unified, &.{}, .{
        .whole_file = true,
        .blobs = context.blobs,
        .scratch_allocator = scratch_allocator,
        .cell_metrics = tui.terminal_cell_metrics,
    });
}

pub fn bufferChecksum(buffer: tui.buffer.Buffer) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (buffer.rows) |row| {
        hash.update(&.{@intFromEnum(row)});
        switch (row) {
            .line => |line| hash.update(line.line.text),
            else => {},
        }
    }
    return hash.final();
}

pub const VisualRowsContext = struct {
    rows: []const tui.buffer.Row,
    layout: tui.buffer.Layout = .unified,
    width: usize = 120,
};

pub fn visualRows(allocator: std.mem.Allocator, context: *const VisualRowsContext) ![]const tui.frame.VisualRow {
    return tui.frame.buildVisualRowsWithOptions(allocator, context.rows, tui.terminal_cell_metrics, .{
        .layout = context.layout,
        .width = context.width,
    });
}

/// Source Lines of review-sized text in `count` rows: `.line` rows for
/// Unified and `.line_pair` rows for SideBySide.
pub fn sourceRows(allocator: std.mem.Allocator, texts: []const []const u8, count: usize, layout: tui.buffer.Layout) ![]const tui.buffer.Row {
    const lines = try allocator.alloc(bbr.diff.Line, count);
    const rows = try allocator.alloc(tui.buffer.Row, count);
    for (lines, rows, 0..) |*line, *row, index| {
        const number: u32 = @intCast(index + 1);
        line.* = .{ .old_no = number, .new_no = number, .kind = .context, .text = texts[index % texts.len] };
        const line_row: tui.buffer.LineRow = .{ .line = line, .decoration = .{ .runs = &.{} } };
        row.* = switch (layout) {
            .unified => .{ .line = line_row },
            .side_by_side => .{ .line_pair = .{ .left = line_row, .right = line_row } },
        };
    }
    return rows;
}

pub fn visualRowsChecksum(rows: []const tui.frame.VisualRow) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (rows) |row| {
        hash.update(&.{@intFromEnum(row.kind)});
        hash.update(std.mem.asBytes(&row.buffer_index));
        hash.update(std.mem.asBytes(&row.source_start));
        hash.update(std.mem.asBytes(&row.source_end));
    }
    return hash.final();
}

pub const FileTreeContext = struct {
    diff: bbr.diff.Diff,
    tallies: []const tui.buffer.FileTally,
    reads: []const tui.file_tree.FileReadEntry,
};

pub fn fileTree(allocator: std.mem.Allocator, context: *const FileTreeContext) !tui.file_tree.Projection {
    return tui.file_tree.build(
        allocator,
        context.diff,
        context.tallies,
        context.reads,
        &.{},
        null,
        40,
        50,
        null,
        0,
        tui.terminal_cell_metrics,
        false,
    );
}

pub fn fileTreeChecksum(projection: tui.file_tree.Projection) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (projection.entries) |entry| {
        hash.update(entry.label);
        hash.update(std.mem.asBytes(&entry.comments));
        hash.update(std.mem.asBytes(&entry.drafts));
    }
    return hash.final();
}
