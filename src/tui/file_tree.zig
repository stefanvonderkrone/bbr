//! Deterministic, terminal-independent compacted File Tree projection.

const std = @import("std");
const bbr = @import("bbr");
const buffer_mod = @import("buffer.zig");
const CellMetrics = @import("cell_metrics.zig").CellMetrics;

pub const Identity = union(enum) {
    /// The "All Files" entry that leads the File Tree while the Comment
    /// Overview shows.
    root,
    directory: []const u8,
    file: usize,

    pub fn eql(a: Identity, b: Identity) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .root => true,
            .directory => |path| std.mem.eql(u8, path, b.directory),
            .file => |index| index == b.file,
        };
    }
};

pub const root_label = "All Files";
/// The File Read State of one File, index-aligned with `Diff.files`. A null
/// fingerprint marks an unverifiable File, which is never read.
pub const FileReadEntry = struct {
    fingerprint: ?bbr.review.FileReviewFingerprint = null,
    read: bool = false,
};

pub const Entry = struct {
    identity: Identity,
    parent: ?Identity,
    depth: usize,
    label: []const u8,
    expanded: bool = false,
    active: bool = false,
    active_descendant: bool = false,
    unread: bool = false,
    status: ?bbr.diff.FileStatus = null,
    comments: usize = 0,
    drafts: usize = 0,
    tally: []const u8 = "",
    tally_width: usize = 0,
};

pub const Projection = struct {
    entries: []const Entry = &.{},
    cursor: usize = 0,
    scroll: usize = 0,
    viewport: usize = 0,
};

const Node = struct {
    kind: enum { root, directory, file },
    path: []const u8,
    file_index: usize = 0,
    parent: ?usize,
    children: std.ArrayList(usize) = .empty,
    /// A Directory is unread while any File below it is unread, also when it is collapsed.
    unread: bool = false,
};

pub fn build(
    allocator: std.mem.Allocator,
    diff: bbr.diff.Diff,
    tallies: []const buffer_mod.FileTally,
    reads: []const FileReadEntry,
    collapsed: []const []const u8,
    active_file: ?usize,
    content_width: usize,
    viewport: usize,
    wanted_cursor: ?Identity,
    wanted_scroll: usize,
    metrics: CellMetrics,
    root_entry: bool,
) !Projection {
    const nodes = try sortedNodes(allocator, diff);

    var index = nodes.items.len;
    while (index > 1) {
        index -= 1;
        const node = &nodes.items[index];
        if (node.kind == .file) node.unread = !reads[node.file_index].read;
        if (node.unread) nodes.items[node.parent.?].unread = true;
    }

    var entries: std.ArrayList(Entry) = .empty;
    if (root_entry) {
        var comments: usize = 0;
        var drafts: usize = 0;
        for (tallies) |file_tally| {
            comments += file_tally.comments;
            drafts += file_tally.drafts;
        }
        const tally = try makeTally(allocator, comments, drafts);
        try entries.append(allocator, .{
            .identity = .root,
            .parent = null,
            .depth = 0,
            .label = try truncate(allocator, root_label, content_width -| 3 -| metrics.width(tally), metrics),
            .comments = comments,
            .drafts = drafts,
            .tally = tally,
            .tally_width = metrics.width(tally),
        });
    }
    for (nodes.items[0].children.items) |child| try emit(allocator, &nodes, child, null, 0, diff, tallies, collapsed, active_file, content_width, metrics, &entries);

    var cursor: usize = 0;
    if (wanted_cursor) |wanted| cursor = findVisible(entries.items, wanted) orelse nearestVisibleAncestor(entries.items, diff, wanted) orelse 0;
    if (entries.items.len > 0) cursor = @min(cursor, entries.items.len - 1);
    var scroll = wanted_scroll;
    const max_scroll = entries.items.len -| viewport;
    scroll = @min(scroll, max_scroll);
    if (cursor < scroll) scroll = cursor;
    if (viewport > 0 and cursor >= scroll + viewport) scroll = cursor + 1 - viewport;
    return .{ .entries = try entries.toOwnedSlice(allocator), .cursor = cursor, .scroll = scroll, .viewport = viewport };
}

fn sortedNodes(allocator: std.mem.Allocator, diff: bbr.diff.Diff) !std.ArrayList(Node) {
    var nodes: std.ArrayList(Node) = .empty;
    try nodes.append(allocator, .{ .kind = .root, .path = "", .parent = null });
    for (diff.files, 0..) |file, file_index| try insertFile(allocator, &nodes, file.displayPath(), file_index);
    sortChildren(&nodes, 0);
    return nodes;
}

