//! Text from a File or from Bitbucket reaches the terminal only through this
//! module. `sanitize` filters a text once, where it enters the TUI model, so
//! layout, Markdown, Search, and paint read only visible text. The source
//! text keeps every byte: Comment anchors, Draft bodies, and External Edit
//! still see the original bytes.
//!
//! A Hidden Run is a run of source bytes that `bbr.terminal_text.Filter`
//! hides: control sequences, controls, and bidi controls. That filter holds
//! the one rule for the TUI and `bbr api`, and every function here reads it
//! through `Runs`.
//!
//! `Canvas` is the backstop: it paints and measures without Hidden Runs, so a
//! short string painted as is, such as a path or a status message, also puts
//! no control byte on screen.

const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const bbr = @import("bbr");

const rule = bbr.terminal_text;

/// A maximal run of `text` that the rule shows as it is, or one byte outside
/// valid UTF-8, which shows as U+FFFD.
const Run = union(enum) {
    text: []const u8,
    invalid,
};

/// The visible runs of a text, in source order. Plain text is one run.
const Runs = struct {
    text: []const u8,
    filter: rule.Filter,
    pending: ?rule.Scalar = null,
    /// The end of the last run. A gap before a run is a Hidden Run.
    end: usize = 0,
    /// The Hidden Runs passed so far.
    skipped: usize = 0,
    plain: bool,

    /// True when the last text run stopped at the limit of `next`. The next
    /// run then continues it when it starts where it ended.
    cut: bool = false,

    fn init(text: []const u8) Runs {
        return .{ .text = text, .filter = .init(text), .plain = rule.isPlain(text) };
    }

    /// Runs that read the text only as far as the caller asks, with no
    /// fast-path scan of the whole text.
    fn initLazy(text: []const u8) Runs {
        return .{ .text = text, .filter = .init(text), .plain = false };
    }

    /// The next run. A text run stops after at least `limit` bytes.
    fn next(self: *Runs, limit: usize) ?Run {
        self.cut = false;
        if (self.plain) {
            if (self.end == self.text.len) return null;
            self.end = self.text.len;
            return .{ .text = self.text };
        }
        const first = self.pending orelse self.filter.next() orelse {
            if (self.end != self.text.len) self.skipped += 1;
            self.end = self.text.len;
            return null;
        };
        self.pending = null;
        if (first.at != self.end) self.skipped += 1;
        self.end = first.end();
        if (first.code_point == null) return .invalid;
        while (true) {
            if (self.end - first.at >= limit) {
                self.cut = true;
                break;
            }
            self.end += self.filter.takePlain(limit - (self.end - first.at)).len;
            if (self.end - first.at >= limit) continue;
            const scalar = self.filter.next() orelse break;
            if (scalar.code_point == null or scalar.at != self.end) {
                self.pending = scalar;
                break;
            }
            self.end = scalar.end();
        }
        return .{ .text = self.text[first.at..self.end] };
    }
};

const replacement = "\u{fffd}";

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

    /// True when `visible` is `raw`.
    pub fn unchanged(self: Sanitized) bool {
        return self.visible.ptr == self.raw.ptr and self.visible.len == self.raw.len;
    }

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
    if (rule.isPlain(raw)) return .{ .raw = raw, .visible = raw };
    var visible: std.ArrayList(u8) = try .initCapacity(allocator, raw.len);
    errdefer visible.deinit(allocator);
    var pieces: std.ArrayList(Sanitized.Piece) = .empty;
    errdefer pieces.deinit(allocator);
    var runs: Runs = .init(raw);
    while (runs.next(std.math.maxInt(usize))) |run| {
        switch (run) {
            .invalid => {
                try pieces.append(allocator, .{ .visible = visible.items.len, .source = runs.end - 1, .replacement = true });
                try visible.appendSlice(allocator, replacement);
            },
            .text => |text| {
                try pieces.append(allocator, .{ .visible = visible.items.len, .source = runs.end - text.len });
                try visible.appendSlice(allocator, text);
            },
        }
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
    var total: usize = 0;
    var runs: Runs = .init(text);
    while (runs.next(std.math.maxInt(usize))) |run| total += vaxis.gwidth.gwidth(switch (run) {
        .text => |visible| visible,
        .invalid => replacement,
    }, method);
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
    /// The Hidden Runs that `print` skipped on this thread. Tests read it to
    /// prove that a paint path hands Canvas only visible text.
    pub threadlocal var skipped_runs: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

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

    /// `vaxis.Window.print` with `.wrap = .none` on the visible runs of
    /// each Segment. A byte outside valid UTF-8 paints U+FFFD. Plain text is
    /// one run, so it pays one vector scan and then walks graphemes as vaxis
    /// does.
    pub fn print(self: Canvas, segments: []const vaxis.Segment, opts: Options) vaxis.Window.PrintResult {
        var painter: Painter = .{ .window = self.window, .opts = opts, .col = opts.col_offset };
        const overflow = for (segments) |segment| {
            if (painter.segment(segment)) break true;
        } else false;
        return .{ .row = opts.row_offset, .col = painter.col, .overflow = overflow };
    }
};

