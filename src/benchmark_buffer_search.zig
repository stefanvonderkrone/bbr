const std = @import("std");
const presentation = @import("tui/presentation.zig");
const render = @import("tui/render.zig");
const vaxis = @import("vaxis");

pub const buffer_search_benchmark = true;

var screen: vaxis.Screen = undefined;

fn paint(allocator: std.mem.Allocator, review: presentation.ReviewProjection) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const window: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = &screen,
    };
    render.drawReview(arena.allocator(), .init(window), review, @import("tui/theme.zig").dark, 0);
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const lines = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 128;
    const mode: presentation.BufferSearchBenchmarkMode = if (args.next()) |arg| blk: {
        if (std.mem.eql(u8, arg, "--initial-session")) break :blk .initial_session;
        if (std.mem.eql(u8, arg, "--final-evidence")) break :blk .final_evidence;
        return error.InvalidFixtureSize;
    } else .all;
    if (lines == 0 or lines > 4096 or args.next() != null) return error.InvalidFixtureSize;
    screen = try vaxis.Screen.init(init.gpa, .{ .rows = 30, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(init.gpa);
    try presentation.benchmarkBufferSearch(init.gpa, init.io, lines, paint, mode);
}
