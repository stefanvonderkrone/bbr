const std = @import("std");
const zig_packages = @import("zig_packages");

const notices = @embedFile("third_party_notices");

test "THIRD_PARTY_NOTICES holds the licence of each Zig package once" {
    inline for (zig_packages.names, zig_packages.hashes) |name, hash| {
        const licence = std.mem.trim(u8, @embedFile("licence_" ++ name), " \t\r\n");
        const header = name ++ " Zig package\nSource: build.zig.zon hash " ++ hash ++ "\n";
        try std.testing.expectEqual(1, std.mem.count(u8, notices, header));
        try std.testing.expectEqual(1, std.mem.count(u8, notices, licence));
    }
}