/// The bytes that `Canvas.print` asks of `Runs` at a time. A row ends long
/// before a long line does, so paint decodes about one chunk past the edge.
const paint_chunk = 256;

/// The longest Segment that paint scans whole for the plain fast path.
const plain_scan_limit = 4096;

const Painter = struct {
    window: vaxis.Window,
    opts: Options,
    col: u16,

    /// Paint one Segment. True when it does not fit.
    fn segment(self: *Painter, seg: vaxis.Segment) bool {
        // A short plain Segment, the common case, pays one vector scan.
        if (seg.text.len <= plain_scan_limit and rule.isPlain(seg.text)) return self.graphemes(seg, seg.text, false) == null;
        var runs: Runs = .initLazy(seg.text);
        defer if (builtin.is_test) {
            Canvas.skipped_runs += runs.skipped;
        };
        // The last grapheme of a cut run, which the next chunk can extend.
        var held: []const u8 = "";
        while (runs.next(@max(paint_chunk, held.len))) |run| {
            const bytes = switch (run) {
                .invalid => replacement,
                .text => |text| if (held.len > 0 and held.ptr + held.len == text.ptr) held.ptr[0 .. held.len + text.len] else text,
            };
            if (held.len > 0 and bytes.ptr != held.ptr and self.graphemes(seg, held, false) == null) return true;
            held = self.graphemes(seg, bytes, runs.cut and run == .text) orelse return true;
        }
        return held.len > 0 and self.graphemes(seg, held, false) == null;
    }

    /// Paint the graphemes of `bytes`, except the last one when `hold` is
    /// set. Returns the held grapheme, or null when the row is full.
    fn graphemes(self: *Painter, seg: vaxis.Segment, bytes: []const u8, hold: bool) ?[]const u8 {
        const win = self.window;
        var iterator = vaxis.unicode.graphemeIterator(bytes);
        var current = iterator.next() orelse return "";
        while (true) {
            const following = iterator.next();
            if (following == null and hold) return current.bytes(bytes);
            if (self.col >= win.width) return null;
            const grapheme = current.bytes(bytes);
            if (std.mem.eql(u8, grapheme, "\n")) return null;
            const w = win.gwidth(grapheme);
            if (w != 0) {
                if (self.opts.commit) win.writeCell(self.col, self.opts.row_offset, .{
                    .char = .{ .grapheme = grapheme, .width = @intCast(w) },
                    .style = seg.style,
                    .link = seg.link,
                });
                self.col +|= w;
            }
            current = following orelse return "";
        }
    }
};

/// True when `sanitize` returns `text` unchanged.
pub fn isVisible(text: []const u8) bool {
    return rule.isPlain(text);
}

const testing = std.testing;

test "terminal text: sanitize, width, and print show what the rule cases show" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 8192, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const canvas = Canvas.init(headless(&screen));
    const buffer = try arena.allocator().alloc(u8, 4 * 8192);
    for (rule.rule_cases) |case| {
        errdefer std.debug.print("raw {any}\n", .{case[0][0..@min(case[0].len, 40)]});
        try testing.expectEqualStrings(case[1], (try sanitize(arena.allocator(), case[0])).visible);
        try testing.expectEqual(vaxis.gwidth.gwidth(case[1], .unicode), width(case[0]));
        screen.clear();
        const one_line = std.mem.indexOfScalar(u8, case[1], '\n') == null;
        const printed = canvas.print(&.{.{ .text = case[0] }}, .{});
        if (one_line) {
            try testing.expectEqual(vaxis.gwidth.gwidth(case[1], .unicode), printed.col);
            try testing.expectEqualStrings(case[1], std.mem.trimEnd(u8, rowText(canvas.window, buffer), " "));
        }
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
        .{ "C1\x9b31mred", "C1\u{fffd}31mred" },
        .{ "DEL\x7fx BEL\x07y\r", "DELx BELy" },
        .{ "ab\r\ncd", "ab\ncd" },
        .{ "OSC]0;pw\x1b", "OSC]0;pw" },
        .{ "a\x1b]0;x\ty\x07b\tc", "ab\tc" },
        .{ "a\x1b]0;\xff\x07b", "ab" },
        .{ "a\xffb", "a\u{fffd}b" },
        .{ "\xe9\x1b[31mx", "\u{fffd}x" },
        .{ "\xd0\x9b**bold**", "\xd0\x9b**bold**" },
        .{ "\x1b[m\x1b[m", "" },
        // Each byte of a cut scalar shows as U+FFFD, also a C1 byte.
        .{ "\xf0\x9f\x98", "\u{fffd}\u{fffd}\u{fffd}" },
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
        try testing.expectEqual(!isVisible(raw.items), text.pieces.len > 0 or text.visible.len != raw.items.len);
        for (text.visible) |byte| try testing.expect(byte >= 0x20 or byte == '\t' or byte == '\n');
        try testing.expect(isVisible(text.visible));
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

test "an unterminated string sequence hides only its introducer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try sanitize(arena.allocator(), "\x1b]0;" ** 8192);
    try testing.expectEqualStrings("]0;" ** 8192, text.visible);
    try testing.expectEqual(@as(usize, 8192), text.pieces.len);
}

