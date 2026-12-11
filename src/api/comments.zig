//! `bbr api list-comments | get-comment | create-comment | update-comment |
//! delete-comment | resolve-comment | reopen-comment`.

const std = @import("std");
const bbr = @import("bbr");
const arg = @import("args.zig");
const out = @import("output.zig");
const pages = @import("workspaces.zig");
const adjacent = @import("adjacent.zig");

pub const list_help =
    \\usage: bbr api list-comments [--repository SLUG] [--pull-request-id N] [--source-commit H] [--destination-commit H] [--no-head]
    \\      [--pagelen N] [--page N] [--query Q] [--sort S] [--no-follow] [--limit N] [--state-filter RESOLVED|UNRESOLVED] [--json]
    \\
    \\List comments (GET .../comments, follows pages). PR head is fetched
    \\automatically for outdated detection unless --no-head or explicit commits.
    \\--no-follow returns one page. --limit caps the number of comments fetched.
    \\A Deleted Comment does not count toward --limit.
    \\--query takes a Bitbucket filter on id, user.uuid, created_on, deleted, and
    \\inline.path, such as 'user.uuid != "UUID"', with the uuid of whoami and its
    \\braces. Bitbucket rejects resolution and parent in --query.
    \\Use --state-filter for resolution.
    \\Wrap each inline.path term in parentheses, because after AND
    \\or OR Bitbucket reads "inline" as the in operator.
    \\Text output prints one block per Comment, with a header and body lines.
    \\Each body line has a two-space indent.
    \\A header shows the id, the author, the scope, the scope state, and the markers.
    \\A scope is review, PATH, PATH:new:N, PATH:old:N, or a range such as PATH:new:N-M.
    \\A Reply shows reply #PARENT instead of the scope and the scope state.
    \\The markers are resolved, deleted, and thread-state-unknown.
    \\A Reply shows the resolved state of its Thread root.
    \\When the root is not in the list, the Reply shows thread-state-unknown.
    \\For thread-state-unknown, run get-comment with the PARENT id of the Reply.
    \\Repeat with its parent id until the Comment has no parent. That is the root.
    \\Or list again without --limit, --page, --no-follow, and --query.
    \\--state-filter drops a Comment with an unknown Thread state.
    \\--state-filter keeps or drops whole Threads after it reads every page.
    \\It cannot be used with --query, --limit, --page, or --no-follow.
    \\Flags can appear in any order.
    \\
++ adjacent_help ++ pages.pagelenHelp(bbr.bitbucket.max_pagelen.comments);

pub const get_help =
    \\usage: bbr api get-comment [--repository SLUG] [--pull-request-id N] --comment-id N [--json]
    \\
++ adjacent_help;

pub const create_help =
    \\usage: bbr api create-comment [--repository SLUG] [--pull-request-id N] (--body TEXT | --body-file PATH)
    \\      [--parent-id N | --path P (--to N | --from N) [--start-to N] [--start-from N] | --file-path P [--source-commit H]] [--json]
    \\
    \\Scope is inferred: --parent-id = reply; --path + lines = inline;
    \\--file-path = file; otherwise review-level.
    \\A root Comment needs --repository and --pull-request-id. A Reply can use the default.
    \\Flags can appear in any order.
    \\
++ adjacent_help;

pub const update_help =
    \\usage: bbr api update-comment [--repository SLUG] [--pull-request-id N] --comment-id N (--body TEXT | --body-file PATH) [--json]
    \\
++ adjacent_help;

pub const delete_help =
    \\usage: bbr api delete-comment --repository SLUG --pull-request-id N --comment-id N [--json]
    \\
;

pub const resolve_help =
    \\usage: bbr api resolve-comment [--repository SLUG] [--pull-request-id N] --comment-id N [--json]
    \\
++ adjacent_help;

pub const reopen_help =
    \\usage: bbr api reopen-comment [--repository SLUG] [--pull-request-id N] --comment-id N [--json]
    \\
++ adjacent_help;

const adjacent_help =
    \\
    \\Without --pull-request-id, use the AdjacentPullRequest of the current Branch.
    \\It is the one open PullRequest with that source Branch in the Repository from --repository or the Remote.
    \\Its source Repository must match the selected Workspace and Repository.
    \\--pull-request-id needs --repository.
    \\
;

const Ids = adjacent.Ids;

const Target = union(enum) {
    named: Ids,
    adjacent: ?[]const u8,

    fn resolve(self: Target, allocator: std.mem.Allocator, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup) !Ids {
        return switch (self) {
            .named => |ids| ids,
            .adjacent => |repository| try adjacent.find(allocator, bb, lookup, repository),
        };
    }
};

const IdFlags = struct {
    repository: ?[]const u8 = null,
    pr_id: ?u64 = null,
    comment_id: ?u64 = null,

    fn take(self: *IdFlags, cur: *arg.Cursor, f: arg.Flag, want_comment: bool) !bool {
        if (std.mem.eql(u8, f.name, "repository")) {
            _ = cur.next();
            self.repository = try arg.takeValue(cur, f);
        } else if (std.mem.eql(u8, f.name, "pull-request-id")) {
            _ = cur.next();
            self.pr_id = try arg.parseU64(try arg.takeValue(cur, f));
        } else if (want_comment and std.mem.eql(u8, f.name, "comment-id")) {
            _ = cur.next();
            self.comment_id = try arg.parseU64(try arg.takeValue(cur, f));
        } else return false;
        return true;
    }

    fn target(self: IdFlags) !Target {
        if (self.pr_id) |pr_id| return .{ .named = .{
            .repository = self.repository orelse return error.MissingRequired,
            .pr_id = pr_id,
        } };
        return .{ .adjacent = self.repository };
    }
};

const CommentArgs = struct {
    ids: Target,
    comment_id: ?u64 = null,
    body: ?[]const u8 = null,
    body_file: ?[]const u8 = null,
    parent_id: ?u64 = null,
    path: ?[]const u8 = null,
    to: ?u32 = null,
    from: ?u32 = null,
    start_to: ?u32 = null,
    start_from: ?u32 = null,
    file_path: ?[]const u8 = null,
    source_commit: ?[]const u8 = null,
};

fn parseComment(args: []const []const u8, kind: enum { create, update, existing }) !CommentArgs {
    var cur: arg.Cursor = .{ .args = args };
    var flags: IdFlags = .{};
    var parsed: CommentArgs = .{ .ids = undefined };
    while (cur.peek()) |a| {
        const f = arg.splitFlag(a) orelse return error.UnknownFlag;
        if (try flags.take(&cur, f, kind != .create)) continue;
        _ = cur.next();
        if (kind != .existing and std.mem.eql(u8, f.name, "body")) {
            parsed.body = try arg.takeValue(&cur, f);
        } else if (kind != .existing and std.mem.eql(u8, f.name, "body-file")) {
            parsed.body_file = try arg.takeValue(&cur, f);
        } else if (kind == .create and std.mem.eql(u8, f.name, "parent-id")) {
            parsed.parent_id = try arg.parseU64(try arg.takeValue(&cur, f));
        } else if (kind == .create and std.mem.eql(u8, f.name, "path")) {
            parsed.path = try arg.takeValue(&cur, f);
        } else if (kind == .create and std.mem.eql(u8, f.name, "to")) {
            parsed.to = try arg.parseU32(try arg.takeValue(&cur, f));
        } else if (kind == .create and std.mem.eql(u8, f.name, "from")) {
            parsed.from = try arg.parseU32(try arg.takeValue(&cur, f));
        } else if (kind == .create and std.mem.eql(u8, f.name, "start-to")) {
            parsed.start_to = try arg.parseU32(try arg.takeValue(&cur, f));
        } else if (kind == .create and std.mem.eql(u8, f.name, "start-from")) {
            parsed.start_from = try arg.parseU32(try arg.takeValue(&cur, f));
        } else if (kind == .create and std.mem.eql(u8, f.name, "file-path")) {
            parsed.file_path = try arg.takeValue(&cur, f);
        } else if (kind == .create and std.mem.eql(u8, f.name, "source-commit")) {
            parsed.source_commit = try arg.takeValue(&cur, f);
        } else return error.UnknownFlag;
    }
    parsed.ids = try flags.target();
    parsed.comment_id = flags.comment_id;
    if (kind == .create and parsed.parent_id == null and parsed.ids == .adjacent) return error.MissingRequired;
    if (kind != .create and parsed.comment_id == null) return error.MissingRequired;
    if (kind != .existing) {
        if (parsed.body != null and parsed.body_file != null) return error.BadRequest;
        if (parsed.body == null and parsed.body_file == null) return error.MissingRequired;
    }
    if (kind == .create and parsed.parent_id == null and parsed.path != null) {
        if (parsed.to == null and parsed.from == null) return error.MissingRequired;
        if (parsed.to != null and parsed.from != null) return error.BadRequest;
    }
    return parsed;
}

