//! The vaxis cell measurement that the terminal paints with. The app and the
//! benchmarks share this one adapter, so a benchmark measures the same
//! grapheme work as a Buffer rebuild.

const std = @import("std");
const vaxis = @import("vaxis");
const cell_metrics = @import("cell_metrics.zig");
const terminal_text = @import("terminal_text.zig");

pub const metrics: cell_metrics.CellMetrics = .{ .ptr = &context, .vtable = &vtable };
const context: u8 = 0;
const vtable: cell_metrics.CellMetrics.VTable = .{ .next = nextGrapheme, .width = widthText };

fn nextGrapheme(_: *const anyopaque, text: []const u8) cell_metrics.Measurement {
    const hidden = terminal_text.hiddenLen(text);
    if (hidden > 0) return .{ .byte_len = hidden, .cell_width = 0, .hidden = true };
    // Buffer wrap calls this once per grapheme. Inlining the iterator keeps
    // its cost at the level before the Hidden Run check.
    var iterator = @call(.always_inline, vaxis.unicode.graphemeIterator, .{text});
    const grapheme = @call(.always_inline, vaxis.unicode.GraphemeIterator.next, .{&iterator}) orelse return .{ .byte_len = 1, .cell_width = 1 };
    return .{ .byte_len = grapheme.len, .cell_width = vaxis.gwidth.gwidth(grapheme.bytes(text), .unicode) };
}

fn widthText(_: *const anyopaque, text: []const u8) usize {
    return terminal_text.width(text);
}

test "vaxis measures each printable ASCII byte before ASCII or the end as one grapheme of one cell" {
    try std.testing.expect(metrics.ascii_is_narrow);
    for (0x20..0x7f) |first| {
        const alone = [_]u8{@intCast(first)};
        try std.testing.expectEqual(cell_metrics.Measurement{ .byte_len = 1, .cell_width = 1 }, nextGrapheme(&context, &alone));
        for (0..0x80) |second| {
            const pair = [_]u8{ @intCast(first), @intCast(second) };
            try std.testing.expectEqual(cell_metrics.Measurement{ .byte_len = 1, .cell_width = 1 }, nextGrapheme(&context, &pair));
        }
    }
}

test "a Hidden Run is one measurement of no cells" {
    try std.testing.expectEqual(cell_metrics.Measurement{ .byte_len = 4, .cell_width = 0, .hidden = true }, nextGrapheme(&context, "\x1b[2Jafter"));
    try std.testing.expectEqual(cell_metrics.Measurement{ .byte_len = 3, .cell_width = 0, .hidden = true }, nextGrapheme(&context, "\xe2\x80\xaeevil"));
    try std.testing.expectEqual(@as(usize, 11), metrics.width("BIDI\xe2\x80\xaeevil\xe2\x80\xacend"));
}
