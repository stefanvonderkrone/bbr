//! Text from Bitbucket, filtered so it cannot drive the terminal.

const std = @import("std");

/// Write the first line of a block. It filters the text as a block before it
/// stops at the first LF.
pub fn writeFirstLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var it: Text = .init(text);
    while (it.next()) |c| {
        if (c == '\n') return;
        try writer.printUnicodeCodepoint(c);
    }
}

/// Write a one-line field. It deletes what `Text` deletes, and LF too.
pub fn writeLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var it: Text = .init(text);
    while (it.next()) |c| if (c != '\n') try writer.printUnicodeCodepoint(c);
}

/// Write a block. It keeps LF and deletes what `Text` deletes.
pub fn writeBlock(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var it: Text = .init(text);
    while (it.next()) |c| try writer.printUnicodeCodepoint(c);
}

/// Write the nonempty lines of a block joined with one space.
pub fn writeJoinedLines(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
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
