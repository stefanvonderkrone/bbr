//! Text from a File or from Bitbucket reaches the terminal only through this
//! module. `sanitize` filters a text once, where it enters the TUI model, so
//! layout, Markdown, Search, and paint read only visible text. The source
//! text keeps every byte: Comment anchors, Draft bodies, and External Edit
//! still see the original bytes.
//!
//! A Hidden Run is a whole CSI, OSC, DCS, SOS, PM, or APC sequence in its
//! 7-bit or UTF-8 C1 form, any other C0 control except TAB and LF, DEL, any
//! other C1 control, or a bidi control in U+202A..U+202E and U+2066..U+2069.
//! An unterminated sequence hides only its introducer. `hiddenLen` holds
//! these rules, and every other function here reads them through it.
//!
//! `Canvas` is the backstop: it paints and measures without Hidden Runs, so a
//! short string painted as is, such as a path or a status message, also puts
//! no control byte on screen.

const std = @import("std");
const vaxis = @import("vaxis");

/// A string sequence longer than this hides only its introducer.
const max_string_len = 4096;

/// The byte length of the Hidden Run at the start of `text`, or 0.
/// The first byte decides most text, so hot loops skip the call for it.
pub inline fn hiddenLen(text: []const u8) usize {
    if (text.len == 0 or !mayStart(text[0])) return 0;
    return hiddenRun(text);
}

/// False when no Hidden Run can start with `byte`.
inline fn mayStart(byte: u8) bool {
    return byte < 0x20 or (byte >= 0x7f and byte <= 0x9f) or byte == 0xc2 or byte == 0xe2;
}

fn hiddenRun(text: []const u8) usize {
    switch (text[0]) {
        '\t', '\n' => return 0,
        0x1b => return switch (byteAt(text, 1)) {
            '[' => csi(text, 2),
            ']' => string(text, 2, true),
            'P', 'X', '^', '_' => string(text, 2, false),
            else => 1,
        },
        0x00...0x08, 0x0b...0x1a, 0x1c...0x1f, 0x7f => return 1,
        // A C1 byte outside a UTF-8 sequence.
        0x9b => return csi(text, 1),
        0x80...0x9a, 0x9c...0x9f => return 1,
        0xc2 => return switch (byteAt(text, 1)) {
            0x9b => csi(text, 2),
            0x9d => string(text, 2, true),
            0x90, 0x98, 0x9e, 0x9f => string(text, 2, false),
            0x80...0x8f, 0x91...0x97, 0x99...0x9a, 0x9c => 2,
            else => 0,
        },
        0xe2 => return if (isBidi(byteAt(text, 1), byteAt(text, 2))) 3 else 0,
        else => return 0,
    }
}

fn isBidi(second: u8, third: u8) bool {
    return (second == 0x80 and third >= 0xaa and third <= 0xae) or (second == 0x81 and third >= 0xa6 and third <= 0xa9);
}

fn byteAt(text: []const u8, index: usize) u8 {
    return if (index < text.len) text[index] else 0;
}

/// A CSI sequence: parameter bytes, intermediate bytes, then one final byte.
fn csi(text: []const u8, introducer: usize) usize {
    var index = introducer;
    while (index < text.len and text[index] >= 0x30 and text[index] <= 0x3f) index += 1;
    while (index < text.len and text[index] >= 0x20 and text[index] <= 0x2f) index += 1;
    if (index < text.len and text[index] >= 0x40 and text[index] <= 0x7e) return index + 1;
    return 1;
}

/// A string sequence up to ST, as ESC \\ or C1 ST, or BEL where `bel`
/// allows it. Another introducer ends the search, like a terminal cancels the
/// string, so a run of introducers costs linear time.
fn string(text: []const u8, introducer: usize, bel: bool) usize {
    const end = @min(text.len, introducer + max_string_len);
    var index = introducer;
    while (index < end) : (index += 1) {
        const byte = text[index];
        if (bel and byte == 0x07) return index + 1;
        const next = byteAt(text, index + 1);
        if (byte == 0x1b) return if (next == '\\') index + 2 else 1;
        if (byte == 0xc2 and next == 0x9c) return index + 2;
        if (byte == 0xc2 and next >= 0x80 and next <= 0x9f) return 1;
    }
    return 1;
}

