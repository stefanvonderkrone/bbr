//! Prints the roles that bbr gives each File, so a run can compare them with Neovim.
//! `zig build capture-dump -- <file>...` prints `file<TAB><path><TAB><grammar>` for each File,
//! then one `<line><TAB><start><TAB><end><TAB><role>` row for each Span.
//! `zig build capture-dump -- --roles` reads one Capture name for each stdin line and prints its role.
//! The bbr binary does not contain this tool.

const std = @import("std");
const bbr = @import("bbr");
const grammar_match = @import("grammar_match.zig");
const TreeSitterHighlighter = @import("tree_sitter_highlighter.zig").TreeSitterHighlighter;

pub fn main(init: std.process.Init) !void {
    bbr.stdout.write(init.io, run, .{init}) catch |err| switch (err) {
        error.StdoutClosed => {},
        else => return err,
    };
}

fn run(writer: *std.Io.Writer, init: std.process.Init) !void {
    var arguments = init.minimal.args.iterate();
    _ = arguments.next();
    const first = arguments.next() orelse return error.MissingFile;
    if (std.mem.eql(u8, first, "--roles")) {
        if (arguments.next() != null) return error.TooManyArguments;
        var buffer: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().reader(init.io, &buffer);
        while (try stdin.interface.takeDelimiter('\n')) |name| {
            try writer.print("{s}\t{s}\n", .{ name, @tagName(bbr.highlight.Capture.init(0, name).role) });
        }
        return writer.flush();
    }
    var highlighter = TreeSitterHighlighter.init(init.gpa, init.io, null, .{});
    defer highlighter.deinit();
    var path: ?[]const u8 = first;
    while (path) |file| : (path = arguments.next()) {
        const content = try std.Io.Dir.cwd().readFileAlloc(init.io, file, init.gpa, .limited(16 * 1024 * 1024 + 1));
        defer init.gpa.free(content);
        const grammar = grammar_match.selectBuiltIn(file, content);
        try writer.print("file\t{s}\t{s}\n", .{ file, if (grammar) |selected| @tagName(selected) else "none" });
        const result = try highlighter.highlighter().highlight(init.gpa, file, content);
        defer init.gpa.free(result.spans);
        for (result.spans) |span| {
            try writer.print("{d}\t{d}\t{d}\t{s}\n", .{ span.line, span.start, span.end, @tagName(span.capture.role) });
        }
    }
    try writer.flush();
}
