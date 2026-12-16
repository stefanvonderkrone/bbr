//! Compresses one file into one xz stream with the liblzma encoder of the pinned XZ Utils package.
//! Usage: xz_pack <input> <output> [<expected SHA-256 of the output in hex>]
//! The settings are the ones of the M33 SPEC section "Compression with xz". The tool reads no environment variable.

const std = @import("std");
const c = @cImport({
    @cDefine("LZMA_API_STATIC", "1");
    @cInclude("lzma.h");
});

const dictionary_size = 16 << 20;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) std.process.fatal("usage: xz_pack <input> <output> [<expected sha256>]", .{});
    const cwd = std.Io.Dir.cwd();
    const input = cwd.readFileAlloc(io, args[1], arena, .unlimited) catch |err|
        std.process.fatal("xz_pack: cannot read {s}: {s}", .{ args[1], @errorName(err) });
    const output = try compress(arena, input);
    cwd.writeFile(io, .{ .sub_path = args[2], .data = output }) catch |err|
        std.process.fatal("xz_pack: cannot write {s}: {s}", .{ args[2], @errorName(err) });
    if (args.len == 4) {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(output, &digest, .{});
        const actual = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &actual, args[3])) std.process.fatal(
            "xz_pack: the stream of {s} has SHA-256 {s}, but build.zig pins {s}. The encoder or its settings changed.",
            .{ args[1], &actual, args[3] },
        );
    }
}

fn compress(arena: std.mem.Allocator, input: []const u8) ![]u8 {
    var options: c.lzma_options_lzma = undefined;
    if (c.lzma_lzma_preset(&options, 9 | c.LZMA_PRESET_EXTREME) != 0) std.process.fatal("xz_pack: liblzma has no preset 9e", .{});
    options.dict_size = dictionary_size;
    var filters = [_]c.lzma_filter{
        .{ .id = c.LZMA_FILTER_LZMA2, .options = &options },
        .{ .id = c.LZMA_VLI_UNKNOWN, .options = null },
    };
    var stream = std.mem.zeroes(c.lzma_stream);
    const init_status = c.lzma_stream_encoder(&stream, &filters, c.LZMA_CHECK_NONE);
    if (init_status != c.LZMA_OK) std.process.fatal("xz_pack: lzma_stream_encoder returned {d}", .{init_status});
    defer c.lzma_end(&stream);

    var output: std.ArrayList(u8) = .empty;
    stream.next_in = input.ptr;
    stream.avail_in = input.len;
    while (true) {
        const free = try output.addManyAsSlice(arena, 1 << 16);
        stream.next_out = free.ptr;
        stream.avail_out = free.len;
        const status = c.lzma_code(&stream, c.LZMA_FINISH);
        output.shrinkRetainingCapacity(output.items.len - stream.avail_out);
        switch (status) {
            c.LZMA_OK => continue,
            c.LZMA_STREAM_END => return output.items,
            else => std.process.fatal("xz_pack: lzma_code returned {d}", .{status}),
        }
    }
}
