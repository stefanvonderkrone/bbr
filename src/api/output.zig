//! Output helpers for `bbr api`: human lines by default, JSON with `--json`.
//! Human output goes to stdout (scriptable); errors go to stderr via
//! `std.debug.print` at call sites. stdout writes go through `bbr.stdout`.

const std = @import("std");
const bbr = @import("bbr");

/// Format a one-line field, such as a title, a branch name, or a path, for
/// `{f}`. It deletes what `Text` deletes, and LF too.
pub fn line(text: []const u8) std.fmt.Alt([]const u8, writeLine) {
    return .{ .data = text };
}

/// Format a block, such as a Comment body or a PullRequest description, for
/// `{f}`. It keeps LF and deletes what `Text` deletes.
pub fn block(text: []const u8) std.fmt.Alt([]const u8, writeBlock) {
    return .{ .data = text };
}

/// Format the nonempty lines of a block joined with one space, for `{f}`.
pub fn joinLines(text: []const u8) std.fmt.Alt([]const u8, writeJoinedLines) {
    return .{ .data = text };
}

/// Format the first line of a block, for `{f}`. It filters the text as a
/// block before it stops at the first LF, so a sequence that crosses the line
/// break goes whole.
pub fn firstLine(text: []const u8) std.fmt.Alt([]const u8, writeFirstLine) {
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

fn writeFirstLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var it: Text = .init(text);
    while (it.next()) |c| {
        if (c == '\n') return;
        try writer.printUnicodeCodepoint(c);
    }
}

fn writeLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var it: Text = .init(text);
    while (it.next()) |c| if (c != '\n') try writer.printUnicodeCodepoint(c);
}

fn writeBlock(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var it: Text = .init(text);
    while (it.next()) |c| try writer.printUnicodeCodepoint(c);
}

fn writeJoinedLines(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var it: Text = .init(text);
    var started = false;
    var space = false;
    while (it.next()) |c| {
        if (c == '\n') {
            space = started;
            continue;
        }
        if (space) try writer.writeByte(' ');
        space = false;
        started = true;
        try writer.printUnicodeCodepoint(c);
    }
}

/// The code points of text from Bitbucket that cannot drive the terminal.
/// It follows `sanitizeTerminalText` of hunk (modem-dev/hunk) in the same
/// order: delete 7-bit CSI, OSC, DCS, SOS, PM, and APC sequences, then C1
/// string sequences, then C1 CSI sequences, then each other C0 control, DEL,
/// and C1 control. TAB and LF stay. CR goes, so CRLF becomes LF. An
/// unterminated sequence loses only its control code. Unlike hunk, it also
/// deletes bidi controls and each byte outside valid UTF-8.
const Text = struct {
    src: C1Csi,

    fn init(text: []const u8) Text {
        return .{ .src = .{ .src = .{ .src = .{ .src = .{ .text = text } } } } };
    }

    fn next(self: *Text) ?u21 {
        while (self.src.next()) |c| switch (c) {
            '\t', '\n' => return c,
            0...0x08, 0x0b...0x1f, 0x7f...0x9f, 0x202a...0x202e, 0x2066...0x2069, invalid_byte => {},
            else => return c,
        };
        return null;
    }
};

const esc = 0x1b;
const bel = 0x07;
const string_terminator = 0x9c;
const invalid_byte: u21 = 0x110000;