/// The length of the valid UTF-8 scalar at the start of `text`, or 0.
fn scalarLen(text: []const u8) usize {
    if (text[0] < 0x80) return 1;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    if (len > text.len) return 0;
    _ = std.unicode.utf8Decode(text[0..len]) catch return 0;
    return len;
}

/// A text and its visible form: no Hidden Run, and U+FFFD for each byte that
/// is not valid UTF-8. Layout, Markdown, and Search read `visible`.
/// `toSource` and `toVisible` map offsets between the two.
///
/// A Hidden Run belongs to the visible byte after it, or to the end of the
/// text. So the source range of a visible range `[a, b)` is
/// `[toSource(a), toSource(b))`, and the ranges of adjacent visible ranges
/// cover the source with no gap and no overlap.
pub const Sanitized = struct {
    raw: []const u8,
    visible: []const u8,
    /// Sorted by both offsets. Each piece starts where `visible` stops
    /// copying `raw` in one run: after a Hidden Run, at a U+FFFD, and after
    /// it. No pieces means that `visible` is `raw`, or is empty, and that
    /// nothing was allocated.
    pieces: []const Piece = &.{},

    pub const Piece = struct {
        visible: usize,
        /// The first copied byte, or the invalid byte for a replacement.
        source: usize,
        /// Three visible bytes of U+FFFD for one invalid source byte.
        replacement: bool = false,

        fn sourceEnd(piece: Piece, next_visible: usize) usize {
            return if (piece.replacement) piece.source + 1 else piece.source + (next_visible - piece.visible);
        }
    };

    pub fn deinit(self: Sanitized, allocator: std.mem.Allocator) void {
        if (self.pieces.len == 0) return;
        allocator.free(self.visible);
        allocator.free(self.pieces);
    }

    /// The source offset of `offset` in `visible`. An offset inside a
    /// U+FFFD maps to its invalid byte. The end maps to the end.
    pub fn toSource(self: Sanitized, offset: usize) usize {
        if (offset >= self.visible.len) return self.raw.len;
        if (self.pieces.len == 0) return offset;
        const index = self.pieceAt(offset, .visible);
        const piece = self.pieces[index];
        if (offset == piece.visible) return if (index == 0) 0 else self.pieces[index - 1].sourceEnd(piece.visible);
        return if (piece.replacement) piece.source else piece.source + (offset - piece.visible);
    }

    /// The visible offset of `offset` in `raw`. A hidden byte maps to the
    /// visible byte that owns it. The end maps to the end.
    pub fn toVisible(self: Sanitized, offset: usize) usize {
        if (offset >= self.raw.len) return self.visible.len;
        if (self.pieces.len == 0) return @min(offset, self.visible.len);
        if (offset < self.pieces[0].source) return 0;
        const index = self.pieceAt(offset, .source);
        const piece = self.pieces[index];
        const next_visible = if (index + 1 < self.pieces.len) self.pieces[index + 1].visible else self.visible.len;
        if (offset >= piece.sourceEnd(next_visible)) return next_visible;
        return if (piece.replacement) piece.visible else piece.visible + (offset - piece.source);
    }

    /// The last piece whose `field` is at most `offset`.
    fn pieceAt(self: Sanitized, offset: usize, comptime field: enum { visible, source }) usize {
        var low: usize = 0;
        var high: usize = self.pieces.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (@field(self.pieces[middle], @tagName(field)) <= offset) low = middle else high = middle;
        }
        return low;
    }
};