const ListArgs = struct {
    ids: Target,
    source: ?[]const u8 = null,
    destination: ?[]const u8 = null,
    no_head: bool = false,
    state_filter: ?bbr.bitbucket.TaskState = null,
    opts: bbr.bitbucket.PageOptions = .{ .pagelen = 100 },
};

fn parseList(args: []const []const u8) !ListArgs {
    var cur: arg.Cursor = .{ .args = args };
    var flags: IdFlags = .{};
    var parsed: ListArgs = .{ .ids = undefined };
    while (cur.peek()) |a| {
        const f = arg.splitFlag(a) orelse return error.UnknownFlag;
        if (try flags.take(&cur, f, false)) continue;
        if (try pages.takePageFlag(&cur, f, &parsed.opts, bbr.bitbucket.max_pagelen.comments)) continue;
        _ = cur.next();
        if (std.mem.eql(u8, f.name, "source-commit")) {
            parsed.source = try arg.takeValue(&cur, f);
        } else if (std.mem.eql(u8, f.name, "destination-commit")) {
            parsed.destination = try arg.takeValue(&cur, f);
        } else if (std.mem.eql(u8, f.name, "no-head")) {
            if (f.value != null) return error.UnknownFlag;
            parsed.no_head = true;
        } else if (std.mem.eql(u8, f.name, "state-filter")) {
            const value = try arg.takeValue(&cur, f);
            const state: bbr.bitbucket.TaskState = if (std.mem.eql(u8, value, "RESOLVED") or std.mem.eql(u8, value, "resolved"))
                .resolved
            else if (std.mem.eql(u8, value, "UNRESOLVED") or std.mem.eql(u8, value, "unresolved"))
                .unresolved
            else
                return error.BadRequest;
            if (parsed.state_filter) |previous| {
                if (previous != state) return error.BadRequest;
            }
            parsed.state_filter = state;
        } else return error.UnknownFlag;
    }
    if (parsed.state_filter != null and
        (parsed.opts.query != null or parsed.opts.limit != null or parsed.opts.page != null or !parsed.opts.follow))
        return error.BadRequest;
    parsed.ids = try flags.target();
    return parsed;
}

/// The resolved flag lives on the Thread root. A Reply whose root is not in
/// the fetched list has an unknown Thread state.
pub const ThreadState = enum { resolved, unresolved, unknown };

/// The Thread of one listed Comment. `head` is the index of the Thread root.
/// When the root is not in the list, `head` is the topmost listed Comment of the
/// parent chain, or the lowest index of a parent cycle, and `state` is unknown.
pub const ThreadPlace = struct { head: usize, state: ThreadState };

pub fn threadPlaces(a: std.mem.Allocator, items: []const bbr.review.Comment) ![]ThreadPlace {
    const places = try a.alloc(ThreadPlace, items.len);
    var index: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer index.deinit(a);
    try index.ensureTotalCapacity(a, @intCast(items.len));
    for (items, 0..) |c, i| index.putAssumeCapacity(c.id, i);
    for (places, 0..) |*place, i| {
        var node = i;
        place.* = for (0..items.len + 1) |_| {
            const parent = items[node].parent_id orelse
                break .{ .head = node, .state = if (items[node].resolved) .resolved else .unresolved };
            node = index.get(parent) orelse break .{ .head = node, .state = .unknown };
        } else cycle: {
            var lowest = node;
            for (0..items.len) |_| {
                node = index.get(items[node].parent_id.?).?;
                lowest = @min(lowest, node);
            }
            break :cycle .{ .head = lowest, .state = .unknown };
        };
    }
    return places;
}

/// Print the list-comments text block of one Comment: a header line, then each body line with a two-space indent.
pub fn printCommentBlock(init: std.process.Init, a: std.mem.Allocator, c: bbr.review.Comment, thread_state: ThreadState) !void {
    const location = if (c.parent_id) |parent|
        try std.fmt.allocPrint(a, "reply #{d}", .{parent})
    else blk: {
        const scope = switch (c.effectiveScope()) {
            .review => "review",
            .file => |file| try std.fmt.allocPrint(a, "{f}", .{out.line(file.path)}),
            .@"inline" => |anchor| inline_blk: {
                const new_side = anchor.to != null;
                const side: []const u8 = if (new_side) "new" else "old";
                const end = if (new_side) anchor.to.? else anchor.from.?;
                const start = if (new_side) anchor.start_to else anchor.start_from;
                break :inline_blk if (start) |first|
                    try std.fmt.allocPrint(a, "{f}:{s}:{d}-{d}", .{ out.line(anchor.path), side, first, end })
                else
                    try std.fmt.allocPrint(a, "{f}:{s}:{d}", .{ out.line(anchor.path), side, end });
            },
        };
        break :blk try std.fmt.allocPrint(a, "{s} {s}", .{ scope, @tagName(c.state) });
    };
    try out.printLine(init, "#{d} {f} [{s}]{s}{s}", .{
        c.id,                              out.line(c.author), location,
        switch (thread_state) {
            .resolved => " resolved",
            .unresolved => "",
            .unknown => " thread-state-unknown",
        },
        if (c.deleted) " deleted" else "",
    });
    const body = std.mem.trimEnd(u8, c.body, "\r\n");
    if (body.len != 0) {
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| try out.printLine(init, "  {f}", .{out.block(std.mem.trimEnd(u8, line, "\r"))});
    }
}

pub fn runList(init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
    const p = try parseList(args);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = try p.ids.resolve(a, bb, lookup);
    var head: bbr.bitbucket.types.HeadCommits = .{};
    if (!p.no_head) {
        if (p.source != null and p.destination != null) {
            head = .{ .source = p.source.?, .destination = p.destination.? };
        } else {
            const pr = try bb.getPullRequest(a, ids.repository, ids.pr_id);
            head = .{
                .source = p.source orelse pr.source_commit,
                .destination = p.destination orelse pr.destination_commit,
            };
        }
    }
    const items = try bb.getCommentsPage(a, ids.repository, ids.pr_id, head, p.opts);
    const places = try threadPlaces(a, items);
    const thread_states = try a.alloc(ThreadState, items.len);
    var count: usize = 0;
    for (items, places) |c, place| {
        if (p.state_filter) |filter| {
            const wanted: ThreadState = if (filter == .resolved) .resolved else .unresolved;
            if (place.state != wanted) continue;
        }
        items[count] = c;
        thread_states[count] = place.state;
        count += 1;
    }
    const kept = items[0..count];
    if (json) {
        try out.printJson(init, kept);
    } else {
        for (kept, thread_states[0..count]) |c, thread_state| try printCommentBlock(init, a, c, thread_state);
        try out.printLine(init, "ok: {d} comment(s)", .{count});
    }
}