/// The File indices in File Tree order. Collapsed Directories do not change it.
pub fn fileOrder(allocator: std.mem.Allocator, diff: bbr.diff.Diff) ![]usize {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const nodes = try sortedNodes(scratch.allocator(), diff);
    var order: std.ArrayList(usize) = try .initCapacity(allocator, diff.files.len);
    appendFiles(nodes.items, 0, &order);
    return order.toOwnedSlice(allocator);
}

fn appendFiles(nodes: []const Node, index: usize, order: *std.ArrayList(usize)) void {
    const node = nodes[index];
    if (node.kind == .file) return order.appendAssumeCapacity(node.file_index);
    for (node.children.items) |child| appendFiles(nodes, child, order);
}

fn insertFile(allocator: std.mem.Allocator, nodes: *std.ArrayList(Node), path: []const u8, file_index: usize) !void {
    var parent: usize = 0;
    var segment_start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, segment_start, '/')) |slash| {
        if (slash > segment_start) {
            const directory_path = path[0..slash];
            parent = try findOrAddDirectory(allocator, nodes, parent, directory_path);
        }
        segment_start = slash + 1;
    }
    try nodes.append(allocator, .{ .kind = .file, .path = path, .file_index = file_index, .parent = parent });
    try nodes.items[parent].children.append(allocator, nodes.items.len - 1);
}

fn findOrAddDirectory(allocator: std.mem.Allocator, nodes: *std.ArrayList(Node), parent: usize, path: []const u8) !usize {
    for (nodes.items[parent].children.items) |child| {
        const node = nodes.items[child];
        if (node.kind == .directory and std.mem.eql(u8, node.path, path)) return child;
    }
    try nodes.append(allocator, .{ .kind = .directory, .path = path, .parent = parent });
    const index = nodes.items.len - 1;
    try nodes.items[parent].children.append(allocator, index);
    return index;
}

fn sortChildren(nodes: *std.ArrayList(Node), parent: usize) void {
    const children = nodes.items[parent].children.items;
    var i: usize = 1;
    while (i < children.len) : (i += 1) {
        var j = i;
        while (j > 0 and less(nodes.items[children[j]], nodes.items[children[j - 1]])) : (j -= 1) std.mem.swap(usize, &children[j], &children[j - 1]);
    }
    for (children) |child| if (nodes.items[child].kind == .directory) sortChildren(nodes, child);
}

fn less(a: Node, b: Node) bool {
    const order = std.mem.order(u8, a.path, b.path);
    if (order == .eq) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
    return order == .lt;
}

fn emit(
    allocator: std.mem.Allocator,
    nodes: *const std.ArrayList(Node),
    start_index: usize,
    parent_identity: ?Identity,
    depth: usize,
    diff: bbr.diff.Diff,
    tallies: []const buffer_mod.FileTally,
    collapsed: []const []const u8,
    active_file: ?usize,
    content_width: usize,
    metrics: CellMetrics,
    entries: *std.ArrayList(Entry),
) !void {
    const start = nodes.items[start_index];
    if (start.kind == .file) {
        const file = diff.files[start.file_index];
        const file_tally = tallies[start.file_index];
        const tally = try makeTally(allocator, file_tally.comments, file_tally.drafts);
        const fixed = 3 + metrics.width(tally);
        const indent = @min(depth * 2, content_width -| fixed);
        const available = content_width -| fixed -| indent;
        try entries.append(allocator, .{
            .identity = .{ .file = start.file_index },
            .parent = parent_identity,
            .depth = indent / 2,
            .label = try truncate(allocator, leaf(start.path), available, metrics),
            .active = active_file != null and active_file.? == start.file_index,
            .unread = start.unread,
            .status = file.status,
            .comments = file_tally.comments,
            .drafts = file_tally.drafts,
            .tally = tally,
            .tally_width = metrics.width(tally),
        });
        return;
    }

    var end_index = start_index;
    while (nodes.items[end_index].children.items.len == 1) {
        const child = nodes.items[nodes.items[end_index].children.items[0]];
        if (child.kind != .directory) break;
        end_index = nodes.items[end_index].children.items[0];
    }
    const end = nodes.items[end_index];
    const identity: Identity = .{ .directory = end.path };
    const expanded = !containsPath(collapsed, end.path);
    const parent_path = if (parent_identity) |parent| switch (parent) {
        .directory => |path| path,
        .root, .file => "",
    } else "";
    const relative = if (parent_path.len == 0) end.path else end.path[@min(end.path.len, parent_path.len + 1)..];
    const prefix = @min(depth * 2 + 2, content_width);
    const directory_label = try std.fmt.allocPrint(allocator, "{s}/", .{relative});
    try entries.append(allocator, .{
        .identity = identity,
        .parent = parent_identity,
        .depth = @min(depth, (content_width -| 2) / 2),
        .label = try truncate(allocator, directory_label, content_width -| prefix, metrics),
        .expanded = expanded,
        .unread = end.unread,
        .active_descendant = if (active_file) |index| pathDescends(diff.files[index].displayPath(), end.path) else false,
    });
    if (!expanded) return;
    for (end.children.items) |child| try emit(allocator, nodes, child, identity, depth + 1, diff, tallies, collapsed, active_file, content_width, metrics, entries);
}