/// Filter `raw` once, where it enters the TUI model. Text with nothing to
/// filter returns `raw` itself and allocates nothing.
pub fn sanitize(allocator: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!Sanitized {
    if (!mayHide(raw)) return .{ .raw = raw, .visible = raw };
    var visible: std.ArrayList(u8) = try .initCapacity(allocator, raw.len);
    errdefer visible.deinit(allocator);
    var pieces: std.ArrayList(Sanitized.Piece) = .empty;
    errdefer pieces.deinit(allocator);
    var at: usize = 0;
    var copying = false;
    while (at < raw.len) {
        const hidden = hiddenLen(raw[at..]);
        if (hidden > 0) {
            at += hidden;
            copying = false;
            continue;
        }
        const len = scalarLen(raw[at..]);
        if (len == 0) {
            try pieces.append(allocator, .{ .visible = visible.items.len, .source = at, .replacement = true });
            try visible.appendSlice(allocator, "\u{fffd}");
            at += 1;
            copying = false;
            continue;
        }
        if (!copying) try pieces.append(allocator, .{ .visible = visible.items.len, .source = at });
        copying = true;
        try visible.appendSlice(allocator, raw[at .. at + len]);
        at += len;
    }
    if (pieces.items.len == 0) {
        visible.deinit(allocator);
        return .{ .raw = raw, .visible = "" };
    }
    const owned_pieces = try pieces.toOwnedSlice(allocator);
    errdefer allocator.free(owned_pieces);
    return .{ .raw = raw, .visible = try visible.toOwnedSlice(allocator), .pieces = owned_pieces };
}

/// The terminal cells that `text` takes on one line after the Hidden Runs go.
pub fn width(text: []const u8) usize {
    return measure(text, .unicode);
}

fn measure(text: []const u8, method: vaxis.gwidth.Method) usize {
    if (!mayHide(text)) return vaxis.gwidth.gwidth(text, method);
    var total: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const hidden = hiddenLen(text[offset..]);
        if (hidden > 0) {
            offset += hidden;
            continue;
        }
        var graphemes = vaxis.unicode.graphemeIterator(text[offset..]);
        const grapheme = (graphemes.next() orelse break).bytes(text[offset..]);
        total += vaxis.gwidth.gwidth(grapheme, method);
        offset += @max(grapheme.len, 1);
    }
    return total;
}

/// One terminal row. Text after LF or past the window edge is cut.
pub const Options = struct {
    row_offset: u16 = 0,
    col_offset: u16 = 0,
    /// False measures without writing cells.
    commit: bool = true,
};

/// The window that paint code draws on. Text paints and measures only
/// through `print`, `printSegment`, and `textWidth`, which hide Hidden Runs.
/// A Segment link is written as is. `render.TerminalLinks` checks each OSC 8
/// destination before it reaches a Segment.
/// `window` is the raw vaxis window: a paint function that reads it
/// leaves this type, and a reviewer sees it.
pub const Canvas = struct {
    window: vaxis.Window,
    width: u16,
    height: u16,

    pub fn init(window: vaxis.Window) Canvas {
        return .{ .window = window, .width = window.width, .height = window.height };
    }

    pub fn child(self: Canvas, opts: vaxis.Window.ChildOptions) Canvas {
        return init(self.window.child(opts));
    }

    /// Write one cell. Callers pass a fixed glyph or a cell they read back.
    pub fn writeCell(self: Canvas, col: u16, row: u16, cell: vaxis.Cell) void {
        self.window.writeCell(col, row, cell);
    }

    pub fn readCell(self: Canvas, col: u16, row: u16) ?vaxis.Cell {
        return self.window.readCell(col, row);
    }

    pub fn fill(self: Canvas, cell: vaxis.Cell) void {
        self.window.fill(cell);
    }

    pub fn clear(self: Canvas) void {
        self.window.clear();
    }

    /// `width` with the grapheme width method of this screen.
    pub fn textWidth(self: Canvas, text: []const u8) usize {
        return measure(text, self.window.screen.width_method);
    }

    pub fn printSegment(self: Canvas, segment: vaxis.Segment, opts: Options) vaxis.Window.PrintResult {
        return self.print(&.{segment}, opts);
    }

    /// `vaxis.Window.print` with `.wrap = .none`, without the Hidden Runs.
    /// It walks graphemes like vaxis and checks each grapheme's first byte,
    /// so plain text pays one switch per grapheme and no extra scan.
    pub fn print(self: Canvas, segments: []const vaxis.Segment, opts: Options) vaxis.Window.PrintResult {
        const win = self.window;
        var col = opts.col_offset;
        const overflow = blk: for (segments) |segment| {
            var base: usize = 0;
            var graphemes = vaxis.unicode.graphemeIterator(segment.text);
            while (graphemes.next()) |grapheme| {
                if (col >= win.width) break :blk true;
                const at = base + grapheme.start;
                const hidden = hiddenLen(segment.text[at..]);
                if (hidden > 0) {
                    // A Hidden Run can end inside a grapheme, as CR does in CR LF, or after it.
                    if (hidden != grapheme.len) {
                        base = at + hidden;
                        graphemes = vaxis.unicode.graphemeIterator(segment.text[base..]);
                    }
                    continue;
                }
                const bytes = segment.text[at .. at + grapheme.len];
                if (std.mem.eql(u8, bytes, "\n")) break :blk true;
                const w = win.gwidth(bytes);
                if (w == 0) continue;
                if (opts.commit) win.writeCell(col, opts.row_offset, .{
                    .char = .{ .grapheme = bytes, .width = @intCast(w) },
                    .style = segment.style,
                    .link = segment.link,
                });
                col +|= w;
            }
        } else false;
        return .{ .row = opts.row_offset, .col = col, .overflow = overflow };
    }
};

