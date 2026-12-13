//! Maps the Embedded GrammarLibraries of the generated `grammar_libraries` module to BuiltInGrammars.
//! An `embedded` build gets that module from `tools/pack_grammar_libraries.zig`.

const std = @import("std");
const BuiltInGrammar = @import("grammar_match.zig").BuiltInGrammar;

const grammar_count = std.meta.tags(BuiltInGrammar).len;

/// Why the generated entries do not name each BuiltInGrammar exactly once.
pub const Mismatch = union(enum) {
    missing: BuiltInGrammar,
    duplicate: BuiltInGrammar,
    unknown: []const u8,
};

/// Sets `order[g]` to the index of the name of BuiltInGrammar `g` in `names`.
pub fn match(names: []const []const u8, order: *[grammar_count]usize) ?Mismatch {
    var seen: std.EnumSet(BuiltInGrammar) = .initEmpty();
    for (names, 0..) |name, index| {
        const grammar = std.meta.stringToEnum(BuiltInGrammar, name) orelse return .{ .unknown = name };
        if (seen.contains(grammar)) return .{ .duplicate = grammar };
        seen.insert(grammar);
        order[@intFromEnum(grammar)] = index;
    }
    var missing = seen.complement().iterator();
    if (missing.next()) |grammar| return .{ .missing = grammar };
    return null;
}

/// `generated` is the `grammar_libraries` module. A missing, duplicate, or unknown name is a compile error.
pub fn byGrammar(comptime generated: type) std.EnumArray(BuiltInGrammar, *const generated.EmbeddedGrammarLibrary) {
    return comptime table: {
        @setEvalBranchQuota(100 * grammar_count * grammar_count);
        var names: [generated.entries.len][]const u8 = undefined;
        for (generated.entries, &names) |entry, *name| name.* = entry.name;
        var order: [grammar_count]usize = undefined;
        if (match(&names, &order)) |mismatch| switch (mismatch) {
            .missing => |grammar| @compileError("grammar_libraries has no entry for BuiltInGrammar " ++ @tagName(grammar)),
            .duplicate => |grammar| @compileError("grammar_libraries has two entries for BuiltInGrammar " ++ @tagName(grammar)),
            .unknown => |name| @compileError("grammar_libraries has an entry " ++ name ++ " that is no BuiltInGrammar"),
        };
        var table: std.EnumArray(BuiltInGrammar, *const generated.EmbeddedGrammarLibrary) = undefined;
        for (order, 0..) |index, ordinal| table.set(@enumFromInt(ordinal), &generated.entries[index]);
        break :table table;
    };
}

fn expectMatch(names: []const []const u8) !?Mismatch {
    var order: [grammar_count]usize = undefined;
    const mismatch = match(names, &order) orelse {
        for (order, 0..) |index, ordinal| try std.testing.expectEqualStrings(@tagName(@as(BuiltInGrammar, @enumFromInt(ordinal))), names[index]);
        return null;
    };
    return mismatch;
}

test "M33 table maps each BuiltInGrammar to its entry in any order" {
    var names: [grammar_count][]const u8 = undefined;
    for (std.meta.tags(BuiltInGrammar), 0..) |grammar, index| names[grammar_count - 1 - index] = @tagName(grammar);
    try std.testing.expectEqual(null, try expectMatch(&names));
}

test "M33 table names a missing, duplicate, or unknown entry" {
    var names: [grammar_count][]const u8 = undefined;
    for (std.meta.tags(BuiltInGrammar), &names) |grammar, *name| name.* = @tagName(grammar);
    try std.testing.expectEqual(Mismatch{ .missing = .sql }, (try expectMatch(names[0..@intFromEnum(BuiltInGrammar.sql)])).?);

    var duplicate = names;
    duplicate[@intFromEnum(BuiltInGrammar.sql)] = "json";
    try std.testing.expectEqual(Mismatch{ .duplicate = .json }, (try expectMatch(&duplicate)).?);

    const unknown = names ++ [_][]const u8{"cobol"};
    const mismatch = (try expectMatch(&unknown)).?;
    try std.testing.expectEqualStrings("cobol", mismatch.unknown);
}

test "M33 table maps a generated module at comptime" {
    const generated = struct {
        pub const EmbeddedGrammarLibrary = struct { name: []const u8 };
        pub const entries = entries: {
            var all: [grammar_count]EmbeddedGrammarLibrary = undefined;
            for (std.meta.tags(BuiltInGrammar), &all) |grammar, *entry| entry.* = .{ .name = @tagName(grammar) };
            break :entries all;
        };
    };
    const table = byGrammar(generated);
    try std.testing.expectEqualStrings("c_sharp", table.get(.c_sharp).name);
    try std.testing.expectEqual(&generated.entries[@intFromEnum(BuiltInGrammar.sql)], table.get(.sql));
}

test "M33 table maps the generated GrammarLibraries of an embedded build" {
    if (@import("grammar_delivery").delivery == .linked) return error.SkipZigTest;
    const generated = @import("grammar_libraries");
    const table = byGrammar(generated);
    for (std.meta.tags(BuiltInGrammar)) |grammar| {
        const entry = table.get(grammar);
        try std.testing.expectEqualStrings(@tagName(grammar), entry.name);
        const prefix = try std.fmt.allocPrint(std.testing.allocator, "bbr-grammar-{s}-{x}.", .{ entry.name, entry.sha256[0..8] });
        defer std.testing.allocator.free(prefix);
        try std.testing.expect(std.mem.startsWith(u8, entry.file_name, prefix));
        try std.testing.expect(entry.size > 0);
        try std.testing.expect(std.mem.startsWith(u8, entry.compressed, &.{ 0xFD, '7', 'z', 'X', 'Z', 0x00 }));
    }
}