fn truncate(allocator: std.mem.Allocator, text: []const u8, width: usize, metrics: CellMetrics) ![]const u8 {
    if (metrics.width(text) <= width) return text;
    if (width == 0) return "";
    if (width == 1) return "…";
    var used: usize = 0;
    var byte_end: usize = 0;
    while (byte_end < text.len) {
        const measurement = metrics.next(text[byte_end..]);
        if (used + measurement.cell_width > width - 1) break;
        used += measurement.cell_width;
        byte_end += measurement.byte_len;
    }
    return std.fmt.allocPrint(allocator, "{s}…", .{text[0..byte_end]});
}

fn makeTally(allocator: std.mem.Allocator, comments: usize, drafts: usize) ![]const u8 {
    if (comments == 0 and drafts == 0) return "";
    if (comments > 0 and drafts > 0) return std.fmt.allocPrint(allocator, "●{d} ✎{d}", .{ comments, drafts });
    if (comments > 0) return std.fmt.allocPrint(allocator, "●{d}", .{comments});
    return std.fmt.allocPrint(allocator, "✎{d}", .{drafts});
}

fn leaf(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn containsPath(paths: []const []const u8, wanted: []const u8) bool {
    for (paths) |path| if (std.mem.eql(u8, path, wanted)) return true;
    return false;
}

fn pathDescends(path: []const u8, directory: []const u8) bool {
    return path.len > directory.len and std.mem.startsWith(u8, path, directory) and path[directory.len] == '/';
}

fn findVisible(entries: []const Entry, wanted: Identity) ?usize {
    for (entries, 0..) |entry, index| if (entry.identity.eql(wanted)) return index;
    return null;
}

/// A hidden File or Directory is represented by its visible collapsed
/// ancestor Directory.
fn nearestVisibleAncestor(entries: []const Entry, diff: bbr.diff.Diff, wanted: Identity) ?usize {
    const path = switch (wanted) {
        .root => return null,
        .directory => |directory| directory,
        .file => |file| if (file < diff.files.len) diff.files[file].displayPath() else return null,
    };
    for (entries, 0..) |entry, index| {
        if (entry.identity != .directory or entry.expanded) continue;
        const directory = entry.identity.directory;
        if (path.len > directory.len and std.mem.startsWith(u8, path, directory) and path[directory.len] == '/') return index;
    }
    return null;
}

const testing = std.testing;

test "empty File Tree is a valid stable projection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const empty_diff: bbr.diff.Diff = .{ .files = &.{} };
    const tree = try build(arena.allocator(), empty_diff, &.{}, &.{}, &.{}, null, 0, 0, null, 0, .bytes, false);
    try testing.expectEqual(@as(usize, 0), tree.entries.len);
    try testing.expectEqual(@as(usize, 0), tree.cursor);
    try testing.expectEqual(@as(usize, 0), tree.scroll);
}

test "compacted File Tree is deterministic and keeps stable identities" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const diff = try bbr.diff.parse(arena.allocator(), "diff --git a/docs/adr/a.md b/docs/adr/a.md\n--- a/docs/adr/a.md\n+++ b/docs/adr/a.md\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/src/z.zig b/src/z.zig\n--- a/src/z.zig\n+++ b/src/z.zig\n@@ -1 +1 @@\n-a\n+b\n");
    const tree = try build(arena.allocator(), diff, &.{ .{}, .{} }, &.{ .{}, .{} }, &.{}, 0, 28, 8, .{ .file = 0 }, 0, .bytes, false);
    try testing.expectEqual(@as(usize, 4), tree.entries.len);
    try testing.expectEqualStrings("docs/adr/", tree.entries[0].label);
    try testing.expect(tree.entries[0].identity.eql(.{ .directory = "docs/adr" }));
    try testing.expect(tree.entries[1].identity.eql(.{ .file = 0 }));
    try testing.expectEqualStrings("src/", tree.entries[2].label);
}