/// True when `sanitize` changes `text`: it holds a Hidden Run or a byte that
/// is not valid UTF-8. Lead bytes count only with the C1 or bidi code point
/// they start, so curly quotes and dashes stay on the fast path.
fn mayHide(text: []const u8) bool {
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
        0x00...0x08, 0x0b...0x1f, 0x7f => return true,
        0xc2 => {
            ascii = false;
            const next = byteAt(text, index + 1);
            if (next >= 0x80 and next <= 0x9f) return true;
        },
        0xe2 => {
            ascii = false;
            if (isBidi(byteAt(text, index + 1), byteAt(text, index + 2))) return true;
        },
        0x80...0xc1, 0xc3...0xe1, 0xe3...0xff => ascii = false,
        else => {},
    };
    return !ascii and !std.unicode.utf8ValidateSlice(text);
}

/// The byte length of the scalar at the start of `text`, or 1 for an
/// invalid byte, so a walk never steps over the start of a Hidden Run.
pub fn visibleScalarLen(text: []const u8) usize {
    return @max(scalarLen(text), 1);
}

/// Moves split offsets of one text out of its Hidden Runs. Offsets must not
/// decrease between calls, so one pass covers a whole Line.
pub const Boundaries = struct {
    text: []const u8,
    at: usize,
    plain: bool,

    pub fn init(text: []const u8) Boundaries {
        return initAt(text, 0, text.len);
    }

    /// Start the walk at `at`, an offset that no Hidden Run holds, such as
    /// the start of a visual row. Offsets stay at or before `end`, so a Hidden
    /// Run that matters starts before it.
    pub fn initAt(text: []const u8, at: usize, end: usize) Boundaries {
        return .{ .text = text, .at = at, .plain = !mayHide(text[at..end]) };
    }

    /// `offset`, or the end of the Hidden Run that holds it.
    pub fn snap(self: *Boundaries, offset: usize) usize {
        if (self.plain) return offset;
        std.debug.assert(offset >= self.at);
        while (self.at < offset) {
            const hidden = hiddenLen(self.text[self.at..]);
            if (hidden > 0 and self.at + hidden > offset) return self.at + hidden;
            self.at += if (hidden > 0) hidden else visibleScalarLen(self.text[self.at..]);
        }
        return offset;
    }
};

/// The offset of the first TAB at or after `from` that no Hidden Run holds,
/// or `text.len`.
pub fn nextVisibleTab(text: []const u8, from: usize) usize {
    var at = from;
    while (at < text.len) {
        const hidden = hiddenLen(text[at..]);
        if (hidden > 0) {
            at += hidden;
        } else if (text[at] == '\t') {
            return at;
        } else at += visibleScalarLen(text[at..]);
    }
    return text.len;
}