pub fn runGet(init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
    const p = try parseComment(args, .existing);
    const cid = p.comment_id orelse return error.MissingRequired;

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const ids = try p.ids.resolve(arena.allocator(), bb, lookup);
    const single = try bb.getComment(arena.allocator(), ids.repository, ids.pr_id, cid);
    if (json) {
        try out.printJson(init, single);
    } else {
        try out.printLine(init, "#{d} {f}", .{ single.id, out.line(single.author) });
        if (single.author_uuid) |uuid| try out.printLine(init, "author uuid: {f}", .{out.line(uuid)});
        if (single.parent_id) |id| {
            try out.printLine(init, "parent: #{d}", .{id});
            try out.printLine(init, "scope: inherited", .{});
        } else switch (single.effectiveScope()) {
            .review => try out.printLine(init, "scope: review", .{}),
            .file => |file| {
                try out.printLine(init, "scope: file", .{});
                try out.printLine(init, "path: {f}", .{out.line(file.path)});
                try out.printLine(init, "source commit: {f}", .{out.line(file.source_commit)});
            },
            .@"inline" => |anchor| {
                try out.printLine(init, "scope: inline", .{});
                try out.printLine(init, "path: {f}", .{out.line(anchor.path)});
                if (anchor.from) |line| try out.printLine(init, "from: {d}", .{line});
                if (anchor.to) |line| try out.printLine(init, "to: {d}", .{line});
                if (anchor.start_from) |line| try out.printLine(init, "start from: {d}", .{line});
                if (anchor.start_to) |line| try out.printLine(init, "start to: {d}", .{line});
                if (anchor.commit) |commit| try out.printLine(init, "commit: {f}", .{out.line(commit)});
            },
        }
        try out.printLine(init, "state: {s}", .{@tagName(single.state)});
        try out.printLine(init, "resolved: {}", .{single.resolved});
        try out.printLine(init, "deleted: {}", .{single.deleted});
        try out.printLine(init, "body:\n{f}", .{out.block(single.body)});
    }
}

fn readBody(init: std.process.Init, p: CommentArgs) !struct { body: []const u8, owned: bool } {
    if (p.body) |body| return .{ .body = body, .owned = false };
    if (p.body_file) |path| return .{ .body = try out.readFile(init.io, init.gpa, path), .owned = true };
    return error.MissingRequired;
}

pub fn runCreate(init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
    const p = try parseComment(args, .create);
    const read = try readBody(init, p);
    defer if (read.owned) init.gpa.free(read.body);

    var nc: bbr.bitbucket.NewComment = .{ .body = read.body };
    if (p.parent_id) |pid| {
        nc.parent = pid;
    } else if (p.path) |pa| {
        nc.scope = .{ .@"inline" = .{
            .path = pa,
            .to = p.to,
            .from = p.from,
            .start_to = p.start_to,
            .start_from = p.start_from,
        } };
    } else if (p.file_path) |fp| {
        nc.scope = .{ .file = .{ .path = fp, .source_commit = p.source_commit orelse "" } };
    } else {
        nc.scope = .review;
    }

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const ids = try p.ids.resolve(arena.allocator(), bb, lookup);
    const id = try bb.createComment(arena.allocator(), ids.repository, ids.pr_id, nc);
    if (json) {
        try out.printJson(init, .{ .id = id });
    } else {
        try out.printLine(init, "ok: comment #{d}", .{id});
    }
}

pub fn runUpdate(init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
    const p = try parseComment(args, .update);
    const read = try readBody(init, p);
    defer if (read.owned) init.gpa.free(read.body);
    const body = read.body;
    const cid = p.comment_id orelse return error.MissingRequired;

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const ids = try p.ids.resolve(arena.allocator(), bb, lookup);
    try requireCommentOwner(arena.allocator(), bb, ids, cid);
    try bb.updateComment(arena.allocator(), ids.repository, ids.pr_id, cid, body);
    if (json) {
        try out.printJson(init, .{ .id = cid, .updated = true });
    } else {
        try out.printLine(init, "ok: updated comment #{d}", .{cid});
    }
}

pub fn runDelete(init: std.process.Init, bb: bbr.bitbucket.Client, args: []const []const u8, json: bool) !void {
    const p = try parseComment(args, .existing);
    const ids = switch (p.ids) {
        .named => |ids| ids,
        .adjacent => return error.MissingRequired,
    };
    const cid = p.comment_id orelse return error.MissingRequired;

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    try requireCommentOwner(arena.allocator(), bb, ids, cid);
    try bb.deleteComment(arena.allocator(), ids.repository, ids.pr_id, cid);
    if (json) {
        try out.printJson(init, .{ .id = cid, .deleted = true });
    } else {
        try out.printLine(init, "ok: deleted comment #{d}", .{cid});
    }
}

fn requireCommentOwner(allocator: std.mem.Allocator, bb: bbr.bitbucket.Client, ids: Ids, cid: u64) !void {
    const account_uuid = try bb.getAuthenticatedAccountUuid(allocator);
    if (account_uuid.len == 0) return error.CommentOwnershipUnavailable;
    const comment = try bb.getComment(allocator, ids.repository, ids.pr_id, cid);
    if (comment.deleted) return error.DeletedComment;
    const author_uuid = comment.author_uuid orelse return error.CommentOwnershipUnavailable;
    if (author_uuid.len == 0) return error.CommentOwnershipUnavailable;
    if (!std.mem.eql(u8, account_uuid, author_uuid)) return error.CommentOwnedByOther;
}

pub fn runResolve(init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
    const p = try parseComment(args, .existing);
    const cid = p.comment_id orelse return error.MissingRequired;

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const ids = try p.ids.resolve(arena.allocator(), bb, lookup);
    try bb.resolveComment(arena.allocator(), ids.repository, ids.pr_id, cid);
    if (json) {
        try out.printJson(init, .{ .id = cid, .resolved = true });
    } else {
        try out.printLine(init, "ok: resolved comment #{d}", .{cid});
    }
}

pub fn runReopen(init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
    const p = try parseComment(args, .existing);
    const cid = p.comment_id orelse return error.MissingRequired;

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const ids = try p.ids.resolve(arena.allocator(), bb, lookup);
    try bb.reopenComment(arena.allocator(), ids.repository, ids.pr_id, cid);
    if (json) {
        try out.printJson(init, .{ .id = cid, .resolved = false });
    } else {
        try out.printLine(init, "ok: reopened comment #{d}", .{cid});
    }
}

const TestOutput = struct {
    buffer: [8192]u8 = undefined,
    len: usize = 0,
    git: bbr.git.FakeGitClient = .{},
    context: adjacent.Context = .{ .allocator = std.testing.allocator },

    fn lookup(self: *TestOutput) adjacent.Lookup {
        return .{ .git = self.git.gitClient(), .context = &self.context };
    }

    fn deinit(self: *TestOutput) void {
        self.context.deinit();
    }

    const vtable: std.Io.VTable = blk: {
        var table = std.Io.failing.vtable.*;
        table.fileWritePositional = writePositional;
        table.operate = operate;
        break :blk table;
    };

    fn init(self: *TestOutput) std.process.Init {
        return .{
            .minimal = undefined,
            .arena = undefined,
            .gpa = std.testing.allocator,
            .io = .{ .userdata = self, .vtable = &vtable },
            .environ_map = undefined,
            .preopens = undefined,
        };
    }

    fn bytes(self: *const TestOutput) []const u8 {
        return self.buffer[0..self.len];
    }

    fn append(self: *TestOutput, bytes_: []const u8) error{NoSpaceLeft}!void {
        if (bytes_.len > self.buffer.len - self.len) return error.NoSpaceLeft;
        @memcpy(self.buffer[self.len..][0..bytes_.len], bytes_);
        self.len += bytes_.len;
    }

    fn writePositional(userdata: ?*anyopaque, _: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, _: u64) std.Io.File.WritePositionalError!usize {
        return capture(userdata, header, data, splat);
    }

    fn capture(userdata: ?*anyopaque, header: []const u8, data: []const []const u8, splat: usize) error{NoSpaceLeft}!usize {
        const self: *TestOutput = @ptrCast(@alignCast(userdata.?));
        const start = self.len;
        try self.append(header);
        for (data, 0..) |part, index| {
            const repetitions = if (index + 1 == data.len) splat else 1;
            for (0..repetitions) |_| try self.append(part);
        }
        return self.len - start;
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const write = switch (operation) {
            .file_write_streaming => |write| write,
            else => unreachable,
        };
        return .{ .file_write_streaming = capture(userdata, write.header, write.data, write.splat) };
    }
};

