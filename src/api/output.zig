//! Output helpers for `bbr api`: human lines by default, JSON with `--json`.
//! Human output goes to stdout (scriptable); errors go to stderr via
//! `std.debug.print` at call sites. stdout writes go through `bbr.stdout`.

const std = @import("std");
const bbr = @import("bbr");

/// Format a one-line field, such as a title, a branch name, or a path, for
/// `{f}`. It deletes what `bbr.terminal_text.Text` deletes, and LF too.
pub fn line(text: []const u8) std.fmt.Alt([]const u8, bbr.terminal_text.writeLine) {
    return .{ .data = text };
}

/// Format a block, such as a Comment body or a PullRequest description, for
/// `{f}`. It keeps LF and deletes what `bbr.terminal_text.Text`
/// deletes.
pub fn block(text: []const u8) std.fmt.Alt([]const u8, bbr.terminal_text.writeBlock) {
    return .{ .data = text };
}

/// Format the nonempty lines of a block joined with one space, for `{f}`.
pub fn joinLines(text: []const u8) std.fmt.Alt([]const u8, bbr.terminal_text.writeJoinedLines) {
    return .{ .data = text };
}

/// Format the first line of a block, for `{f}`. It filters the text as a
/// block before it stops at the first LF, so a sequence that crosses the line
/// break goes whole.
pub fn firstLine(text: []const u8) std.fmt.Alt([]const u8, bbr.terminal_text.writeFirstLine) {
    return .{ .data = text };
}

/// Print each line of a block after `prefix`. It filters the whole block
/// first, so a sequence that crosses a line break goes whole. Trailing line
/// breaks go, and an empty block prints nothing.
pub fn printIndented(init: std.process.Init, prefix: []const u8, text: []const u8) !void {
    const filtered = try std.fmt.allocPrint(init.gpa, "{f}", .{block(text)});
    defer init.gpa.free(filtered);
    const body = std.mem.trimEnd(u8, filtered, "\n");
    if (body.len == 0) return;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |part| try printLine(init, "{s}{s}", .{ prefix, part });
}

/// Print a value as JSON to stdout. `init.io` drives the writer.
pub fn printJson(init: std.process.Init, value: anytype) !void {
    try printJsonFile(init, value, "", null);
}

/// Write optional raw file output before printing the JSON result to stdout.
pub fn printJsonFile(init: std.process.Init, value: anytype, raw: []const u8, out_path: ?[]const u8) !void {
    try bbr.stdout.write(init.io, writeJsonFile, .{ init.io, init.gpa, value, raw, out_path });
}

fn writeJsonFile(writer: *std.Io.Writer, io: std.Io, gpa: std.mem.Allocator, value: anytype, raw: []const u8, out_path: ?[]const u8) !void {
    const body = try std.json.Stringify.valueAlloc(gpa, value, .{
        .emit_null_optional_fields = false,
    });
    defer gpa.free(body);
    if (out_path) |path| try writeFile(io, raw, path);
    try writer.writeAll(body);
    try writer.writeAll("\n");
}

/// Print one line of text to stdout.
pub fn printLine(init: std.process.Init, comptime fmt: []const u8, args: anytype) !void {
    try bbr.stdout.print(init.io, fmt ++ "\n", args);
}

/// Print one `bbr api VERB: warning:` line to stderr. A warning does not stop the command.
pub fn printWarning(io: std.Io, verb: []const u8, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buf);
    try stderr.interface.print("bbr api {s}: warning: ", .{verb});
    try stderr.interface.print(fmt ++ "\n", args);
    try stderr.interface.flush();
}

/// Write raw bytes (diff/blob/patch) to the optional file, then print them to stdout.
/// The file comes first, so a reader that closes stdout early cannot stop the file.
pub fn printRaw(
    init: std.process.Init,
    raw: []const u8,
    out_path: ?[]const u8,
) !void {
    if (out_path) |path| try writeFile(init.io, raw, path);
    try bbr.stdout.writeAll(init.io, raw);
}

/// Write raw bytes to a file without writing to stdout.
pub fn writeFile(io: std.Io, raw: []const u8, path: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = raw });
}

/// Read up to 1 MiB for text-file options. Caller frees.
pub fn readFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
) ![]u8 {
    // The reader fails when it reaches the limit. One extra byte permits an
    // exact 1 MiB file and still rejects every larger file.
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024 * 1024 + 1));
}

