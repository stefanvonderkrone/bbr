//! Executable setup for the Embedded GrammarLibraries. The caller owns the loader and its path arena.

const std = @import("std");
const bbr = @import("bbr");
const libraries = @import("grammar_libraries.zig");
const BuiltInGrammar = @import("grammar_match.zig").BuiltInGrammar;

pub const delivery = @import("grammar_delivery").delivery;

pub const table: libraries.Table = if (delivery == .embedded) entries: {
    const mapped = @import("grammar_library_table.zig").byGrammar(@import("grammar_libraries"));
    var result: libraries.Table = undefined;
    for (std.meta.tags(BuiltInGrammar)) |grammar| {
        const entry = mapped.get(grammar);
        if (!std.mem.eql(u8, grammar.entry().symbol, "tree_sitter_" ++ entry.name))
            @compileError("GrammarLibrary symbol differs from the BuiltInGrammar manifest");
        result.set(grammar, .{
            .name = entry.name,
            .file_name = entry.file_name,
            .size = entry.size,
            .sha256 = entry.sha256,
            .compressed = entry.compressed,
        });
    }
    break :entries result;
} else undefined;

pub const build_id: libraries.BuildId = if (delivery == .embedded) libraries.buildId(&table) else undefined;

/// `paths` must outlive the loader. This reads paths but creates no folder or loader task.
pub fn init(gpa: std.mem.Allocator, paths: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, diagnostic: bbr.diagnostics.Handle) !libraries.GrammarLibraries {
    const generated = @import("grammar_libraries");
    const cache_home = try bbr.xdg.cacheHome(paths, env);
    const store = if (cache_home) |home|
        try std.fs.path.join(paths, &.{ home, "bbr", "grammar-libraries", generated.target_name })
    else
        null;
    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const package = if (std.process.executableDirPath(io, &exe_buffer)) |exe_len|
        try std.fs.path.resolve(paths, &.{ exe_buffer[0..exe_len], "..", "lib", "bbr", "grammar-libraries", generated.target_name })
    else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => unknown: {
            _ = diagnostic.failure(.read, .{ .zig = err }, @src());
            break :unknown null;
        },
    };
    return libraries.GrammarLibraries.init(gpa, io, &table, libraries.native(), .{
        .package = package,
        .store = store,
        .temp_root = bbr.xdg.tempRoot(io, env),
        .target_name = generated.target_name,
        .build_id = build_id,
    }, diagnostic);
}