test "File Tree truncation respects injected grapheme boundaries and fixed tallies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a, "diff --git a/very-long-🙂.zig b/very-long-🙂.zig\n--- a/very-long-🙂.zig\n+++ b/very-long-🙂.zig\n@@ -1 +1 @@\n-a\n+b\n");
    const Metrics = struct {
        fn next(_: *const anyopaque, text: []const u8) @import("cell_metrics.zig").Measurement {
            const byte_len: usize = if (text[0] & 0xf8 == 0xf0) 4 else if (text[0] & 0xf0 == 0xe0) 3 else if (text[0] & 0xe0 == 0xc0) 2 else 1;
            return .{ .byte_len = byte_len, .cell_width = if (byte_len == 4) 2 else 1 };
        }
    };
    const metrics_vtable: CellMetrics.VTable = .{ .next = Metrics.next };
    const metrics_context: u8 = 0;
    const metrics: CellMetrics = .{ .ptr = &metrics_context, .vtable = &metrics_vtable };
    const tree = try build(a, diff, &.{.{ .comments = 1 }}, &.{.{}}, &.{}, 0, 12, 4, .{ .file = 0 }, 0, metrics, false);
    try testing.expectEqualStrings("●1", tree.entries[0].tally);
    try testing.expect(std.mem.endsWith(u8, tree.entries[0].label, "…"));
    try testing.expect(std.unicode.utf8ValidateSlice(tree.entries[0].label));
    try testing.expectEqualStrings("ab🙂…", try truncate(a, "ab🙂xy", 5, metrics));
}

test "M29 overview a hidden File Tree Filter selects its own collapsed Directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const files = [_]bbr.diff.File{
        .{ .old_path = "src/deep/a.zig", .new_path = "src/deep/a.zig", .status = .modified, .hunks = &.{} },
        .{ .old_path = "lib/x.zig", .new_path = "lib/x.zig", .status = .modified, .hunks = &.{} },
        .{ .old_path = "lib/y.zig", .new_path = "lib/y.zig", .status = .modified, .hunks = &.{} },
        .{ .old_path = "src/b.zig", .new_path = "src/b.zig", .status = .modified, .hunks = &.{} },
    };
    const reads = [_]FileReadEntry{ .{}, .{}, .{}, .{} };
    const cases = [_]struct { wanted: Identity, collapsed: []const []const u8, active: ?usize, expected: Identity }{
        .{ .wanted = .{ .file = 0 }, .collapsed = &.{ "lib", "src" }, .active = 1, .expected = .{ .directory = "src" } },
        .{ .wanted = .{ .file = 0 }, .collapsed = &.{"src"}, .active = null, .expected = .{ .directory = "src" } },
        .{ .wanted = .{ .directory = "src/deep" }, .collapsed = &.{ "lib", "src" }, .active = 1, .expected = .{ .directory = "src" } },
        .{ .wanted = .{ .file = 2 }, .collapsed = &.{ "lib", "src" }, .active = 0, .expected = .{ .directory = "lib" } },
    };
    for (cases) |case| {
        const tree = try build(arena.allocator(), .{ .files = &files }, &.{ .{}, .{}, .{}, .{} }, &reads, case.collapsed, case.active, 28, 10, case.wanted, 0, .bytes, true);
        try testing.expect(tree.entries[tree.cursor].identity.eql(case.expected));
    }
}

test "M29 overview fileOrder follows the File Tree entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a, "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/a/b.txt b/a/b.txt\n--- a/a/b.txt\n+++ b/a/b.txt\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/src/z/y.zig b/src/z/y.zig\n--- a/src/z/y.zig\n+++ b/src/z/y.zig\n@@ -1 +1 @@\n-a\n+b\n");
    const tree = try build(a, diff, &.{ .{}, .{}, .{}, .{} }, &.{ .{}, .{}, .{}, .{} }, &.{}, null, 40, 10, null, 0, .bytes, false);
    var expected: std.ArrayList(usize) = .empty;
    for (tree.entries) |entry| if (entry.identity == .file) try expected.append(a, entry.identity.file);
    const order = try fileOrder(testing.allocator, diff);
    defer testing.allocator.free(order);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0, 3 }, expected.items);
    try testing.expectEqualSlices(usize, expected.items, order);
}

