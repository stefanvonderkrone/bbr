const std = @import("std");
const cell_metrics = @import("cell_metrics.zig");
const CellMetrics = cell_metrics.CellMetrics;

pub fn next(metrics: CellMetrics, text: []const u8, column: usize) cell_metrics.Measurement {
    if (text.len > 0 and text[0] == '\t') return .{ .byte_len = 1, .cell_width = 4 - column % 4 };
    return metrics.next(text);
}

pub fn width(metrics: CellMetrics, text: []const u8, column: usize) usize {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return metrics.width(text);
    var offset: usize = 0;
    var cells: usize = 0;
    while (offset < text.len) {
        const measured = next(metrics, text[offset..], column + cells);
        offset += measured.byte_len;
        cells += measured.cell_width;
    }
    return cells;
}

/// Keep the logical column across syntax runs and wrapped rows.
/// Only display text changes. Source ranges keep their original byte offsets.
pub fn expand(allocator: std.mem.Allocator, metrics: CellMetrics, text: []const u8, column: *usize) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) {
        column.* += metrics.width(text);
        return text;
    }
    var display: std.ArrayList(u8) = .empty;
    errdefer display.deinit(allocator);
    var offset: usize = 0;
    while (offset < text.len) {
        const measured = next(metrics, text[offset..], column.*);
        const grapheme = text[offset .. offset + measured.byte_len];
        try display.appendSlice(allocator, if (text[offset] == '\t') "    "[0..measured.cell_width] else grapheme);
        offset += measured.byte_len;
        column.* += measured.cell_width;
    }
    return display.toOwnedSlice(allocator);
}