const Decoder = struct {
    text: []const u8,
    i: usize = 0,

    fn next(self: *Decoder) ?u21 {
        if (self.i >= self.text.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(self.text[self.i]) catch |err| switch (err) {
            error.Utf8InvalidStartByte => 0,
        };
        const codepoint: ?u21 = if (len == 0 or self.i + len > self.text.len) null else std.unicode.utf8Decode(self.text[self.i..][0..len]) catch |err| switch (err) {
            error.Utf8ExpectedContinuation,
            error.Utf8OverlongEncoding,
            error.Utf8EncodesSurrogateHalf,
            error.Utf8CodepointTooLarge,
            => null,
        };
        self.i += if (codepoint != null) len else 1;
        return codepoint orelse invalid_byte;
    }
};

const SevenBit = struct {
    src: Decoder,
    no_bel_or_st: bool = false,
    no_st: bool = false,

    fn next(self: *SevenBit) ?u21 {
        while (self.src.next()) |c| {
            if (c != esc) return c;
            var look = self.src;
            const matched = switch (look.next() orelse return c) {
                ']' => skipString(Decoder, &look, true, &self.no_bel_or_st),
                'P', 'X', '^', '_' => skipString(Decoder, &look, false, &self.no_st),
                '[' => skipCsi(Decoder, &look),
                else => false,
            };
            if (!matched) return c;
            self.src = look;
        }
        return null;
    }
};

const C1Strings = struct {
    src: SevenBit,
    no_bel_or_st: bool = false,

    fn next(self: *C1Strings) ?u21 {
        while (self.src.next()) |c| {
            switch (c) {
                0x90, 0x98, 0x9d, 0x9e, 0x9f => {},
                else => return c,
            }
            var look = self.src;
            if (!skipString(SevenBit, &look, true, &self.no_bel_or_st)) return c;
            self.src = look;
        }
        return null;
    }
};

const C1Csi = struct {
    src: C1Strings,

    fn next(self: *C1Csi) ?u21 {
        while (self.src.next()) |c| {
            if (c != 0x9b) return c;
            var look = self.src;
            if (!skipCsi(C1Strings, &look)) return c;
            self.src = look;
        }
        return null;
    }
};

/// Move `src` past the first string terminator, as hunk's lazy match does.
/// Once a scan reaches the end, no later start can find a terminator, so
/// `unterminated` keeps each scan linear.
fn skipString(comptime Source: type, src: *Source, with_bel: bool, unterminated: *bool) bool {
    if (unterminated.*) return false;
    while (src.next()) |c| {
        if (c == string_terminator or (with_bel and c == bel)) return true;
        if (c == esc) {
            var look = src.*;
            if (look.next() == '\\') {
                src.* = look;
                return true;
            }
        }
    }
    unterminated.* = true;
    return false;
}

fn skipCsi(comptime Source: type, src: *Source) bool {
    var c = src.next() orelse return false;
    while (c >= 0x30 and c <= 0x3f) c = src.next() orelse return false;
    while (c >= 0x20 and c <= 0x2f) c = src.next() orelse return false;
    return c >= 0x40 and c <= 0x7e;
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

test "firstLine stops at the first LF after it filters the whole text" {
    for ([_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "", .expected = "" },
        .{ .text = "one line", .expected = "one line" },
        .{ .text = "first\r\nsecond", .expected = "first" },
        .{ .text = "\nfirst", .expected = "" },
        .{ .text = "a\x1b]title\nhidden\x07b\nsecond", .expected = "ab" },
    }) |case| {
        var buf: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try writer.print("{f}", .{firstLine(case.text)});
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "text formatter deletes control sequences and control bytes by shape" {
    for ([_]struct { text: []const u8, line: []const u8, block: []const u8 }{
        .{ .text = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b", .line = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b", .block = "plain caf\u{e9} \u{a0}\u{20ac} \\x1b" },
        .{ .text = "a\tb", .line = "a\tb", .block = "a\tb" },
        .{ .text = "a\x1b[2Jb\x1b[?25;1 qc", .line = "abc", .block = "abc" },
        .{ .text = "a\x1b]52;c;SGVsbG8=\x07b\x1b]8;;u\x1b\\c\x1b]x\u{9c}d", .line = "abcd", .block = "abcd" },
        .{ .text = "a\x1bPq\x07x\x1b\\b\x1bXs\u{9c}c\x1b^p\x1b\\d\x1b_a\x1b\\e", .line = "abcde", .block = "abcde" },
        .{ .text = "a\u{9d}52;c\x07b\u{90}p\u{9c}c\u{98}s\x1b\\d\u{9e}p\x07e\u{9f}a\x07f", .line = "abcdef", .block = "abcdef" },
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

test "joinLines joins nonempty lines with one space after it deletes controls" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writer.print("{f}", .{joinLines("\r\na\tb\r\n\nc\x1b[2J\rd\n\x1b\u{202e}\n\x1b]t\ne")});
    try std.testing.expectEqualStrings("a\tb cd ]t e", writer.buffered());
}