test "M29 overview the root entry leads the File Tree, sums every File tally, and keeps every other depth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try bbr.diff.parse(a, "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/src/z/y.zig b/src/z/y.zig\n--- a/src/z/y.zig\n+++ b/src/z/y.zig\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/src/z/x.zig b/src/z/x.zig\n--- a/src/z/x.zig\n+++ b/src/z/x.zig\n@@ -1 +1 @@\n-a\n+b\n");
    const tallies = [_]buffer_mod.FileTally{ .{ .comments = 2 }, .{ .comments = 1, .drafts = 3 }, .{} };
    const plain = try build(a, diff, &tallies, &.{ .{}, .{}, .{} }, &.{}, null, 40, 10, .{ .file = 2 }, 0, .bytes, false);
    const rooted = try build(a, diff, &tallies, &.{ .{}, .{}, .{} }, &.{}, null, 40, 10, .{ .file = 2 }, 0, .bytes, true);

    for (plain.entries) |entry| try testing.expect(entry.identity != .root);
    try testing.expectEqual(plain.entries.len + 1, rooted.entries.len);
    const root = rooted.entries[0];
    try testing.expect(root.identity == .root);
    try testing.expectEqual(@as(usize, 0), root.depth);
    try testing.expectEqual(@as(?Identity, null), root.parent);
    try testing.expectEqualStrings("All Files", root.label);
    try testing.expectEqual(@as(usize, 3), root.comments);
    try testing.expectEqual(@as(usize, 3), root.drafts);
    try testing.expectEqualStrings("●3 ✎3", root.tally);
    for (plain.entries, rooted.entries[1..]) |expected, actual| {
        try testing.expect(expected.identity.eql(actual.identity));
        try testing.expectEqual(expected.depth, actual.depth);
        try testing.expectEqualStrings(expected.label, actual.label);
    }
    try testing.expect(rooted.entries[rooted.cursor].identity.eql(.{ .file = 2 }));
    const at_root = try build(a, diff, &tallies, &.{ .{}, .{}, .{} }, &.{}, null, 40, 10, .root, 0, .bytes, true);
    try testing.expectEqual(@as(usize, 0), at_root.cursor);
}

test "M22 read File entries follow File Read State" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const diff = try bbr.diff.parse(arena.allocator(), "diff --git a/a.zig b/a.zig\n--- a/a.zig\n+++ b/a.zig\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/b.zig b/b.zig\n--- a/b.zig\n+++ b/b.zig\n@@ -1 +1 @@\n-a\n+b\n");
    const tree = try build(arena.allocator(), diff, &.{ .{}, .{} }, &.{ .{ .read = true }, .{} }, &.{}, 0, 28, 8, .{ .file = 0 }, 0, .bytes, false);
    try testing.expect(tree.entries[0].identity.eql(.{ .file = 0 }));
    try testing.expect(!tree.entries[0].unread);
    try testing.expect(tree.entries[1].unread);
}

test "M22 read Directories follow deep descendants through expanded and collapsed Directories" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const files = [_]bbr.diff.File{
        .{ .old_path = "src/a.zig", .new_path = "src/a.zig", .status = .modified, .hunks = &.{} },
        .{ .old_path = "src/lib/b.zig", .new_path = "src/lib/b.zig", .status = .modified, .hunks = &.{} },
        .{ .old_path = "src/lib/deep/c.zig", .new_path = "src/lib/deep/c.zig", .status = .modified, .hunks = &.{} },
        .{ .old_path = "src/lib/deep/d.zig", .new_path = "src/lib/deep/d.zig", .status = .modified, .hunks = &.{} },
        .{ .old_path = "docs/e.md", .new_path = "docs/e.md", .status = .modified, .hunks = &.{} },
    };
    const cases = [_]struct { collapsed: []const []const u8, rows: usize }{
        .{ .collapsed = &.{}, .rows = 9 },
        .{ .collapsed = &.{"src/lib/deep"}, .rows = 7 },
        .{ .collapsed = &.{"src/lib"}, .rows = 5 },
        .{ .collapsed = &.{"src"}, .rows = 3 },
    };
    for (cases) |case| for ([_]bool{ false, true }) |last_read| {
        const tree = try build(arena.allocator(), .{ .files = &files }, &.{ .{}, .{}, .{}, .{}, .{} }, &.{
            .{ .read = true }, .{ .read = true }, .{ .read = last_read }, .{ .read = true }, .{ .read = true },
        }, case.collapsed, 2, 28, 10, null, 0, .bytes, false);
        try testing.expectEqual(case.rows, tree.entries.len);
        for (tree.entries) |entry| {
            if (entry.identity != .directory) continue;
            const expected_unread = !last_read and !std.mem.eql(u8, entry.identity.directory, "docs");
            try testing.expectEqual(expected_unread, entry.unread);
            try testing.expectEqualStrings("", entry.tally);
            try testing.expectEqual(@as(usize, 0), entry.comments);
            try testing.expectEqual(@as(usize, 0), entry.drafts);
        }
    };
}
