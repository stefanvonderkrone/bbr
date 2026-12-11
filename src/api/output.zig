//! Output helpers for `bbr api`: human lines by default, JSON with `--json`.
//! Human output goes to stdout (scriptable); errors go to stderr via
//! `std.debug.print` at call sites. stdout writes go through `bbr.stdout`.

const std = @import("std");
const bbr = @import("bbr");

/// Return the text before the first CR or LF.
pub fn firstLine(text: []const u8) []const u8 {
    for (text, 0..) |byte, i| {
        if (byte == '\r' or byte == '\n') return text[0..i];
    }
    return text;
}

/// Format a one-line field, such as a title, a branch name, or a path, for
/// `{f}`. See `writeText` for the escapes.
pub fn line(text: []const u8) std.fmt.Alt([]const u8, writeLine) {
    return .{ .data = text };
}

/// Format a block, such as a Comment body or a PullRequest description, for
/// `{f}`. It keeps each LF and each CR before an LF. See `writeText`.
pub fn block(text: []const u8) std.fmt.Alt([]const u8, writeBlock) {
    return .{ .data = text };
}

/// Format the nonempty CR/LF-delimited lines of `text` joined with one space,
/// for `{f}`. Each line is a one-line field.
pub fn joinLines(text: []const u8) std.fmt.Alt([]const u8, writeJoinedLines) {
    return .{ .data = text };
}

fn writeLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writeText(writer, text, .line);
}

fn writeBlock(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writeText(writer, text, .block);
}

fn writeJoinedLines(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    var first = true;
    while (lines.next()) |part| {
        if (!first) try writer.writeByte(' ');
        first = false;
        try writeText(writer, part, .line);
    }
}

const Shape = enum { line, block };

/// Write text from Bitbucket so it cannot drive the terminal. TAB stays. A
/// block keeps LF and a CR before an LF. Every other C0 control byte and DEL
/// shows as `\xNN`. A C1 control and a bidi control show as `\uNNNN`. A
/// byte outside valid UTF-8 shows as `\xNN`. A backslash stays, so only
/// `--json` tells an escape from the same literal text.
fn writeText(writer: *std.Io.Writer, text: []const u8, shape: Shape) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        if (byte < 0x80) {
            const kept = byte == '\t' or (byte >= 0x20 and byte != 0x7f) or
                (shape == .block and (byte == '\n' or (byte == '\r' and i + 1 < text.len and text[i + 1] == '\n')));
            if (kept) try writer.writeByte(byte) else try writer.print("\\x{x:0>2}", .{byte});
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(byte) catch |err| switch (err) {
            error.Utf8InvalidStartByte => 0,
        };
        const codepoint: ?u21 = if (len == 0 or i + len > text.len) null else std.unicode.utf8Decode(text[i..][0..len]) catch |err| switch (err) {
            error.Utf8ExpectedContinuation,
            error.Utf8OverlongEncoding,
            error.Utf8EncodesSurrogateHalf,
            error.Utf8CodepointTooLarge,
            => null,
        };
        if (codepoint) |cp| {
            if (isEscaped(cp)) try writer.print("\\u{x:0>4}", .{cp}) else try writer.writeAll(text[i..][0..len]);
            i += len;
        } else {
            try writer.print("\\x{x:0>2}", .{byte});
            i += 1;
        }
    }
}

fn isEscaped(codepoint: u21) bool {
    return switch (codepoint) {
        0x80...0x9f, 0x202a...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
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

test "firstLine stops at the first CR or LF" {
    for ([_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "", .expected = "" },
        .{ .text = "one line", .expected = "one line" },
        .{ .text = "first\nsecond", .expected = "first" },
        .{ .text = "first\rsecond", .expected = "first" },
        .{ .text = "first\r\nsecond", .expected = "first" },
        .{ .text = "first\nsecond\rthird", .expected = "first" },
        .{ .text = "\rfirst", .expected = "" },
        .{ .text = "\nfirst", .expected = "" },
    }) |case| {
        try std.testing.expectEqualStrings(case.expected, firstLine(case.text));
    }
}

test "text formatter escapes control bytes by shape and keeps other text" {
    for ([_]struct { text: []const u8, line: []const u8, block: []const u8 }{
        .{ .text = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b", .line = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b", .block = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b" },
        .{ .text = "a\tb", .line = "a\tb", .block = "a\tb" },
        .{ .text = "\x1b[2J\x00\x07\x7f", .line = "\\x1b[2J\\x00\\x07\\x7f", .block = "\\x1b[2J\\x00\\x07\\x7f" },
        .{ .text = "a\nb", .line = "a\\x0ab", .block = "a\nb" },
        .{ .text = "a\r\nb", .line = "a\\x0d\\x0ab", .block = "a\r\nb" },
        .{ .text = "a\rb\r", .line = "a\\x0db\\x0d", .block = "a\\x0db\\x0d" },
        .{ .text = "x\u{9b}2J\u{80}\u{85}\u{9f}", .line = "x\\u009b2J\\u0080\\u0085\\u009f", .block = "x\\u009b2J\\u0080\\u0085\\u009f" },
        .{ .text = "\u{2029}\u{202a}\u{202e}\u{202f}\u{2065}\u{2066}\u{2069}\u{206a}", .line = "\u{2029}\\u202a\\u202e\u{202f}\u{2065}\\u2066\\u2069\u{206a}", .block = "\u{2029}\\u202a\\u202e\u{202f}\u{2065}\\u2066\\u2069\u{206a}" },
        .{ .text = "cut\xe2\x80 \x9b", .line = "cut\\xe2\\x80 \\x9b", .block = "cut\\xe2\\x80 \\x9b" },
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

test "joinLines joins nonempty lines with one space and escapes each line" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writer.print("{f}", .{joinLines("\r\na\tb\r\rc\n\x1b\u{202e}\n")});
    try std.testing.expectEqualStrings("a\tb c \\x1b\\u202e", writer.buffered());
}