test "JSON file output keeps binary bytes out of stdout and truncates empty files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/blob", .{tmp.sub_path});
    defer a.free(path);

    for ([_][]const u8{ "\x00\xff\nraw", "" }) |raw| {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try writeJsonFile(&writer, io, a, .{ .size = raw.len }, raw, path);
        const expected = try std.fmt.allocPrint(a, "{{\"size\":{d}}}\n", .{raw.len});
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, writer.buffered());
        const saved = try tmp.dir.readFileAlloc(io, "blob", a, .limited(1024));
        defer a.free(saved);
        try std.testing.expectEqualSlices(u8, raw, saved);
    }
}

test "JSON file creation failure emits no success result" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/missing/blob", .{tmp.sub_path});
    defer a.free(path);
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.testing.expectError(error.FileNotFound, writeJsonFile(&writer, std.testing.io, a, .{ .size = @as(usize, 3) }, "raw", path));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
}

test "terminal text: firstLine stops at the first LF after it filters the whole text" {
    for ([_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "", .expected = "" },
        .{ .text = "one line", .expected = "one line" },
        .{ .text = "first\r\nsecond", .expected = "first" },
        .{ .text = "first\rsecond", .expected = "firstsecond" },
        .{ .text = "\rfirst", .expected = "first" },
        .{ .text = "\nfirst", .expected = "" },
        .{ .text = "a\x1b]title\nhidden\x07b\nsecond", .expected = "ab" },
    }) |case| {
        var buf: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try writer.print("{f}", .{firstLine(case.text)});
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "terminal text: text formatter deletes control sequences and control bytes by shape" {
    for ([_]struct { text: []const u8, line: []const u8, block: []const u8 }{
        .{ .text = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b", .line = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b", .block = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b" },
        .{ .text = "a\tb", .line = "a\tb", .block = "a\tb" },
        .{ .text = "a\x1b[2Jb\x1b[?25;1 qc", .line = "abc", .block = "abc" },
        .{ .text = "a\x1b]52;c;SGVsbG8=\x07b\x1b]8;;u\x1b\\c\x1b]x\u{9c}d", .line = "abcd", .block = "abcd" },
        .{ .text = "a\x1bPq\x07x\x1b\\b\x1bXs\u{9c}c\x1b^p\x1b\\d\x1b_a\x1b\\e", .line = "abcde", .block = "abcde" },
        .{ .text = "a\u{9d}52;c\x07b\u{90}p\u{9c}c\u{98}s\x1b\\d\u{9e}p\x07e\u{9f}a\x07f", .line = "abcdpeaf", .block = "abcdpeaf" },
        .{ .text = "a\u{9b}2Jb\u{9b}?25lc", .line = "abc", .block = "abc" },
        .{ .text = "\u{90}a\x1b]b\x07\\c\u{9d}x\x1b]y\x07z", .line = "a\\cxz", .block = "a\\cxz" },
        .{ .text = "a\x1b]title\nb", .line = "a]titleb", .block = "a]title\nb" },
        .{ .text = "a\x1bPno end\u{9d}x\x1b[\u{e9}", .line = "aPno endx[\u{e9}", .block = "aPno endx[\u{e9}" },
        .{ .text = "\x00\x07\x08\x0b\x0c\x7f\u{80}\u{85}x\x1b", .line = "x", .block = "x" },
        .{ .text = "a\nb", .line = "ab", .block = "a\nb" },
        .{ .text = "a\r\nb\rc\r", .line = "abc", .block = "a\nbc" },
        .{ .text = "\u{2029}\u{202a}\u{202e}\u{202f}\u{2065}\u{2066}\u{2069}\u{206a}", .line = "\u{2029}\u{202f}\u{2065}\u{206a}", .block = "\u{2029}\u{202f}\u{2065}\u{206a}" },
        .{ .text = "cut\xe2\x80 \x9b\xc0\xaf", .line = "cut ", .block = "cut " },
    }) |case| {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try writer.print("{f}", .{line(case.text)});
        try std.testing.expectEqualStrings(case.line, writer.buffered());
        writer = std.Io.Writer.fixed(&buf);
        try writer.print("{f}", .{block(case.text)});
        try std.testing.expectEqualStrings(case.block, writer.buffered());
    }
}

test "terminal text: joinLines joins nonempty lines with one space after it deletes controls" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writer.print("{f}", .{joinLines("\r\na\tb\r\n\nc\x1b[2J\rd\n\x1b\u{202e}\n\x1b]t\ne")});
    try std.testing.expectEqualStrings("a\tb cd ]t e", writer.buffered());
}
