const std = @import("std");
const zig_packages = @import("zig_packages");

const notices = @embedFile("third_party_notices");

fn licence(comptime index: usize) []const u8 {
    return std.mem.trim(u8, @embedFile(std.fmt.comptimePrint("licence_{d}", .{index})), " \t\r\n");
}

/// The part of the notices from the header of `name` to the next Zig package header.
fn section(name: []const u8, hash: []const u8) ![]const u8 {
    const header = try std.fmt.allocPrint(std.testing.allocator, "{s} Zig package\nSource: build.zig.zon hash {s}\n", .{ name, hash });
    defer std.testing.allocator.free(header);
    try std.testing.expectEqual(1, std.mem.count(u8, notices, header));
    const start = std.mem.indexOf(u8, notices, header).? + header.len;
    const end = std.mem.indexOfPos(u8, notices, start, " Zig package\nSource: ") orelse notices.len;
    return notices[start..end];
}

test "THIRD_PARTY_NOTICES holds each licence file of a Zig package once in its section" {
    inline for (zig_packages.files, zig_packages.packages, 0..) |file, package, index| {
        const part = try section(zig_packages.names[package], zig_packages.hashes[package]);
        try std.testing.expectEqual(1, std.mem.count(u8, part, "File: " ++ file ++ "\n\n" ++ comptime licence(index)));
        try std.testing.expectEqual(1, std.mem.count(u8, notices, comptime licence(index)));
    }
}

test "each vendored licence file matches its checksum" {
    inline for (zig_packages.sha256, 0..) |expected, index| {
        if (expected.len == 0) continue;
        const Sha256 = std.crypto.hash.sha2.Sha256;
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(@embedFile(std.fmt.comptimePrint("licence_{d}", .{index})), &digest, .{});
        try std.testing.expectEqualStrings(expected, &std.fmt.bytesToHex(digest, .lower));
    }
}