fn testClient(fake: *bbr.http.FakeHttpClient) bbr.bitbucket.Client {
    return bbr.bitbucket.Client.init(fake.httpClient(), .{
        .username = "test@example.test",
        .token = "test-token",
        .workspace = "test-workspace",
    });
}

const test_ids = [_][]const u8{ "--repository", "repo", "--pull-request-id", "7", "--comment-id", "9" };
const test_account = "{\"uuid\":\"{account}\"}";
const test_owned_comment =
    \\{"id":9,"content":{"raw":"original"},"user":{"display_name":"Ada","uuid":"{account}"}}
;

test "human comment details distinguish scopes replies and deleted comments" {
    const cases = [_]struct { body: []const u8, expected: []const u8 }{
        .{
            .body = test_owned_comment,
            .expected = "#9 Ada\nauthor uuid: {account}\nscope: review\nstate: current\nresolved: false\ndeleted: false\nbody:\noriginal\n",
        },
        .{
            .body =
            \\{"id":9,"content":{"raw":"first\nsecond"},"user":{"display_name":"Ada"},"inline":{"path":"f.zig","to":4,"start_to":2,"outdated":true},"resolution":{}}
            ,
            .expected = "#9 Ada\nscope: inline\npath: f.zig\nto: 4\nstart to: 2\nstate: outdated\nresolved: true\ndeleted: false\nbody:\nfirst\nsecond\n",
        },
        .{
            .body =
            \\{"id":9,"content":{"raw":"original"},"user":{"display_name":"Ada"},"inline":{"path":"f.zig","from":8,"start_from":6}}
            ,
            .expected = "#9 Ada\nscope: inline\npath: f.zig\nfrom: 8\nstart from: 6\nstate: current\nresolved: false\ndeleted: false\nbody:\noriginal\n",
        },
        .{
            .body =
            \\{"id":9,"content":{"raw":"original"},"user":{"display_name":"Ada"},"inline":{"path":"f.zig"}}
            ,
            .expected = "#9 Ada\nscope: file\npath: f.zig\nsource commit: \nstate: current\nresolved: false\ndeleted: false\nbody:\noriginal\n",
        },
        .{
            .body =
            \\{"id":9,"parent":{"id":7},"content":{"raw":"reply"},"user":{"display_name":"Ada"}}
            ,
            .expected = "#9 Ada\nparent: #7\nscope: inherited\nstate: current\nresolved: false\ndeleted: false\nbody:\nreply\n",
        },
        .{
            .body =
            \\{"id":9,"deleted":true,"content":{"raw":"hidden"},"user":{"display_name":"Ada"},"inline":{"path":"f.zig","to":4}}
            ,
            .expected = "#9 Ada\nscope: inline\npath: f.zig\nto: 4\nstate: current\nresolved: false\ndeleted: true\nbody:\nhidden\n",
        },
        .{
            .body =
            \\{"id":9,"deleted":true,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","to":4}}
            ,
            .expected = "#9 Ada\nscope: inline\npath: f.zig\nto: 4\nstate: current\nresolved: false\ndeleted: true\nbody:\n\n",
        },
    };
    for (cases) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .body = case.body };
        var output: TestOutput = .{};
        defer output.deinit();
        try runGet(output.init(), testClient(&fake), output.lookup(), &test_ids, false);
        try std.testing.expectEqualStrings(case.expected, output.bytes());
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
    }
}

