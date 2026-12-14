//! Writes an xz stream whose LZMA2 chunks store the bytes uncompressed.
//! `zig build test` compiles no xz encoder, so tests make the streams of their fixture GrammarLibraries with this.

const std = @import("std");

/// Returns one xz stream with one block, one LZMA2 filter, and no check. The caller owns the bytes.
pub fn write(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    const crc = std.hash.Crc32.hash;
    const stream_flags = [2]u8{ 0, 0 };

    try w.writeAll(&[_]u8{ 0xFD, '7', 'z', 'X', 'Z', 0x00 } ++ stream_flags);
    try w.writeInt(u32, crc(&stream_flags), .little);

    // Size byte 2 means 12 header bytes: flags 0 (one filter), LZMA2 id 0x21, one property byte, padding, CRC32.
    const block_header = [8]u8{ 2, 0, 0x21, 1, 0, 0, 0, 0 };
    try w.writeAll(&block_header);
    try w.writeInt(u32, crc(&block_header), .little);

    const chunk_max = 1 << 16;
    var packed_size: u64 = 1;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const chunk = bytes[offset..@min(bytes.len, offset + chunk_max)];
        // 0x01 resets the dictionary for the first chunk. 0x02 continues it.
        try w.writeByte(if (offset == 0) 0x01 else 0x02);
        try w.writeInt(u16, @intCast(chunk.len - 1), .big);
        try w.writeAll(chunk);
        packed_size += 3 + chunk.len;
        offset += chunk.len;
    }
    try w.writeByte(0x00);
    const unpadded_size = block_header.len + 4 + packed_size;
    try w.splatByteAll(0, padding(unpadded_size));

    const index_start = out.written().len;
    try w.writeAll(&.{ 0x00, 0x01 });
    try w.writeUleb128(unpadded_size);
    try w.writeUleb128(bytes.len);
    try w.splatByteAll(0, padding(out.written().len - index_start));
    try w.writeInt(u32, crc(out.written()[index_start..]), .little);
    const index_size = out.written().len - index_start;

    var footer: [6]u8 = undefined;
    std.mem.writeInt(u32, footer[0..4], @intCast(index_size / 4 - 1), .little);
    footer[4..6].* = stream_flags;
    try w.writeInt(u32, crc(&footer), .little);
    try w.writeAll(&footer ++ [2]u8{ 'Y', 'Z' });
    return out.toOwnedSlice();
}

fn padding(size: u64) usize {
    return @intCast((4 - size % 4) % 4);
}

fn decode(gpa: std.mem.Allocator, stream: []const u8) ![]u8 {
    var input: std.Io.Reader = .fixed(stream);
    var decompress = try std.compress.xz.Decompress.init(&input, gpa, &.{});
    defer decompress.deinit();
    return decompress.reader.allocRemaining(gpa, .unlimited);
}

test "M33 stored xz stream decodes to its input" {
    const gpa = std.testing.allocator;
    const large = try gpa.alloc(u8, 3 * 65536 + 17);
    defer gpa.free(large);
    for (large, 0..) |*byte, index| byte.* = @truncate(index * 7);
    for ([_][]const u8{ "", "a", large[0..65536], large }) |bytes| {
        const stream = try write(gpa, bytes);
        defer gpa.free(stream);
        const decoded = try decode(gpa, stream);
        defer gpa.free(decoded);
        try std.testing.expectEqualSlices(u8, bytes, decoded);
    }
}