/// The single-call form of `Boundaries.snap`, walking from `from`.
pub fn snap(text: []const u8, from: usize, offset: usize) usize {
    var boundaries = Boundaries.initAt(text, from, text.len);
    return boundaries.snap(offset);
}

const testing = std.testing;

test "hiddenLen covers whole sequences and single controls" {
    const cases = [_]struct { []const u8, usize }{
        .{ "\x1b[2Jafter", 4 },
        .{ "\x1b[38;5;196mred", 11 },
        .{ "\x1b]0;title\x07after", 10 },
        .{ "\x1b]8;;https://x\x1b\\link", 16 },
        .{ "\x1bPq#0\x1b\\rest", 7 },
        .{ "\x1b_apc\xc2\x9crest", 7 },
        .{ "\x1bP no end", 1 },
        .{ "\x1b]0;no end", 1 },
        .{ "\x1b[12", 1 },
        .{ "\x1bc", 1 },
        .{ "\x1b]0;\xe2\x80\x9ct\xe2\x80\x9d\x07x", 12 },
        .{ "\x1b]0;a\x1b]0;b\x07", 1 },
        .{ "\x1bPa\x07b\x1b\\", 7 },
        .{ "\xc2\x90a\x07b\x1b\\", 7 },
        .{ "\x9dx\x07", 1 },
        .{ "\xc2\x9b31mred", 5 },
        .{ "\x9b31mred", 4 },
        .{ "\xc2\x9d0;t\x07x", 6 },
        .{ "\xc2\x85x", 2 },
        .{ "\x07", 1 },
        .{ "\x00", 1 },
        .{ "\r\n", 1 },
        .{ "\x7f", 1 },
        .{ "\xe2\x80\xaeevil", 3 },
        .{ "\xe2\x80\xaa", 3 },
        .{ "\xe2\x81\xa6", 3 },
        .{ "\xe2\x81\xa9", 3 },
        .{ "\t", 0 },
        .{ "\n", 0 },
        .{ "\xe2\x80\x99", 0 },
        .{ "\xe2\x81\xa5", 0 },
        .{ "\xc2\xa9", 0 },
        .{ "plain", 0 },
        .{ "", 0 },
    };
    for (cases) |case| {
        errdefer std.debug.print("text {any}\n", .{case[0]});
        try testing.expectEqual(case[1], hiddenLen(case[0]));
    }
}

test "sanitize removes Hidden Runs and replaces invalid bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "CLR\x1b[2Jafter", "CLRafter" },
        .{ "OSC\x1b]0;pwned\x07after", "OSCafter" },
        .{ "BIDI\xe2\x80\xaeevil\xe2\x80\xacend", "BIDIevilend" },
        .{ "C1\xc2\x9b31mred", "C1red" },
        .{ "C1\x9b31mred", "C1red" },
        .{ "DEL\x7fx BEL\x07y\r", "DELx BELy" },
        .{ "ab\r\ncd", "ab\ncd" },
        .{ "OSC]0;pw\x1b", "OSC]0;pw" },
        .{ "a\x1b]0;x\ty\x07b\tc", "ab\tc" },
        .{ "a\x1b]0;\xff\x07b", "ab" },
        .{ "a\xffb", "a\u{fffd}b" },
        .{ "\xe9\x1b[31mx", "\u{fffd}x" },
        .{ "\xd0\x9b**bold**", "\xd0\x9b**bold**" },
        .{ "\x1b[m\x1b[m", "" },
        // The continuation bytes of a cut scalar are stray C1 bytes.
        .{ "\xf0\x9f\x98", "\u{fffd}" },
        .{ "\xf0\xa0\xa0", "\u{fffd}\u{fffd}\u{fffd}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("raw {any}\n", .{case[0]});
        const text = try sanitize(arena.allocator(), case[0]);
        try testing.expectEqualStrings(case[1], text.visible);
        try testing.expectEqualStrings(case[0], text.raw);
    }
}