test "api comments list text blocks show scopes sides ranges replies deleted state and body lines" {
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"values":[
        \\{"id":1,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","to":8},"content":{"raw":"first\n\nsecond\r\n\n"},"resolution":{}},
        \\{"id":2,"user":{"display_name":"Ada"},"inline":{"path":"f.zig"}},
        \\{"id":3,"user":{"display_name":"Ada"},"content":{"raw":"review\r\nwindows"}},
        \\{"id":4,"user":{"display_name":"Ada"},"parent":{"id":1},"content":{"raw":"reply"}},
        \\{"id":12,"user":{"display_name":"Ada"},"parent":{"id":4},"content":{"raw":"nested reply"}},
        \\{"id":5,"user":{"display_name":"Ada"},"deleted":true},
        \\{"id":11,"user":{"display_name":"Ada"},"parent":{"id":5}},
        \\{"id":6,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","from":8}},
        \\{"id":7,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","start_to":3,"to":5}},
        \\{"id":8,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","start_from":2,"from":4}},
        \\{"id":9,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","from":7,"to":8}},
        \\{"id":10,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","start_to":8,"to":8}}
        \\]}
    };
    var output: TestOutput = .{};
    defer output.deinit();
    try runList(output.init(), testClient(&fake), output.lookup(), &.{ "--repository=repo", "--pull-request-id=7", "--no-head" }, false);
    try std.testing.expectEqualStrings(
        "#1 Ada [f.zig:new:8 current] resolved\n" ++
            "  first\n  \n  second\n" ++
            "#2 Ada [f.zig current]\n" ++
            "#3 Ada [review current]\n  review\n  windows\n" ++
            "#4 Ada [reply #1] resolved\n  reply\n" ++
            "#12 Ada [reply #4] resolved\n  nested reply\n" ++
            "#5 Ada [review current] deleted\n" ++
            "#11 Ada [reply #5]\n" ++
            "#6 Ada [f.zig:old:8 current]\n" ++
            "#7 Ada [f.zig:new:3-5 current]\n" ++
            "#8 Ada [f.zig:old:2-4 current]\n" ++
            "#9 Ada [f.zig:new:8 current]\n" ++
            "#10 Ada [f.zig:new:8-8 current]\n" ++
            "ok: 12 comment(s)\n",
        output.bytes(),
    );
}

test "api comments state filter keeps whole Threads in text and JSON without changing Reply resolved fields" {
    const first_page =
        \\{"values":[{"id":3,"parent":{"id":2},"user":{"display_name":"Ada"}},{"id":2,"parent":{"id":1},"user":{"display_name":"Ada"}},{"id":4,"user":{"display_name":"Ada"}}],"next":"https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments?page=2"}
    ;
    const last_page =
        \\{"values":[{"id":5,"parent":{"id":4},"user":{"display_name":"Ada"}},{"id":1,"resolution":{},"user":{"display_name":"Ada"}}]}
    ;
    for ([_][]const u8{ "RESOLVED", "UNRESOLVED", "resolved", "unresolved" }, 0..) |state, state_index| {
        const resolved = state_index % 2 == 0;
        for ([_]bool{ false, true }) |json| {
            const responses = [_]bbr.http.Canned{ .{ .body = first_page }, .{ .body = last_page } };
            var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
            var output: TestOutput = .{};
            defer output.deinit();
            try runList(output.init(), testClient(&fake), output.lookup(), &.{
                "--repository=repo", "--pull-request-id=7", "--no-head",   "--state-filter", state,
                "--state-filter",    state,                 "--pagelen=3", "--sort=id",
            }, json);
            try std.testing.expectEqual(@as(usize, 2), fake.call_count);
            if (json) {
                const parsed = try std.json.parseFromSlice([]struct { id: u64, resolved: bool }, std.testing.allocator, output.bytes(), .{ .ignore_unknown_fields = true });
                defer parsed.deinit();
                const expected: []const u64 = if (resolved) &.{ 3, 2, 1 } else &.{ 4, 5 };
                try std.testing.expectEqual(expected.len, parsed.value.len);
                for (parsed.value, expected) |c, id| {
                    try std.testing.expectEqual(id, c.id);
                    try std.testing.expectEqual(id == 1, c.resolved);
                }
            } else {
                try std.testing.expectEqualStrings(if (resolved)
                    "#3 Ada [reply #2] resolved\n#2 Ada [reply #1] resolved\n#1 Ada [review current] resolved\nok: 3 comment(s)\n"
                else
                    "#4 Ada [review current]\n#5 Ada [reply #4]\nok: 2 comment(s)\n", output.bytes());
            }
        }
    }
}

test "api comments state filter rejects partial Thread options and conflicting values before any request" {
    for ([_][]const []const u8{
        &.{"--query=id>1"},
        &.{"--limit=1"},
        &.{"--page=1"},
        &.{"--no-follow"},
        &.{"--state-filter=RESOLVED"},
        &.{"--state-filter=OPEN"},
    }) |extra| {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(std.testing.allocator);
        try args.appendSlice(std.testing.allocator, &.{ "--repository=repo", "--pull-request-id=7", "--state-filter=UNRESOLVED" });
        try args.appendSlice(std.testing.allocator, extra);
        var fake: bbr.http.FakeHttpClient = .{};
        var output: TestOutput = .{};
        defer output.deinit();
        try std.testing.expectError(error.BadRequest, runList(output.init(), testClient(&fake), output.lookup(), args.items, false));
        try std.testing.expectEqual(@as(usize, 0), fake.call_count);
    }
}

test "api comments limit one gives the same first Comment in text and JSON" {
    const page =
        \\{"values":[{"id":8,"deleted":true},{"id":9,"user":{"display_name":"Ada"}},{"id":10}]}
    ;
    const responses = [_]bbr.http.Canned{ .{ .body = page }, .{ .body = page } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var text: TestOutput = .{};
    defer text.deinit();
    var json: TestOutput = .{};
    defer json.deinit();
    const args = [_][]const u8{ "--repository=repo", "--pull-request-id=7", "--limit=1", "--no-head" };
    try runList(text.init(), testClient(&fake), text.lookup(), &args, false);
    try runList(json.init(), testClient(&fake), json.lookup(), &args, true);
    const parsed = try std.json.parseFromSlice([]struct { id: u64 }, std.testing.allocator, json.bytes(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.len);
    var lines = std.mem.splitScalar(u8, text.bytes(), '\n');
    const first = lines.next().?;
    const space = std.mem.indexOfScalar(u8, first, ' ').?;
    try std.testing.expectEqual(parsed.value[0].id, try std.fmt.parseInt(u64, first[1..space], 10));
    try std.testing.expectEqualStrings("#9 Ada [review current]\nok: 1 comment(s)\n", text.bytes());
    try std.testing.expectEqual(@as(usize, 2), fake.call_count);
}

test "api comments limit counts a kept Deleted Comment root outside the limit" {
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"values":[{"id":5,"deleted":true},{"id":11,"parent":{"id":5},"user":{"display_name":"Ada"}},{"id":9}]}
    };
    var output: TestOutput = .{};
    defer output.deinit();
    try runList(output.init(), testClient(&fake), output.lookup(), &.{ "--repository=repo", "--pull-request-id=7", "--limit=1", "--no-head" }, false);
    try std.testing.expectEqualStrings("#5  [review current] deleted\n#11 Ada [reply #5]\nok: 2 comment(s)\n", output.bytes());
}

test "api comments list handles missing parents and cycles without changing Comment values" {
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"values":[{"id":1,"parent":{"id":99},"resolution":{},"user":{"display_name":"Ada"}},{"id":2,"parent":{"id":3},"user":{"display_name":"Ada"}},{"id":3,"parent":{"id":2},"user":{"display_name":"Ada"}}]}
    };
    var output: TestOutput = .{};
    defer output.deinit();
    try runList(output.init(), testClient(&fake), output.lookup(), &.{ "--repository=repo", "--pull-request-id=7", "--no-head" }, false);
    try std.testing.expectEqualStrings("#1 Ada [reply #99] thread-state-unknown\n#2 Ada [reply #3] thread-state-unknown\n#3 Ada [reply #2] thread-state-unknown\nok: 3 comment(s)\n", output.bytes());
}

test "api comments list parses interleaved identifiers head and all page options" {
    const p = try parseList(&.{
        "--pagelen=12",       "--source-commit", "abc", "--repository=repo",        "--query",           "content.raw ~ \"text\"",
        "--no-follow",        "--page",          "3",   "--destination-commit=def", "--pull-request-id", "7",
        "--sort=-created_on", "--limit",         "20",  "--no-head",
    });
    try std.testing.expectEqualStrings("repo", p.ids.named.repository);
    try std.testing.expectEqual(@as(u64, 7), p.ids.named.pr_id);
    try std.testing.expectEqualStrings("abc", p.source.?);
    try std.testing.expectEqualStrings("def", p.destination.?);
    try std.testing.expect(p.no_head);
    try std.testing.expectEqual(@as(?u32, 12), p.opts.pagelen);
    try std.testing.expectEqual(@as(?u32, 3), p.opts.page);
    try std.testing.expectEqualStrings("content.raw ~ \"text\"", p.opts.query.?);
    try std.testing.expectEqualStrings("-created_on", p.opts.sort.?);
    try std.testing.expect(!p.opts.follow);
    try std.testing.expectEqual(@as(?usize, 20), p.opts.limit);

    const defaults = try parseList(&.{ "--pull-request-id=7", "--repository", "repo" });
    try std.testing.expectEqual(@as(?u32, 100), defaults.opts.pagelen);
    try std.testing.expect(defaults.opts.follow);
    try std.testing.expect(defaults.opts.limit == null);
    try std.testing.expect(!defaults.no_head);
}

test "api comments list rejects missing invalid and unknown options" {
    try std.testing.expectError(error.MissingRequired, parseList(&.{ "--page=2", "--pull-request-id=7" }));
    try std.testing.expectError(error.MissingValue, parseList(&.{ "--repository=repo", "--pull-request-id=7", "--sort" }));
    try std.testing.expectError(error.InvalidNumber, parseList(&.{ "--limit=-1", "--repository=repo", "--pull-request-id=7" }));
    try std.testing.expectError(error.InvalidNumber, parseList(&.{ "--page=text", "--repository=repo", "--pull-request-id=7" }));
    try std.testing.expectError(error.UnknownFlag, parseList(&.{ "--no-follow=false", "--repository=repo", "--pull-request-id=7" }));
    try std.testing.expectError(error.UnknownFlag, parseList(&.{ "--repository=repo", "--pull-request-id=7", "--unknown" }));
}

test "api comments get uses only the single endpoint and preserves authoritative outdated state" {
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"id":9,"content":{"raw":"original"},"user":{"display_name":"Ada"},"inline":{"path":"f.zig","to":4,"outdated":true}}
    };
    var output: TestOutput = .{};
    defer output.deinit();
    try runGet(output.init(), testClient(&fake), output.lookup(), &.{ "--comment-id=9", "--repository", "repo", "--pull-request-id=7" }, true);
    try std.testing.expectEqual(@as(usize, 1), fake.call_count);
    try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(0).?);
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments/9", fake.lastUrl().?);
    const parsed = try std.json.parseFromSlice(struct { state: bbr.review.ScopeState, body: []const u8 }, std.testing.allocator, output.bytes(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(bbr.review.ScopeState.outdated, parsed.value.state);
    try std.testing.expectEqualStrings("original", parsed.value.body);
}

test "api comments update and delete fail closed without ownership evidence" {
    const cases = [_]struct {
        account: bbr.http.Canned = .{ .body = test_account },
        comment: bbr.http.Canned = .{ .body = test_owned_comment },
        expected: anyerror,
        calls: usize = 2,
    }{
        .{ .comment = .{ .body = "{\"id\":9,\"user\":{\"display_name\":\"Ada\",\"uuid\":\"{foreign}\"}}" }, .expected = error.CommentOwnedByOther },
        .{ .comment = .{ .body = "{\"id\":9,\"user\":{\"uuid\":\"\"}}" }, .expected = error.CommentOwnershipUnavailable },
        .{ .comment = .{ .body = "{\"id\":9,\"user\":{\"display_name\":\"Ada\"}}" }, .expected = error.CommentOwnershipUnavailable },
        .{ .comment = .{ .body = "{\"id\":9}" }, .expected = error.CommentOwnershipUnavailable },
        .{ .account = .{ .body = "{\"uuid\":\"\"}" }, .expected = error.CommentOwnershipUnavailable, .calls = 1 },
        .{ .account = .{ .body = "{}" }, .expected = error.MalformedResponse, .calls = 1 },
        .{ .account = .{ .status = 401 }, .expected = error.Unauthorized, .calls = 1 },
        .{ .account = .{ .send_error = error.ConnectionResetByPeer }, .expected = error.ConnectionResetByPeer, .calls = 1 },
        .{ .comment = .{ .status = 404 }, .expected = error.NotFound },
        .{ .comment = .{ .body = "not JSON" }, .expected = error.MalformedResponse },
        .{ .comment = .{ .send_error = error.ConnectionResetByPeer }, .expected = error.ConnectionResetByPeer },
        .{ .comment = .{ .body = "{\"id\":9,\"deleted\":true,\"user\":{\"uuid\":\"{account}\"}}" }, .expected = error.DeletedComment },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |update| {
            const responses = [_]bbr.http.Canned{ case.account, case.comment, .{ .status = 204 } };
            var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
            var output: TestOutput = .{};
            defer output.deinit();
            const bb = testClient(&fake);
            if (update) {
                const args = test_ids ++ [_][]const u8{ "--body", "new body" };
                try std.testing.expectError(case.expected, runUpdate(output.init(), bb, output.lookup(), &args, true));
            } else {
                try std.testing.expectError(case.expected, runDelete(output.init(), bb, &test_ids, true));
            }
            try std.testing.expectEqual(case.calls, fake.call_count);
            for (0..fake.call_count) |index| try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(index).?);
            try std.testing.expectEqual(@as(usize, 0), output.len);
        }
    }
}