test "terminal text: sanitize and width read 1 MiB of unterminated introducers in linear time" {
    const size = 1 << 20;
    const text = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(text);
    for (rule.linear_time_cases) |case| {
        const whole = rule.fillLinearTimeCase(text, case);
        errdefer std.debug.print("case {any} decoded {d}\n", .{ case, rule.decoded });
        const budget = rule.linear_time_budget * whole.len;
        // The Runs that sanitize and width read stop early here, so a
        // quadratic filter fails fast instead of running for minutes.
        rule.decoded = 0;
        var runs: Runs = .init(whole);
        while (runs.next(std.math.maxInt(usize))) |_| if (rule.decoded > budget) break;
        try testing.expect(rule.decoded <= budget);
        rule.decoded = 0;
        const sanitized = try sanitize(testing.allocator, whole);
        sanitized.deinit(testing.allocator);
        try testing.expect(rule.decoded <= budget);
        rule.decoded = 0;
        _ = width(whole);
        try testing.expect(rule.decoded <= budget);
    }
}

test "terminal text: print decodes a long line only up to the column edge" {
    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const canvas = Canvas.init(headless(&screen));
    const wide = "\u{754c}";
    const count = 300_000;
    const text = try testing.allocator.alloc(u8, 1 + wide.len * count);
    defer testing.allocator.free(text);
    for (0..count) |index| @memcpy(text[1 + index * wide.len ..][0..wide.len], wide);
    for ([_]u8{ '\r', 'x', 0x07 }) |lead| {
        text[0] = lead;
        const line = text;
        errdefer std.debug.print("lead {d} decoded {d}\n", .{ lead, rule.decoded });
        screen.clear();
        rule.decoded = 0;
        const printed = canvas.print(&.{.{ .text = line }}, .{});
        try testing.expect(printed.overflow);
        try testing.expect(rule.decoded <= 1024);
    }
}

test "terminal text: print gives an invalid byte before a mark the columns of sanitize" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var direct = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    defer direct.deinit(testing.allocator);
    var filtered = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    defer filtered.deinit(testing.allocator);
    const raw = "\xff\u{0301}b";
    const visible = (try sanitize(arena.allocator(), raw)).visible;
    try testing.expectEqualStrings("\u{fffd}\u{0301}b", visible);
    const a = Canvas.init(headless(&direct)).print(&.{.{ .text = raw }}, .{});
    const b = Canvas.init(headless(&filtered)).print(&.{.{ .text = visible }}, .{});
    try testing.expectEqual(b, a);
    try testing.expectEqual(width(visible), width(raw));
    // Canvas has no memory for the cluster U+FFFD U+0301, so the mark goes.
    try testing.expectEqualStrings("\u{fffd}", direct.buf[0].char.grapheme);
    try testing.expectEqualStrings("\u{fffd}\u{0301}", filtered.buf[0].char.grapheme);
    try testing.expectEqualStrings("b", direct.buf[1].char.grapheme);
}