test "sanitize returns plain text itself without allocating" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    for ([_][]const u8{ "", "plain", "a\tb\n", "\xe2\x80\x9cquoted\xe2\x80\x9d \xe2\x80\x94 \xc2\xa9 \xd0\x9b \xf0\x9f\x98\x80", "x" ** 100 }) |raw| {
        const text = try sanitize(failing.allocator(), raw);
        try testing.expect(text.visible.ptr == raw.ptr and text.visible.len == raw.len);
        try testing.expectEqual(@as(usize, 0), text.pieces.len);
        for (0..raw.len + 1) |offset| {
            try testing.expectEqual(offset, text.toSource(offset));
            try testing.expectEqual(offset, text.toVisible(offset));
        }
    }
    try testing.expectEqual(@as(usize, 0), failing.allocations);
}

test "the offset map gives each Hidden Run to the visible byte after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // a ESC[31m b \xff c BIDI, then the end owns the bidi control.
    const raw = "a\x1b[31mb\xffc\xe2\x80\xae";
    const text = try sanitize(arena.allocator(), raw);
    try testing.expectEqualStrings("ab\u{fffd}c", text.visible);
    const sources = [_]usize{ 0, 1, 7, 7, 7, 8, raw.len };
    for (sources, 0..) |source, offset| try testing.expectEqual(source, text.toSource(offset));
    const visibles = [_]usize{ 0, 1, 1, 1, 1, 1, 1, 2, 5, 6, 6, 6 };
    for (visibles, 0..) |visible, offset| try testing.expectEqual(visible, text.toVisible(offset));
    const leading = try sanitize(arena.allocator(), "\x07\x07ab");
    try testing.expectEqual(@as(usize, 0), leading.toSource(0));
    try testing.expectEqual(@as(usize, 3), leading.toSource(1));
    try testing.expectEqual(@as(usize, 0), leading.toVisible(1));
    const hidden = try sanitize(arena.allocator(), "\x1b[m");
    try testing.expectEqual(@as(usize, 3), hidden.toSource(0));
    try testing.expectEqual(@as(usize, 0), hidden.toVisible(2));
}

test "the offset map is monotonic and covers the source once for random text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pieces = [_][]const u8{ "a", " ", "\n", "\r\n", "\t", "\x1b[31m", "\x1b]0;t\x07", "\x1b]0;a\nb\x1b\\", "\x1b", "\x1b[", "\xc2\x9b1m", "\x9b", "\xe2\x80\xae", "\xff", "\xd0\x9b", "\xe2\x80\x9c", "\xf0\x9f\x98\x80", "\xf0\x9f", "\x7f", "\x00" };
    var prng = std.Random.DefaultPrng.init(0x5a_2026);
    const random = prng.random();
    for (0..2000) |_| {
        var raw: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 24)) |_| try raw.appendSlice(a, pieces[random.uintLessThan(usize, pieces.len)]);
        const text = try sanitize(a, raw.items);
        errdefer std.debug.print("raw {any}\n", .{raw.items});
        try testing.expect(std.unicode.utf8ValidateSlice(text.visible));
        try testing.expectEqual(mayHide(raw.items), text.pieces.len > 0 or text.visible.len != raw.items.len);
        for (text.visible) |byte| try testing.expect(byte >= 0x20 or byte == '\t' or byte == '\n');
        try testing.expectEqual(@as(usize, 0), hiddenRunIn(text.visible));
        try testing.expectEqual(raw.items.len, text.toSource(text.visible.len));
        try testing.expectEqual(text.visible.len, text.toVisible(raw.items.len));
        // Each visible byte range maps to a source range, and the ranges of
        // every visible byte meet with no gap and no overlap.
        var previous: usize = 0;
        for (0..text.visible.len + 1) |offset| {
            const source = text.toSource(offset);
            try testing.expect(source >= previous);
            try testing.expect(source <= raw.items.len);
            // Only an offset inside a U+FFFD maps back to the replacement's start.
            try testing.expect(text.toVisible(source) <= offset and offset - text.toVisible(source) < 3);
            previous = source;
        }
        // Each LF has exactly one owner: the visible LF it became, the
        // visible byte after the Hidden Run that holds it, or the last
        // visible byte when the run ends the text.
        for (raw.items, 0..) |byte, offset| if (byte == '\n' and text.visible.len > 0) {
            const owner = @min(text.toVisible(offset), text.visible.len - 1);
            try testing.expect(text.toSource(owner) <= offset);
            try testing.expect(text.toSource(owner + 1) > offset);
        };
        for (0..raw.items.len + 1) |offset| {
            const visible = text.toVisible(offset);
            try testing.expect(visible <= text.visible.len);
            if (offset > 0) try testing.expect(visible >= text.toVisible(offset - 1));
        }
    }
}