test "api comments owned update sends exact body once and owned delete mutates once" {
    const body = "  exact \"body\"\n```suggestion\nnew code\n```\n";
    for ([_]bool{ false, true }) |update| {
        const responses = [_]bbr.http.Canned{ .{ .body = test_account }, .{ .body = test_owned_comment }, .{ .status = 204 } };
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        var output: TestOutput = .{};
        defer output.deinit();
        if (update) {
            const args = [_][]const u8{ "--comment-id=9", "--body", body, "--pull-request-id=7", "--repository=repo" };
            try runUpdate(output.init(), testClient(&fake), output.lookup(), &args, true);
            const parsed = try std.json.parseFromSlice(struct { content: struct { raw: []const u8 } }, std.testing.allocator, fake.lastBody().?, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(body, parsed.value.content.raw);
        } else {
            try runDelete(output.init(), testClient(&fake), &.{ "--comment-id", "9", "--pull-request-id=7", "--repository", "repo" }, true);
            try std.testing.expectEqualStrings("", fake.lastBody().?);
        }
        try std.testing.expectEqual(@as(usize, 3), fake.call_count);
        try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(0).?);
        try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(1).?);
        try std.testing.expectEqual(if (update) bbr.http.client.Method.PUT else bbr.http.client.Method.DELETE, fake.methodAt(2).?);
        try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/user", fake.urlAt(0).?);
        try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments/9", fake.urlAt(1).?);
        try std.testing.expectEqualStrings(fake.urlAt(1).?, fake.urlAt(2).?);
    }
}

test "api comments list head selection preserves automatic explicit and no-head behavior" {
    const page =
        \\{"values":[{"id":9,"content":{"raw":"original"},"inline":{"path":"f.zig","to":4},"links":{"code":{"href":"https://bitbucket.org/test-workspace/repo/diff/test-workspace/repo:abc..def?path=f.zig"}}}]}
    ;
    const pull_request =
        \\{"id":7,"title":"Title","state":"OPEN","author":{"display_name":"Ada","uuid":"{account}"},"source":{"branch":{"name":"source"},"commit":{"hash":"other"}},"destination":{"branch":{"name":"destination"},"commit":{"hash":"def"}},"participants":[]}
    ;
    const destination_pull_request =
        \\{"id":7,"title":"Title","state":"OPEN","author":{"display_name":"Ada","uuid":"{account}"},"source":{"branch":{"name":"source"},"commit":{"hash":"abc"}},"destination":{"branch":{"name":"destination"},"commit":{"hash":"other"}},"participants":[]}
    ;
    const cases = [_]struct {
        args: []const []const u8,
        state: bbr.review.ScopeState,
        calls: usize,
        pr_body: []const u8 = pull_request,
    }{
        .{ .args = &.{ "--repository=repo", "--pull-request-id=7" }, .state = .outdated, .calls = 2 },
        .{ .args = &.{ "--source-commit=abc", "--repository=repo", "--destination-commit=def", "--pull-request-id=7" }, .state = .current, .calls = 1 },
        .{ .args = &.{ "--no-head", "--repository=repo", "--pull-request-id=7" }, .state = .current, .calls = 1 },
        .{ .args = &.{ "--source-commit=abc", "--repository=repo", "--pull-request-id=7" }, .state = .current, .calls = 2 },
        .{ .args = &.{ "--source-commit=wrong", "--repository=repo", "--pull-request-id=7" }, .state = .outdated, .calls = 2 },
        .{ .args = &.{ "--destination-commit=def", "--repository=repo", "--pull-request-id=7" }, .state = .current, .calls = 2, .pr_body = destination_pull_request },
        .{ .args = &.{ "--destination-commit=wrong", "--repository=repo", "--pull-request-id=7" }, .state = .outdated, .calls = 2, .pr_body = destination_pull_request },
        .{ .args = &.{ "--source-commit=wrong", "--no-head", "--destination-commit=wrong", "--repository=repo", "--pull-request-id=7" }, .state = .current, .calls = 1 },
    };
    for (cases) |case| {
        const responses = [_]bbr.http.Canned{ .{ .body = case.pr_body }, .{ .body = page } };
        var fake: bbr.http.FakeHttpClient = .{ .responses = if (case.calls == 2) &responses else responses[1..] };
        var output: TestOutput = .{};
        defer output.deinit();
        try runList(output.init(), testClient(&fake), output.lookup(), case.args, true);
        try std.testing.expectEqual(case.calls, fake.call_count);
        try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments?pagelen=100", fake.lastUrl().?);
        const parsed = try std.json.parseFromSlice([]struct { state: bbr.review.ScopeState }, std.testing.allocator, output.bytes(), .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), parsed.value.len);
        try std.testing.expectEqual(case.state, parsed.value[0].state);
        if (case.calls == 2) try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7", fake.urlAt(0).?);
    }
}

