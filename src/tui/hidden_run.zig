//! The Hidden Run parser, without terminal or paint code, so Markdown
//! parsing and paint read the same runs. `terminal_text.zig` paints and
//! measures with it.

const std = @import("std");

/// A string sequence longer than this hides only its introducer.
const max_string_len = 4096;

/// The byte length of the Hidden Run at the start of `text`, or 0.
/// The first byte decides most text, so hot loops skip the call for it.
pub inline fn runLen(text: []const u8) usize {
    if (text.len == 0 or !mayStart(text[0])) return 0;
    return hiddenRun(text);
}

/// False when no Hidden Run can start with `byte`.
inline fn mayStart(byte: u8) bool {
    return byte < 0x20 or (byte >= 0x7f and byte <= 0x9f) or byte == 0xc2 or byte == 0xe2;
}

fn hiddenRun(text: []const u8) usize {
    const first = text[0..@min(text.len, 1)];
    if (first.len == 0) return 0;
    switch (first[0]) {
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
        0xc2 => {
            const code = byteAt(text, 1);
            return switch (code) {
                0x9b => csi(text, 2),
                0x9d => string(text, 2, true),
                0x90, 0x98, 0x9e, 0x9f => string(text, 2, false),
                0x80...0x8f, 0x91...0x97, 0x99...0x9a, 0x9c => 2,
                else => 0,
            };
        },
        0xe2 => {
            const second = byteAt(text, 1);
            const third = byteAt(text, 2);
            const bidi = (second == 0x80 and third >= 0xaa and third <= 0xae) or (second == 0x81 and third >= 0xa6 and third <= 0xa9);
            return if (bidi) 3 else 0;
        },
        else => return 0,
    }
}

/// The byte length of the UTF-8 scalar at the start of `text`, or 1 for an
/// invalid byte, so a walk never steps over the start of a Hidden Run.
pub fn scalarLen(text: []const u8) usize {
    const len: usize = switch (text[0]) {
        0xc2...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf4 => 4,
        else => 1,
    };
    return if (len <= text.len and std.unicode.utf8ValidateSlice(text[0..len])) len else 1;
}

pub fn byteAt(text: []const u8, index: usize) u8 {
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