/// The Hidden Runs that start at a scalar of valid UTF-8 `text`.
fn hiddenRunIn(text: []const u8) usize {
    var count: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) : (offset += scalarLen(text[offset..])) count += @intFromBool(hiddenLen(text[offset..]) > 0);
    return count;
}

test "a string sequence ends its search at the next introducer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try sanitize(arena.allocator(), "\x1b]0;" ** 8192);
    try testing.expectEqualStrings("]0;" ** 8192, text.visible);
    try testing.expectEqual(@as(usize, 8192), text.pieces.len);
}

test "width skips Hidden Runs and keeps visible text" {
    try testing.expectEqual(@as(usize, 8), width("CLR\x1b[2Jafter"));
    try testing.expectEqual(@as(usize, 8), width("OSC\x1b]0;pwned\x07after"));
    try testing.expectEqual(@as(usize, 11), width("BIDI\xe2\x80\xaeevil\xe2\x80\xacend"));
    try testing.expectEqual(@as(usize, 5), width("C1\xc2\x9b31mred"));
    try testing.expectEqual(vaxis.gwidth.gwidth("a\xffb", .unicode), width("a\xffb\x9b31m"));
    try testing.expectEqual(@as(usize, 8), width("OSC]0;pw\x1b"));
    try testing.expectEqual(@as(usize, 4), width("界e\xcc\x81!"));
    try testing.expectEqual(vaxis.gwidth.gwidth("plain ‘quote’ ©", .unicode), width("plain ‘quote’ ©"));
}

test "only a hidden code point or invalid UTF-8 leaves the fast path" {
    for ([_][]const u8{ "plain", "a\tb\n", "\xe2\x80\x9cquoted\xe2\x80\x9d \xe2\x80\x94 \xe2\x80\xa6", "\xc2\xa0\xc2\xa9 Gr\xc3\xbc\xc3\x9fe", "\xe7\x95\x8c\xe2\x81\xa5" }) |text| {
        try testing.expect(!mayHide(text));
    }
    for ([_][]const u8{ "\x1b", "\x7f", "a\xc2\x9b", "a\xe2\x80\xae", "\xe2\x81\xa9", "\x9b", "\xc2", "\xe2\x80", "\r" }) |text| {
        try testing.expect(mayHide(text));
    }
    // Long inputs cross the vector chunks and the scalar tail.
    const pad = "a" ** 40;
    try testing.expect(!mayHide(pad ++ "\xe2\x80\x9cq\xe2\x80\x9d" ++ pad));
    try testing.expect(!mayHide(pad ++ pad ++ "\t\n"));
    for ([_][]const u8{ pad ++ "\x1b", "a" ** 15 ++ "\xc2\x9b", "a" ** 14 ++ "\xe2\x80\xae", "a" ** 31 ++ "\xe2\x81\xa6", pad ++ "\x9b" ++ pad }) |text| {
        try testing.expect(mayHide(text));
    }
}

fn rowText(win: vaxis.Window, buffer: []u8) []const u8 {
    var len: usize = 0;
    var col: u16 = 0;
    while (col < win.width) {
        const cell = win.readCell(col, 0).?;
        @memcpy(buffer[len..][0..cell.char.grapheme.len], cell.char.grapheme);
        len += cell.char.grapheme.len;
        col += @max(cell.char.width, 1);
    }
    return buffer[0..len];
}

fn headless(screen: *vaxis.Screen) vaxis.Window {
    return .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = screen.height, .screen = screen };
}