test "api comments list passes page controls and stops before fetching beyond limit" {
    const page =
        \\{"values":[{"id":9},{"id":10}],"next":"https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments?page=4"}
    ;
    const responses = [_]bbr.http.Canned{ .{ .body = page }, .{ .send_error = error.UnexpectedPageFetch } };
    for ([_][]const []const u8{
        &.{ "--page=3", "--repository=repo", "--pagelen=2", "--query=id>8", "--pull-request-id=7", "--sort=-created_on", "--limit=1", "--no-head" },
        &.{ "--no-follow", "--page=3", "--repository=repo", "--pagelen=2", "--query=id>8", "--pull-request-id=7", "--sort=-created_on", "--no-head" },
    }, 0..) |args, index| {
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        var output: TestOutput = .{};
        defer output.deinit();
        try runList(output.init(), testClient(&fake), output.lookup(), args, true);
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
        try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments?pagelen=2&page=3&q=id%3E8&sort=-created_on", fake.lastUrl().?);
        const parsed = try std.json.parseFromSlice([]struct { id: u64 }, std.testing.allocator, output.bytes(), .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(if (index == 0) @as(usize, 1) else @as(usize, 2), parsed.value.len);
        try std.testing.expectEqual(@as(u64, 9), parsed.value[0].id);
    }
}

test "api comments create accepts scope before body and keeps literal global flag values" {
    for ([_][]const u8{ "x", "--json", "--help" }) |body| {
        var fake: bbr.http.FakeHttpClient = .{ .status = 201, .body = "{\"id\":9}" };
        var output: TestOutput = .{};
        defer output.deinit();
        try runCreate(output.init(), testClient(&fake), output.lookup(), &.{
            "--path", "f", "--to", "1", "--body", body, "--pull-request-id=7", "--repository=repo",
        }, true);
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
        try std.testing.expectEqual(bbr.http.client.Method.POST, fake.last_method.?);
        try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments", fake.lastUrl().?);
        const parsed = try std.json.parseFromSlice(struct {
            content: struct { raw: []const u8 },
            @"inline": struct { path: []const u8, to: u32 },
        }, std.testing.allocator, fake.lastBody().?, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(body, parsed.value.content.raw);
        try std.testing.expectEqualStrings("f", parsed.value.@"inline".path);
        try std.testing.expectEqual(@as(u32, 1), parsed.value.@"inline".to);
    }
}

test "create-comment checks inline options before reading the body" {
    for ([_]bool{ false, true }) |json| {
        for ([_]struct { args: []const []const u8, err: anyerror }{
            .{ .args = &.{ "--repository=repo", "--pull-request-id=7", "--body-file=missing-comment-body.md", "--path=f" }, .err = error.MissingRequired },
            .{ .args = &.{ "--repository=repo", "--pull-request-id=7", "--body-file=missing-comment-body.md", "--path=f", "--to=1", "--from=2" }, .err = error.BadRequest },
        }) |case| {
            var fake: bbr.http.FakeHttpClient = .{};
            var output: TestOutput = .{};
            defer output.deinit();
            try std.testing.expectError(case.err, runCreate(output.init(), testClient(&fake), output.lookup(), case.args, json));
            try std.testing.expectEqual(@as(usize, 0), fake.call_count);
        }
    }
}

test "api comments parser accepts interleaved body files and scope flags but rejects unsupported flags" {
    const update = try parseComment(&.{ "--body-file", "--help", "--comment-id=9", "--repository=repo", "--pull-request-id=7" }, .update);
    try std.testing.expectEqualStrings("--help", update.body_file.?);
    const file = try parseComment(&.{ "--source-commit=abc", "--body", "--json", "--file-path=f", "--repository=repo", "--pull-request-id=7" }, .create);
    try std.testing.expectEqualStrings("--json", file.body.?);
    try std.testing.expectEqualStrings("f", file.file_path.?);
    try std.testing.expectEqualStrings("abc", file.source_commit.?);
    const reply = try parseComment(&.{ "--parent-id=9", "--repository=repo", "--body=x", "--pull-request-id=7" }, .create);
    try std.testing.expectEqual(@as(?u64, 9), reply.parent_id);
    const range = try parseComment(&.{ "--start-from=1", "--path=f", "--repository=repo", "--from=3", "--body=x", "--pull-request-id=7" }, .create);
    try std.testing.expectEqual(@as(?u32, 1), range.start_from);
    try std.testing.expectEqual(@as(?u32, 3), range.from);
    try std.testing.expectError(error.BadRequest, parseComment(&.{ "--body=x", "--comment-id=9", "--body-file=f", "--repository=repo", "--pull-request-id=7" }, .update));
    try std.testing.expectError(error.UnknownFlag, parseComment(&.{ "--path=f", "--body=x", "--comment-id=9", "--repository=repo", "--pull-request-id=7" }, .update));
    try std.testing.expectError(error.UnknownFlag, parseComment(&.{ "--body=x", "--comment-id=9", "--repository=repo", "--pull-request-id=7" }, .existing));
}

test "api comments resolve and reopen accept identifiers in any order" {
    for ([_]bool{ false, true }) |reopen| {
        var fake: bbr.http.FakeHttpClient = .{ .status = 204 };
        var output: TestOutput = .{};
        defer output.deinit();
        const args = [_][]const u8{ "--comment-id=9", "--pull-request-id", "7", "--repository=repo" };
        if (reopen) {
            try runReopen(output.init(), testClient(&fake), output.lookup(), &args, true);
        } else {
            try runResolve(output.init(), testClient(&fake), output.lookup(), &args, true);
        }
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
        try std.testing.expectEqual(if (reopen) bbr.http.client.Method.DELETE else bbr.http.client.Method.POST, fake.last_method.?);
        try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/repo/pullrequests/7/comments/9/resolve", fake.lastUrl().?);
    }
}

const adjacent_pr =
    \\{"id":42,"title":"Example","state":"OPEN","source":{"branch":{"name":"feature/example"},"repository":{"full_name":"TEST-WORKSPACE/SAMPLE"}},"destination":{"branch":{"name":"main"}}}
;
const adjacent_page = "{\"values\":[" ++ adjacent_pr ++ "]}";

fn adjacentOutput() TestOutput {
    return .{ .git = .{
        .branch = "feature/example",
        .remote_result = .{ .workspace = "Test-Workspace", .repo_slug = "sample" },
    } };
}

test "list-comments without PullRequest id reads AdjacentPullRequest Comments" {
    const responses = [_]bbr.http.Canned{
        .{ .body = adjacent_page },
        .{ .body = "{\"values\":[{\"id\":9,\"content\":{\"raw\":\"Adjacent Comment\"}}]}" },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output = adjacentOutput();
    defer output.deinit();
    try runList(output.init(), testClient(&fake), output.lookup(), &.{"--no-head"}, true);
    try std.testing.expectEqual(@as(usize, 2), fake.call_count);
    try std.testing.expect(std.mem.startsWith(u8, fake.urlAt(0).?, "https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests?"));
    try std.testing.expect(std.mem.indexOf(u8, fake.urlAt(0).?, "state%3D%22OPEN%22") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake.urlAt(0).?, "source.branch.name") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake.urlAt(0).?, "feature%2Fexample") != null);
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/42/comments?pagelen=100", fake.urlAt(1).?);
    try std.testing.expect(std.mem.indexOf(u8, output.bytes(), "Adjacent Comment") != null);
}

test "list-comments state filter keeps whole Threads in text output of the AdjacentPullRequest" {
    const responses = [_]bbr.http.Canned{
        .{ .body = adjacent_page },
        .{ .body =
        \\{"values":[{"id":1,"resolution":{},"user":{"display_name":"Ada"},"content":{"raw":"done"}},{"id":2,"parent":{"id":1},"user":{"display_name":"Ada"}},{"id":3,"user":{"display_name":"Ada"}}]}
        },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output = adjacentOutput();
    defer output.deinit();
    try runList(output.init(), testClient(&fake), output.lookup(), &.{ "--state-filter=RESOLVED", "--no-head" }, false);
    try std.testing.expectEqual(@as(usize, 2), fake.call_count);
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/42/comments?pagelen=100", fake.urlAt(1).?);
    try std.testing.expectEqualStrings("#1 Ada [review current] resolved\n  done\n#2 Ada [reply #1] resolved\nok: 2 comment(s)\n", output.bytes());
}

test "list-comments state filter option errors stop before the AdjacentPullRequest lookup" {
    var fake: bbr.http.FakeHttpClient = .{};
    var output = adjacentOutput();
    defer output.deinit();
    try std.testing.expectError(error.BadRequest, runList(output.init(), testClient(&fake), output.lookup(), &.{ "--state-filter=RESOLVED", "--limit=1" }, false));
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
    try std.testing.expect(output.context.branch == null);
}

test "list-comments AdjacentPullRequest failures keep Branch context after handler cleanup" {
    const cases = [_]struct { page: []const u8, err: anyerror }{
        .{ .page = "{\"values\":[]}", .err = error.NoAdjacentPullRequest },
        .{ .page = "{\"values\":[" ++ adjacent_pr ++ "," ++ adjacent_pr ++ "]}", .err = error.SeveralAdjacentPullRequests },
    };
    for (cases) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .body = case.page };
        var output = adjacentOutput();
        defer output.deinit();
        try std.testing.expectError(case.err, runList(output.init(), testClient(&fake), output.lookup(), &.{}, true));
        try std.testing.expectEqualStrings("feature/example", output.context.branch.?);
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
    }
}

