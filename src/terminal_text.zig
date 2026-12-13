//! Text from a File or from Bitbucket, filtered so it cannot drive the
//! terminal. `Filter` holds the one rule. `bbr api` writes its text through
//! the writers here, and the TUI reads `Filter` through
//! `src/tui/terminal_text.zig`.

const std = @import("std");
const builtin = @import("builtin");

/// A string sequence longer than this, from its introducer to the end of its
/// terminator, loses only its introducer.
pub const max_string_len = 4096;

/// The source code points that `Filter` read. Tests read it to prove that the
/// filter takes linear time.
pub threadlocal var decoded: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// Write the first line of a block. It filters the text as a block before it
/// stops at the first LF.
pub fn writeFirstLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var filter: Filter = .init(text);
    while (filter.next()) |scalar| {
        const c = scalar.code_point orelse continue;
        if (c == '\n') return;
        try writer.printUnicodeCodepoint(c);
    }
}

/// Write a one-line field. It deletes what `Filter` hides, each byte outside
/// valid UTF-8, and LF.
pub fn writeLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var filter: Filter = .init(text);
    while (filter.next()) |scalar| {
        const c = scalar.code_point orelse continue;
        if (c != '\n') try writer.printUnicodeCodepoint(c);
    }
}

/// Write a block. It keeps LF and deletes what `Filter` hides and each byte
/// outside valid UTF-8.
pub fn writeBlock(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var filter: Filter = .init(text);
    while (filter.next()) |scalar| try writer.printUnicodeCodepoint(scalar.code_point orelse continue);
}

