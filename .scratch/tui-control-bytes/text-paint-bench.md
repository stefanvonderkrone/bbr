# Text paint benchmark

A throwaway benchmark that compares text paint on `main` (`vaxis.Window.print`) with `Canvas.print` on this branch. It paints 1000 rows of 160 columns, each row as three Segments.

To run it, copy `text_paint.zig` and the matching `text_paint_impl.zig` into `src/benchmark/`. Insert the block before the `cell_width` block in `src/benchmark/main.zig`. On this branch, also add `pub const terminal_text = @import("terminal_text.zig");` to `src/tui/benchmark.zig`. Then run `zig build` and `zig-out/bin/bbr-bench text_paint_ascii_1000_rows`.

## text_paint.zig

```zig
const std = @import("std");
const vaxis = @import("vaxis");
const paint = @import("text_paint_impl.zig").paint;

pub const Context = struct {
    screen: vaxis.Screen,
    lines: []const []const u8,

    pub fn init(allocator: std.mem.Allocator, lines: []const []const u8) !Context {
        return .{ .screen = try vaxis.Screen.init(allocator, .{ .rows = 1_000, .cols = 160, .x_pixel = 0, .y_pixel = 0 }), .lines = lines };
    }
};

pub fn run(_: std.mem.Allocator, context: *Context) !u64 {
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = context.screen.width, .height = context.screen.height, .screen = &context.screen };
    var total: u64 = 0;
    for (0..win.height) |row| {
        const line = context.lines[row % context.lines.len];
        // Three Segments per row, like a syntax-split diff Line.
        const third = line.len / 3;
        var cut1 = third;
        while (cut1 < line.len and (line[cut1] & 0xc0) == 0x80) cut1 += 1;
        var cut2 = @max(cut1, 2 * third);
        while (cut2 < line.len and (line[cut2] & 0xc0) == 0x80) cut2 += 1;
        const segments = [_]vaxis.Segment{ .{ .text = line[0..cut1] }, .{ .text = line[cut1..cut2] }, .{ .text = line[cut2..] } };
        total += paint(win, &segments, @intCast(row));
    }
    return total;
}

pub fn checksum(output: u64) u64 {
    return output;
}
```

## text_paint_impl.zig on main

```zig
const vaxis = @import("vaxis");
pub fn paint(win: vaxis.Window, segments: []const vaxis.Segment, row: u16) u64 {
    return win.print(segments, .{ .row_offset = row, .wrap = .none }).col;
}
```

## text_paint_impl.zig on this branch

```zig
const vaxis = @import("vaxis");
const Canvas = @import("benchmark_tui").terminal_text.Canvas;
pub fn paint(win: vaxis.Window, segments: []const vaxis.Segment, row: u16) u64 {
    return Canvas.init(win).print(segments, .{ .row_offset = row }).col;
}
```

## Block for src/benchmark/main.zig

```zig
    {
        const text_paint = @import("text_paint.zig");
        const sets = [_]struct { name: []const u8, lines: []const []const u8 }{
            .{ .name = "text_paint_ascii_1000_rows", .lines = &ascii_source_texts },
            .{ .name = "text_paint_unicode_1000_rows", .lines = &unicode_source_texts },
            .{ .name = "text_paint_quotes_1000_rows", .lines = &.{ "    // \u{201C}quoted\u{201D} text \u{2014} with dashes \u{2026} and \u{2018}single\u{2019} quotes, caf\u{e9} na\u{ef}ve", "\u{00A9} 2026 \u{2022} r\u{e9}sum\u{e9} \u{2013} \u{201E}German\u{201C} \u{00AB}French\u{00BB} \u{2192} arrow" } },
        };
        for (sets) |set| if (selected == null or std.mem.eql(u8, selected.?, set.name)) {
            matched = true;
            var context = try text_paint.Context.init(init.gpa, set.lines);
            defer context.screen.deinit(init.gpa);
            try harness.run(writer, init.io, init.gpa, calibrations, set.name, .instruction_throughput, 1_000, &context, text_paint.run, text_paint.checksum);
        };
    }
```