test "list-comments with detached HEAD fails before HTTP" {
    var fake: bbr.http.FakeHttpClient = .{};
    var output = adjacentOutput();
    defer output.deinit();
    output.git.branch = error.DetachedHead;
    try std.testing.expectError(error.DetachedHead, runList(output.init(), testClient(&fake), output.lookup(), &.{}, true));
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
}

test "list-comments explicit Repository and PullRequest id skip Git" {
    var fake: bbr.http.FakeHttpClient = .{ .body = "{\"values\":[]}" };
    var output: TestOutput = .{};
    defer output.deinit();
    try runList(output.init(), testClient(&fake), output.lookup(), &.{ "--repository=sample", "--pull-request-id=7", "--no-head" }, true);
    try std.testing.expectEqual(@as(usize, 1), fake.call_count);
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/7/comments?pagelen=100", fake.lastUrl().?);
    try std.testing.expect(output.context.branch == null);
}

test "list-comments rejects foreign and absent source Repositories with the same Branch" {
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"values":[
        \\{"id":41,"title":"Fork","state":"OPEN","source":{"branch":{"name":"feature/example"},"repository":{"full_name":"test-workspace/fork"}},"destination":{"branch":{"name":"main"}}},
        \\{"id":42,"title":"Deleted","state":"OPEN","source":{"branch":{"name":"feature/example"}},"destination":{"branch":{"name":"main"}}}
        \\]}
    };
    var output = adjacentOutput();
    defer output.deinit();
    try std.testing.expectError(error.NoAdjacentPullRequest, runList(output.init(), testClient(&fake), output.lookup(), &.{}, true));
    try std.testing.expectEqualStrings("feature/example", output.context.branch.?);
    try std.testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "list-comments rejects Remote Workspace mismatch before HTTP" {
    var fake: bbr.http.FakeHttpClient = .{};
    var output = adjacentOutput();
    defer output.deinit();
    output.git.remote_result = .{ .workspace = "fork", .repo_slug = "sample" };
    try std.testing.expectError(error.WorkspaceMismatch, runList(output.init(), testClient(&fake), output.lookup(), &.{}, true));
    try std.testing.expectEqualStrings("fork", output.context.found_workspace.?);
    try std.testing.expectEqualStrings("test-workspace", output.context.selected_workspace.?);
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
}

test "Comment PullRequest id without Repository fails before Git and HTTP" {
    var fake: bbr.http.FakeHttpClient = .{};
    var output: TestOutput = .{};
    defer output.deinit();
    try std.testing.expectError(error.MissingRequired, runList(output.init(), testClient(&fake), output.lookup(), &.{"--pull-request-id=7"}, true));
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
}

test "root create-comment needs named PullRequest but Reply uses AdjacentPullRequest" {
    const responses = [_]bbr.http.Canned{ .{ .body = adjacent_page }, .{ .status = 201, .body = "{\"id\":10}" } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output = adjacentOutput();
    defer output.deinit();
    for ([_][]const []const u8{ &.{"--body=Root"}, &.{ "--repository=sample", "--body=Root" } }) |args| {
        try std.testing.expectError(error.MissingRequired, runCreate(output.init(), testClient(&fake), output.lookup(), args, true));
    }
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
    try runCreate(output.init(), testClient(&fake), output.lookup(), &.{ "--parent-id=9", "--body=Reply" }, true);
    try std.testing.expectEqual(@as(usize, 2), fake.call_count);
    try std.testing.expectEqual(bbr.http.client.Method.POST, fake.methodAt(1).?);
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/42/comments", fake.urlAt(1).?);
    const body = try std.json.parseFromSlice(struct { parent: struct { id: u64 } }, std.testing.allocator, fake.lastBody().?, .{ .ignore_unknown_fields = true });
    defer body.deinit();
    try std.testing.expectEqual(@as(u64, 9), body.value.parent.id);
}

test "list-comments explicit Repository reads Branch without Remote or Workspace check" {
    const responses = [_]bbr.http.Canned{ .{ .body = adjacent_page }, .{ .body = "{\"values\":[]}" } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output = adjacentOutput();
    defer output.deinit();
    output.git.remote_result = error.UnexpectedRemoteRead;
    try runList(output.init(), testClient(&fake), output.lookup(), &.{ "--repository=sample", "--no-head" }, true);
    try std.testing.expectEqualStrings("feature/example", output.context.branch.?);
    try std.testing.expectEqual(@as(usize, 2), fake.call_count);

    fake = .{ .responses = &responses };
    output.git.remote_result = .{ .workspace = "fork", .repo_slug = "other" };
    try runList(output.init(), testClient(&fake), output.lookup(), &.{ "--repository=sample", "--no-head" }, true);
    try std.testing.expectEqual(@as(usize, 2), fake.call_count);
    try std.testing.expect(output.context.found_workspace == null);
}

test "list-comments explicit Repository still rejects another source Repository" {
    var fake: bbr.http.FakeHttpClient = .{ .body = adjacent_page };
    var output = adjacentOutput();
    defer output.deinit();
    output.git.remote_result = error.UnexpectedRemoteRead;
    try std.testing.expectError(error.NoAdjacentPullRequest, runList(output.init(), testClient(&fake), output.lookup(), &.{"--repository=fork"}, true));
    try std.testing.expectEqualStrings("feature/example", output.context.branch.?);
    try std.testing.expect(std.mem.indexOf(u8, fake.lastUrl().?, "/test-workspace/fork/pullrequests?") != null);
}

test "delete-comment keeps named PullRequest required" {
    var fake: bbr.http.FakeHttpClient = .{};
    var output: TestOutput = .{};
    defer output.deinit();
    try std.testing.expectError(error.MissingRequired, runDelete(output.init(), testClient(&fake), &.{"--comment-id=9"}, true));
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
}

test "get update resolve and reopen Comment use AdjacentPullRequest" {
    const get_responses = [_]bbr.http.Canned{ .{ .body = adjacent_page }, .{ .body = test_owned_comment } };
    const update_responses = [_]bbr.http.Canned{
        .{ .body = adjacent_page }, .{ .body = test_account }, .{ .body = test_owned_comment }, .{ .status = 204 },
    };
    const resolve_responses = [_]bbr.http.Canned{ .{ .body = adjacent_page }, .{ .status = 204 } };
    const cases = [_]struct {
        handler: *const fn (std.process.Init, bbr.bitbucket.Client, adjacent.Lookup, []const []const u8, bool) anyerror!void,
        args: []const []const u8 = &.{"--comment-id=9"},
        responses: []const bbr.http.Canned,
        method: bbr.http.client.Method,
        suffix: []const u8 = "/comments/9",
    }{
        .{ .handler = runGet, .responses = &get_responses, .method = .GET },
        .{ .handler = runUpdate, .args = &.{ "--comment-id=9", "--body=Changed" }, .responses = &update_responses, .method = .PUT },
        .{ .handler = runResolve, .responses = &resolve_responses, .method = .POST, .suffix = "/comments/9/resolve" },
        .{ .handler = runReopen, .responses = &resolve_responses, .method = .DELETE, .suffix = "/comments/9/resolve" },
    };
    for (cases) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .responses = case.responses };
        var output = adjacentOutput();
        defer output.deinit();
        try case.handler(output.init(), testClient(&fake), output.lookup(), case.args, true);
        try std.testing.expectEqual(case.responses.len, fake.call_count);
        try std.testing.expectEqual(case.method, fake.last_method.?);
        try std.testing.expect(std.mem.startsWith(u8, fake.lastUrl().?, "https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/42/"));
        try std.testing.expect(std.mem.endsWith(u8, fake.lastUrl().?, case.suffix));
    }
}