/// Write the nonempty lines of a block joined with one space.
pub fn writeJoinedLines(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var filter: Filter = .init(text);
    var started = false;
    var space = false;
    while (filter.next()) |scalar| {
        const c = scalar.code_point orelse continue;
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

/// A code point that `Filter` shows, at its place in the source text.
pub const Scalar = struct {
    /// The source offset of its first byte.
    at: usize,
    /// Its source bytes. A byte outside valid UTF-8 has 1.
    len: u3,
    /// Null for a byte outside valid UTF-8. Each path shows it its own way.
    code_point: ?u21,

    pub fn end(self: Scalar) usize {
        return self.at + self.len;
    }
};

/// The code points of a text that cannot drive the terminal, in source
/// order. It runs the passes of hunk's `sanitizeTerminalText`
/// (modem-dev/hunk) in hunk's order. Each pass reads the output of the pass
/// before it:
///
/// 1. 7-bit CSI, OSC, DCS, SOS, PM, and APC sequences go.
/// 2. C1 OSC, DCS, SOS, PM, and APC strings go.
/// 3. C1 CSI sequences go.
/// 4. Each other C0 control except TAB and LF, DEL, each C1 control, and
///    each bidi control in U+202A..U+202E and U+2066..U+2069 goes.
///
/// A string ends at the first ST, as ESC \ or U+009C. Only OSC also ends at
/// BEL. A string with no terminator, or longer than `max_string_len`, loses
/// only its introducer. hunk differs in three ways: it keeps bidi controls,
/// it ends each C1 string at BEL, and it has no length cap.
pub const Filter = struct {
    src: C1Csi,

    pub fn init(text: []const u8) Filter {
        return .{ .src = .{ .src = .{ .src = .{ .src = .{ .text = text } } } } };
    }

    pub fn next(self: *Filter) ?Scalar {
        const plain = self.takePlain(1);
        if (plain.len == 1) return .{ .at = self.src.src.src.src.i - 1, .len = 1, .code_point = plain[0] };
        return self.passes();
    }

    /// `next` without the printable ASCII fast path.
    fn passes(self: *Filter) ?Scalar {
        while (self.src.next()) |item| switch (item.c) {
            '\t', '\n' => return item.scalar(),
            0...0x08, 0x0b...0x1f, 0x7f...0x9f, 0x202a...0x202e, 0x2066...0x2069 => {},
            else => return item.scalar(),
        };
        return null;
    }

    /// Up to `limit` printable ASCII bytes, TAB, and LF at the read position,
    /// which `next` would return one by one. Between two calls no pass holds
    /// a partial sequence, and every pass hands on such a byte as it is.
    pub fn takePlain(self: *Filter, limit: usize) []const u8 {
        const decoder = &self.src.src.src.src;
        const start = decoder.i;
        const end = @min(decoder.text.len, start +| limit);
        while (decoder.i < end) switch (decoder.text[decoder.i]) {
            '\t', '\n', 0x20...0x7e => decoder.i += 1,
            else => break,
        };
        if (builtin.is_test) decoded += decoder.i - start;
        return decoder.text[start..decoder.i];
    }
};

/// True when `Filter` shows every byte of `text` as it is: no code point
/// that it hides and no byte outside valid UTF-8. Lead bytes count only with
/// the C1 or bidi code point they start, so curly quotes and dashes stay
/// plain.
pub fn isPlain(text: []const u8) bool {
    var start: usize = 0;
    if (comptime std.simd.suggestVectorLength(u8)) |len| {
        const Vector = @Vector(len, u8);
        while (start + len <= text.len) : (start += len) {
            const bytes: Vector = text[start..][0..len].*;
            const control = (bytes < @as(Vector, @splat(0x20))) & (bytes != @as(Vector, @splat('\t'))) & (bytes != @as(Vector, @splat('\n')));
            if (@reduce(.Or, control | (bytes >= @as(Vector, @splat(0x7f))))) break;
        }
    }
    var ascii = true;
    for (text[start..], start..) |byte, index| switch (byte) {
        0x00...0x08, 0x0b...0x1f, 0x7f => return false,
        0xc2 => {
            ascii = false;
            const second = byteAt(text, index + 1);
            if (second >= 0x80 and second <= 0x9f) return false;
        },
        0xe2 => {
            ascii = false;
            const second = byteAt(text, index + 1);
            const third = byteAt(text, index + 2);
            if ((second == 0x80 and third >= 0xaa and third <= 0xae) or (second == 0x81 and third >= 0xa6 and third <= 0xa9)) return false;
        },
        0x80...0xc1, 0xc3...0xe1, 0xe3...0xff => ascii = false,
        else => {},
    };
    return ascii or std.unicode.utf8ValidateSlice(text);
}

fn byteAt(text: []const u8, index: usize) u8 {
    return if (index < text.len) text[index] else 0;
}

const esc = 0x1b;
const bel = 0x07;
const string_terminator = 0x9c;
const invalid_byte: u21 = 0x110000;

/// A code point of one pass, at its place in the source text.
const Item = struct {
    c: u21,
    at: usize,
    len: u3,

    fn end(self: Item) usize {
        return self.at + self.len;
    }

    fn scalar(self: Item) Scalar {
        return .{ .at = self.at, .len = self.len, .code_point = if (self.c == invalid_byte) null else self.c };
    }
};

const Decoder = struct {
    text: []const u8,
    i: usize = 0,

    fn next(self: *Decoder) ?Item {
        if (self.i >= self.text.len) return null;
        if (builtin.is_test) decoded += 1;
        const at = self.i;
        const first = self.text[at];
        if (first < 0x80) {
            self.i += 1;
            return .{ .c = first, .at = at, .len = 1 };
        }
        const len = std.unicode.utf8ByteSequenceLength(first) catch |err| switch (err) {
            error.Utf8InvalidStartByte => 0,
        };
        const codepoint: ?u21 = if (len == 0 or at + len > self.text.len) null else std.unicode.utf8Decode(self.text[at..][0..len]) catch |err| switch (err) {
            error.Utf8ExpectedContinuation,
            error.Utf8OverlongEncoding,
            error.Utf8EncodesSurrogateHalf,
            error.Utf8CodepointTooLarge,
            => null,
        };
        if (codepoint) |c| {
            self.i += len;
            return .{ .c = c, .at = at, .len = len };
        }
        self.i += 1;
        return .{ .c = invalid_byte, .at = at, .len = 1 };
    }
};

/// Pass 1: 7-bit sequences.
const SevenBit = struct {
    src: Decoder,
    osc: Terminator(Decoder) = .{ .bel = true },
    other: Terminator(Decoder) = .{ .bel = false },

    fn next(self: *SevenBit) ?Item {
        while (self.src.next()) |item| {
            if (item.c != esc) return item;
            var look = self.src;
            const kind = look.next() orelse return item;
            const after = switch (kind.c) {
                '[' => csi(Decoder, look),
                ']' => self.osc.skip(look, item.at, kind.end()),
                'P', 'X', '^', '_' => self.other.skip(look, item.at, kind.end()),
                else => null,
            };
            self.src = after orelse return item;
        }
        return null;
    }
};

/// Pass 2: C1 strings, read from the output of pass 1.
const C1Strings = struct {
    src: SevenBit,
    osc: Terminator(SevenBit) = .{ .bel = true },
    other: Terminator(SevenBit) = .{ .bel = false },

    fn next(self: *C1Strings) ?Item {
        while (self.src.next()) |item| {
            const after = switch (item.c) {
                0x9d => self.osc.skip(self.src, item.at, item.end()),
                0x90, 0x98, 0x9e, 0x9f => self.other.skip(self.src, item.at, item.end()),
                else => return item,
            };
            self.src = after orelse return item;
        }
        return null;
    }
};

/// Pass 3: C1 CSI sequences, read from the output of pass 2.
const C1Csi = struct {
    src: C1Strings,

    fn next(self: *C1Csi) ?Item {
        while (self.src.next()) |item| {
            if (item.c != 0x9b) return item;
            self.src = csi(C1Strings, self.src) orelse return item;
        }
        return null;
    }
};

/// The state of `Source` after a CSI sequence whose introducer it just read.
/// A failed match stops at the first byte that is not a parameter, so each
/// byte is read by at most one failed match.
fn csi(comptime Source: type, start: Source) ?Source {
    var src = start;
    var item = src.next() orelse return null;
    while (item.c >= 0x30 and item.c <= 0x3f) item = src.next() orelse return null;
    while (item.c >= 0x20 and item.c <= 0x2f) item = src.next() orelse return null;
    return if (item.c >= 0x40 and item.c <= 0x7e) src else null;
}

/// The first terminator of one kind of string in the output of one pass. The
/// lazy match of hunk scans from each introducer to the first terminator, so
/// a run of introducers with no terminator costs quadratic time there. This
/// type keeps the last scan: every introducer before the terminator it found
/// shares that terminator, and when it found none, no later introducer finds
/// one. So the scans of one pass never overlap. A lookahead that fails drops
/// the scans it made, so a later pass can repeat each scan once. The filter
/// stays linear.
fn Terminator(comptime Source: type) type {
    return struct {
        /// Whether BEL ends the string, as it ends only OSC.
        bel: bool,
        /// Where the last scan started. Null before the first scan.
        from: ?usize = null,
        /// The first terminator at or after `from`. Null when none follows.
        found: ?Found = null,

        const Self = @This();

        const Found = struct {
            /// The source offset of the first byte of the terminator.
            at: usize,
            end: usize,
            /// The state of `Source` after the terminator.
            after: Source,
        };

        /// The state of `src` after the string whose introducer starts at
        /// `start` and whose payload starts at `payload`. Null when the
        /// string has no terminator or is longer than `max_string_len`.
        fn skip(self: *Self, src: Source, start: usize, payload: usize) ?Source {
            const found = self.find(src, payload) orelse return null;
            return if (found.end - start <= max_string_len) found.after else null;
        }

        fn find(self: *Self, src: Source, payload: usize) ?Found {
            if (self.from) |from| if (from <= payload) {
                const found = self.found orelse return null;
                if (found.at >= payload) return found;
            };
            self.from = payload;
            self.found = self.scan(src);
            return self.found;
        }

        fn scan(self: Self, start: Source) ?Found {
            var src = start;
            var escape: ?usize = null;
            while (src.next()) |item| {
                if (escape) |at| if (item.c == '\\') return .{ .at = at, .end = item.end(), .after = src };
                escape = if (item.c == esc) item.at else null;
                if (item.c == string_terminator or (self.bel and item.c == bel)) return .{ .at = item.at, .end = item.end(), .after = src };
            }
            return null;
        }
    };
}

const testing = std.testing;

fn filtered(buffer: []u8, text: []const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writeBlock(text, &writer);
    return writer.buffered();
}

test "terminal text: the rule hides whole sequences and single controls" {
    const cases = [_][2][]const u8{
        .{ "a\x1b[2Jb", "ab" },
        .{ "a\x1b[38;5;196mb", "ab" },
        .{ "a\x1b]0;title\x07b", "ab" },
        .{ "a\x1b]8;;https://x\x1b\\b", "ab" },
        .{ "a\x1bPq#0\x1b\\b", "ab" },
        .{ "a\x1b_apc\u{9c}b", "ab" },
        .{ "a\x1bP no end", "aP no end" },
        .{ "a\x1b]0;no end", "a]0;no end" },
        .{ "a\x1b[12", "a[12" },
        .{ "a\x1bcb", "acb" },
        .{ "a\x1b]0;\u{201c}t\u{201d}\x07b", "ab" },
        .{ "a\u{9b}31mb", "ab" },
        .{ "a\u{9d}0;t\x07b", "ab" },
        .{ "a\u{85}b\x07c\x00d\x7fe", "abcde" },
        .{ "a\r\nb", "a\nb" },
        .{ "a\u{202e}b\u{202a}c\u{2066}d\u{2069}e", "abcde" },
        .{ "a\tb\nc", "a\tb\nc" },
        .{ "\u{2019}\u{2065}\u{a9}", "\u{2019}\u{2065}\u{a9}" },
        .{ "a\xffb", "ab" },
        .{ "", "" },
    };
    var buffer: [128]u8 = undefined;
    for (cases) |case| {
        errdefer std.debug.print("text {any}\n", .{case[0]});
        try testing.expectEqualStrings(case[1], try filtered(&buffer, case[0]));
    }
}

test "terminal text: only OSC ends at BEL, in 7-bit and C1 form" {
    const cases = [_][2][]const u8{
        .{ "a\x1b]x\x07b", "ab" },
        .{ "a\u{9d}x\x07b", "ab" },
        // DCS, SOS, PM, and APC run past BEL to ST.
        .{ "a\x1bPx\x07y\x1b\\b", "ab" },
        .{ "a\u{90}x\x07y\u{9c}b", "ab" },
        .{ "a\u{98}x\x07y\x1b\\b", "ab" },
        .{ "a\u{9e}x\x07y\u{9c}b", "ab" },
        .{ "a\u{9f}x\x07y\u{9c}b", "ab" },
        // With no ST, they lose only the introducer.
        .{ "a\u{90}x\x07b", "axb" },
        .{ "a\u{98}x\x07b", "axb" },
        .{ "a\u{9e}x\x07b", "axb" },
        .{ "a\u{9f}x\x07b", "axb" },
        .{ "a\x1bXx\x07b", "aXxb" },
    };
    var buffer: [128]u8 = undefined;
    for (cases) |case| {
        errdefer std.debug.print("text {any}\n", .{case[0]});
        try testing.expectEqualStrings(case[1], try filtered(&buffer, case[0]));
    }
}

test "terminal text: the review inputs show only their payload text" {
    const cases = [_][2][]const u8{
        // A 7-bit OSC inside a C1 SOS string goes first, so the rest of
        // the SOS string shows.
        .{ "\u{98}one\x1b]x\u{9c}end", "oneend" },
        .{ "\u{98}one\x1b]x\x07end", "oneend" },
        // A C1 code point inside a string is payload.
        .{ "a\x1b]0;x\u{85}y\x07b", "ab" },
        .{ "a\x1bPx\u{85}y\x1b\\b", "ab" },
        // A string ends at the first terminator, past another introducer.
        .{ "a\x1b]0;x\x1b]0;y\x07b", "ab" },
        // A whole block filters an OSC that crosses a line break.
        .{ "\x1b]0;title\npayload\x07suffix", "suffix" },
        // A sequence at a line start goes, so a Markdown line keeps its shape.
        .{ "\x1b[31m# Title\n\x1b]0;x\x07- item\n\u{9b}m    code", "# Title\n- item\n    code" },
    };
    var buffer: [128]u8 = undefined;
    for (cases) |case| {
        errdefer std.debug.print("text {any}\n", .{case[0]});
        try testing.expectEqualStrings(case[1], try filtered(&buffer, case[0]));
    }
}

test "terminal text: a string longer than the cap loses only its introducer" {
    var buffer: [2 * max_string_len]u8 = undefined;
    const fits = "a\x1b]" ++ "x" ** (max_string_len - 3) ++ "\x07b";
    try testing.expectEqualStrings("ab", try filtered(&buffer, fits));
    const long = "a\x1b]" ++ "x" ** (max_string_len - 2) ++ "\x07b";
    try testing.expectEqualStrings("a]" ++ "x" ** (max_string_len - 2) ++ "b", try filtered(&buffer, long));
    const c1 = "a\u{90}" ++ "x" ** (max_string_len - 4) ++ "\u{9c}b";
    try testing.expectEqualStrings("ab", try filtered(&buffer, c1));
    const c1_long = "a\u{90}" ++ "x" ** (max_string_len - 3) ++ "\u{9c}b";
    try testing.expectEqualStrings("a" ++ "x" ** (max_string_len - 3) ++ "b", try filtered(&buffer, c1_long));
    // A later string with its own short terminator still goes.
    const after = long ++ "\x1b]y\x07c";
    try testing.expectEqualStrings("a]" ++ "x" ** (max_string_len - 2) ++ "bc", try filtered(&buffer, after));
}

test "terminal text: the filter reads 1 MiB of unterminated introducers in linear time" {
    const size = 1 << 20;
    const text = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(text);
    for (linear_time_cases) |case| {
        const whole = fillLinearTimeCase(text, case);
        decoded = 0;
        var filter: Filter = .init(whole);
        while (filter.next()) |_| if (decoded > linear_time_budget * whole.len) break;
        errdefer std.debug.print("case {any} decoded {d}\n", .{ case, decoded });
        try testing.expect(decoded <= linear_time_budget * whole.len);
    }
}

/// The code points that the linear-time tests let the filter read per byte.
/// The highest measured ratio is about 10.4, the same at 64 KiB and 1 MiB.
pub const linear_time_budget = 16;

/// Copies of an introducer pattern, then a tail. The tests of both paths
/// fill 1 MiB with each case.
pub const LinearTimeCase = struct { pattern: []const u8, tail: []const u8 = "" };

pub const linear_time_cases = [_]LinearTimeCase{
    .{ .pattern = "\x1b]" },
    .{ .pattern = "\x1bP" },
    .{ .pattern = "\x1b[" },
    .{ .pattern = "\u{9d}" },
    .{ .pattern = "\u{90}" },
    .{ .pattern = "\u{9b}" },
    .{ .pattern = "\u{9b}\u{90}" },
    .{ .pattern = "\u{90}\x1b]" },
    .{ .pattern = "\x1b]\u{9d}\u{9b}\x1bP" },
    .{ .pattern = "\x1b]x\u{9c}\u{90}" },
    .{ .pattern = "\u{9b}\u{9d}\x1b]" },
    .{ .pattern = "\u{9b}1\u{90}\x1b]1" },
    .{ .pattern = "\u{9b}\u{9d}\u{90}\x1b]\x1bP" },
    .{ .pattern = "\u{9b}\u{90}\u{9d}\x1bP\x1b]\x1b[" },
    // Each string passes the cap, and all share one terminator at the end.
    .{ .pattern = "\x1b]x", .tail = "\x07" },
    .{ .pattern = "\x1bPx", .tail = "\x1b\\" },
    .{ .pattern = "\u{9d}x", .tail = "\x07" },
    .{ .pattern = "\u{90}x", .tail = "\u{9c}" },
};

/// Fill `buffer` with whole copies of the pattern of `case`, then its tail.
pub fn fillLinearTimeCase(buffer: []u8, case: LinearTimeCase) []const u8 {
    const room = buffer.len - case.tail.len;
    const copies = room - room % case.pattern.len;
    for (buffer[0..copies], 0..) |*byte, index| byte.* = case.pattern[index % case.pattern.len];
    @memcpy(buffer[copies..][0..case.tail.len], case.tail);
    return buffer[0 .. copies + case.tail.len];
}

test "terminal text: the printable ASCII fast path gives what the passes give" {
    const alphabet = [_][]const u8{ "\x1b", "[", "]", "P", "X", "^", "_", "\\", "\x07", "\u{9c}", "\u{90}", "\u{98}", "\u{9d}", "\u{9e}", "\u{9f}", "\u{9b}", "0", ";", " ", "m", "a", "\n", "\r", "\t", "\x7f", "\u{85}", "\u{e9}", "\u{202e}", "\xff", "\xe2\x80" };
    var prng = std.Random.DefaultPrng.init(0x7e57_2026);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..20_000) |_| {
        text.clearRetainingCapacity();
        for (0..random.uintLessThan(usize, 24)) |_| try text.appendSlice(testing.allocator, alphabet[random.uintLessThan(usize, alphabet.len)]);
        var fast: Filter = .init(text.items);
        var slow: Filter = .init(text.items);
        errdefer std.debug.print("text {any}\n", .{text.items});
        while (true) {
            const expected = slow.passes();
            try testing.expectEqualDeep(expected, fast.next());
            if (expected == null) break;
        }
        // takePlain with no limit moves over the same bytes that `next` returns one by one.
        var bulk: Filter = .init(text.items);
        var single: Filter = .init(text.items);
        while (true) {
            const run = bulk.takePlain(std.math.maxInt(usize));
            for (run) |byte| try testing.expectEqual(@as(?u21, byte), single.next().?.code_point);
            const expected = single.next();
            try testing.expectEqualDeep(expected, bulk.next());
            if (expected == null) break;
        }
    }
}

test "terminal text: isPlain holds only for text that the filter shows as it is" {
    var buffer: [16]u8 = undefined;
    var text: [3]u8 = undefined;
    for (0..256) |first| for (0..256) |second| {
        text = .{ @intCast(first), @intCast(second), 'a' };
        for ([_][]const u8{ text[0..1], text[0..2], text[0..3] }) |t| {
            if (isPlain(t)) try testing.expectEqualStrings(t, try filtered(&buffer, t));
        }
    };
    for (0xe0..0xf0) |first| for (0x80..0xc0) |second| for (0..256) |third| {
        const t = [_]u8{ @intCast(first), @intCast(second), @intCast(third) };
        if (isPlain(&t)) try testing.expectEqualStrings(&t, try filtered(&buffer, &t));
    };
    const bytes = [_]u8{ 0x00, 0x07, 0x09, 0x0a, 0x0d, 0x1b, 0x20, 0x5c, 0x7f, 0x80, 0x81, 0x85, 0x9b, 0x9c, 0x9f, 0xa6, 0xa9, 0xaa, 0xae, 0xaf, 0xbf, 0xc0, 0xc2, 0xc3, 0xe2, 0xed, 0xef, 0xf0, 0xf4, 0xff, 'a' };
    for (bytes) |a| for (bytes) |b| for (bytes) |c| for (bytes) |d| {
        const t = [_]u8{ a, b, c, d };
        if (isPlain(&t)) try testing.expectEqualStrings(&t, try filtered(&buffer, &t));
    };
}