test "print writes no Hidden Run into a cell" {
    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win = headless(&screen);
    var buffer: [256]u8 = undefined;
    const cases = [_]struct { []const vaxis.Segment, []const u8 }{
        .{ &.{.{ .text = "CLR\x1b[2Jafter" }}, "CLRafter" },
        .{ &.{.{ .text = "OSC\x1b]0;pwned\x07after" }}, "OSCafter" },
        .{ &.{.{ .text = "BIDI\xe2\x80\xaeevil\xe2\x80\xacend" }}, "BIDIevilend" },
        .{ &.{.{ .text = "C1\xc2\x9b31mred" }}, "C1red" },
        .{ &.{.{ .text = "DEL\x7fx BEL\x07y\r" }}, "DELx BELy" },
        .{ &.{.{ .text = "ab\r\ncd" }}, "ab" },
        .{ &.{ .{ .text = "a\x1b[31m" }, .{ .text = "\x1b]0;t\x07b" } }, "ab" },
    };
    for (cases) |case| {
        screen.clear();
        const printed = Canvas.init(win).print(case[0], .{});
        var expected: [24]u8 = @splat(' ');
        @memcpy(expected[0..case[1].len], case[1]);
        try testing.expectEqualStrings(&expected, rowText(win, &buffer));
        try testing.expectEqual(@as(u16, @intCast(case[1].len)), printed.col);
    }
}

test "print matches vaxis for text without Hidden Runs" {
    var ours = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 6, .x_pixel = 0, .y_pixel = 0 });
    defer ours.deinit(testing.allocator);
    var theirs = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 6, .x_pixel = 0, .y_pixel = 0 });
    defer theirs.deinit(testing.allocator);
    const red: vaxis.Style = .{ .fg = .{ .index = 1 } };
    const link: vaxis.Cell.Hyperlink = .{ .uri = "https://example.invalid" };
    const cases = [_][]const vaxis.Segment{
        &.{.{ .text = "" }},
        &.{.{ .text = "abc", .style = red }},
        &.{.{ .text = "界界界界" }},
        &.{.{ .text = "abcd界" }},
        &.{.{ .text = "e\xcc\x81x\ty" }},
        &.{.{ .text = "one\ntwo" }},
        &.{.{ .text = "abcdefgh" }},
        &.{.{ .text = "a\xe2\x80\x8bb" }},
        &.{.{ .text = "\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbbx" }},
        &.{.{ .text = "\xe2\x80\x9cq\xe2\x80\x9d \xe2\x80\x94 \xc2\xa9" }},
        &.{ .{ .text = "ab", .style = red }, .{ .text = "c", .link = link }, .{ .text = "界d" } },
    };
    for (cases) |segments| for ([_]bool{ true, false }) |commit| {
        ours.clear();
        theirs.clear();
        const a = Canvas.init(headless(&ours)).print(segments, .{ .col_offset = 1, .commit = commit });
        const b = headless(&theirs).print(segments, .{ .col_offset = 1, .wrap = .none, .commit = commit });
        try testing.expectEqual(b, a);
        for (ours.buf, theirs.buf) |x, y| {
            try testing.expectEqualStrings(y.char.grapheme, x.char.grapheme);
            try testing.expectEqual(y.char.width, x.char.width);
            try testing.expectEqual(y.style, x.style);
            try testing.expectEqualStrings(y.link.uri, x.link.uri);
        }
    };
}

test "print restarts after a Hidden Run inside a row and at the edge" {
    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const canvas = Canvas.init(headless(&screen));
    var buffer: [64]u8 = undefined;
    const marked = canvas.print(&.{.{ .text = "a\x1b[31m\xcc\x81b" }}, .{});
    try testing.expectEqualStrings("ab  ", rowText(canvas.window, &buffer));
    try testing.expectEqual(@as(u16, 2), marked.col);
    screen.clear();
    const edge = canvas.print(&.{.{ .text = "abcd\x1b]0;" ++ "t" ** 100 ++ "\x07" }}, .{});
    try testing.expect(edge.overflow);
    try testing.expectEqualStrings("abcd", rowText(canvas.window, &buffer));
}