test "terminal text: print in chunks paints as vaxis paints the visible text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ours = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 1200, .x_pixel = 0, .y_pixel = 0 });
    defer ours.deinit(testing.allocator);
    var theirs = try vaxis.Screen.init(testing.allocator, .{ .rows = 1, .cols = 1200, .x_pixel = 0, .y_pixel = 0 });
    defer theirs.deinit(testing.allocator);
    // Marks, joiners, and flags make graphemes that cross a chunk edge. A
    // Hidden Run splits a grapheme on Canvas, so each one here comes before
    // a letter.
    const pieces = [_][]const u8{ "a", "ab", "\u{754c}", "\u{0301}", "\u{0301}\u{0302}", "\u{1f469}\u{200d}\u{1f4bb}", "\u{1f1e9}", "\u{1f1ea}", "\t", "\ra", "\x1b[31ma", "\x1b]0;t\x07a", "\u{9b}1ma", "\u{202e}a", "x" ** 61, "\u{754c}" ** 37, "\u{0301}" ** 200 };
    var prng = std.Random.DefaultPrng.init(0xc4a7_2026);
    const random = prng.random();
    for (0..400) |_| {
        var raw: std.ArrayList(u8) = .empty;
        try raw.append(a, '\r');
        for (0..random.uintLessThan(usize, 60)) |_| try raw.appendSlice(a, pieces[random.uintLessThan(usize, pieces.len)]);
        const visible = (try sanitize(a, raw.items)).visible;
        errdefer std.debug.print("raw {any}\n", .{raw.items});
        ours.clear();
        theirs.clear();
        const got = Canvas.init(headless(&ours)).print(&.{.{ .text = raw.items }}, .{});
        const want = headless(&theirs).print(&.{.{ .text = visible }}, .{ .wrap = .none });
        try testing.expectEqual(want.col, got.col);
        for (theirs.buf, ours.buf) |x, y| {
            try testing.expectEqualStrings(x.char.grapheme, y.char.grapheme);
            try testing.expectEqual(x.char.width, y.char.width);
        }
    }
}

test "width skips Hidden Runs and keeps visible text" {
    try testing.expectEqual(@as(usize, 8), width("CLR\x1b[2Jafter"));
    try testing.expectEqual(@as(usize, 8), width("OSC\x1b]0;pwned\x07after"));
    try testing.expectEqual(@as(usize, 11), width("BIDI\xe2\x80\xaeevil\xe2\x80\xacend"));
    try testing.expectEqual(@as(usize, 5), width("C1\xc2\x9b31mred"));
    try testing.expectEqual(vaxis.gwidth.gwidth("a\u{fffd}b\u{fffd}31m", .unicode), width("a\xffb\x9b31m"));
    try testing.expectEqual(@as(usize, 8), width("OSC]0;pw\x1b"));
    try testing.expectEqual(@as(usize, 4), width("界e\xcc\x81!"));
    try testing.expectEqual(vaxis.gwidth.gwidth("plain ‘quote’ ©", .unicode), width("plain ‘quote’ ©"));
}

test "only a hidden code point or invalid UTF-8 leaves the fast path" {
    for ([_][]const u8{ "plain", "a\tb\n", "\xe2\x80\x9cquoted\xe2\x80\x9d \xe2\x80\x94 \xe2\x80\xa6", "\xc2\xa0\xc2\xa9 Gr\xc3\xbc\xc3\x9fe", "\xe7\x95\x8c\xe2\x81\xa5" }) |text| {
        try testing.expect(isVisible(text));
    }
    for ([_][]const u8{ "\x1b", "\x7f", "a\xc2\x9b", "a\xe2\x80\xae", "\xe2\x81\xa9", "\x9b", "\xc2", "\xe2\x80", "\r" }) |text| {
        try testing.expect(!isVisible(text));
    }
    // Long inputs cross the vector chunks and the scalar tail.
    const pad = "a" ** 40;
    try testing.expect(isVisible(pad ++ "\xe2\x80\x9cq\xe2\x80\x9d" ++ pad));
    try testing.expect(isVisible(pad ++ pad ++ "\t\n"));
    for ([_][]const u8{ pad ++ "\x1b", "a" ** 15 ++ "\xc2\x9b", "a" ** 14 ++ "\xe2\x80\xae", "a" ** 31 ++ "\xe2\x81\xa6", pad ++ "\x9b" ++ pad }) |text| {
        try testing.expect(!isVisible(text));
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
        const skipped = Canvas.skipped_runs;
        const printed = Canvas.init(win).print(case[0], .{});
        try testing.expect(Canvas.skipped_runs > skipped);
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
    // Overflow counts visible text only, as vaxis does for the visible text.
    const edge = canvas.print(&.{.{ .text = "abcd\x1b]0;" ++ "t" ** 100 ++ "\x07" }}, .{});
    try testing.expect(!edge.overflow);
    try testing.expectEqualStrings("abcd", rowText(canvas.window, &buffer));
    screen.clear();
    const past = canvas.print(&.{.{ .text = "abcd\x1b]0;" ++ "t" ** 100 ++ "\x07e" }}, .{});
    try testing.expect(past.overflow);
    try testing.expectEqualStrings("abcd", rowText(canvas.window, &buffer));
}
