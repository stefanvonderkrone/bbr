//! `bbr api get-pull-request-snapshot`.

const std = @import("std");
const bbr = @import("bbr");
const arg = @import("args.zig");
const out = @import("output.zig");
const comments = @import("comments.zig");

pub const help =
    \\usage: bbr api get-pull-request-snapshot --pull-request REPO/ID ... [--out PATH] [--json]
    \\
    \\Read one or more PullRequests of the selected Workspace in one command.
    \\The command sends only GET requests.
    \\Repeat --pull-request for each PullRequest, such as --pull-request sample/42.
    \\The PullRequests can be in different Repositories. A repeated pair is read once.
    \\For each PullRequest, the snapshot has three parts:
    \\  details: the state, the SourceCommit, and the Reviewer Verdict of each participant
    \\  threads: each Thread with its root Comment, then its Replies, from all pages
    \\  tasks: each Task with its id, state, and content, from all pages
    \\The text output prints each Comment as list-comments prints it.
    \\A Reply shows the resolved state of its Thread root.
    \\--json prints the complete snapshot. It keeps each Comment body byte for byte.
    \\In the JSON, each part is an object with one key: complete or incomplete.
    \\An incomplete part holds the error name of the failed request.
    \\A Thread has a state: resolved, unresolved, or unknown.
    \\When the list has no root for a Thread, its state is unknown.
    \\Then the root of the Thread is its topmost listed Comment.
    \\--out PATH saves the JSON snapshot. The file records the format version and the Workspace.
    \\When a request fails, the snapshot marks that part of that PullRequest as incomplete.
    \\It shows no partial list. Without the details, the threads are incomplete too,
    \\because the ScopeState of a Comment needs the SourceCommit.
    \\With an incomplete part, the command prints and saves the snapshot.
    \\Then it fails with IncompleteSnapshot on stderr.
    \\
;

/// The format of the JSON snapshot. A reader refuses a file with another version.
pub const format_version: u32 = 1;

pub const Snapshot = struct {
    format_version: u32 = format_version,
    workspace: []const u8,
    pull_requests: []const PullRequestSnapshot,
};

pub const PullRequestSnapshot = struct {
    repository: []const u8,
    id: u64,
    details: Part(Details),
    threads: Part([]const Thread),
    tasks: Part([]const bbr.bitbucket.types.Task),

    fn incompleteParts(self: PullRequestSnapshot) usize {
        var count: usize = 0;
        if (self.details == .incomplete) count += 1;
        if (self.threads == .incomplete) count += 1;
        if (self.tasks == .incomplete) count += 1;
        return count;
    }
};

/// A part holds either its complete content or the error name of the failed read, never a partial list.
pub fn Part(comptime T: type) type {
    return union(enum) {
        complete: T,
        incomplete: Incomplete,
    };
}

pub const Incomplete = struct { @"error": []const u8 };

pub const Details = struct {
    state: []const u8,
    source_commit: []const u8,
    destination_commit: []const u8,
    reviewer_verdicts: []const bbr.bitbucket.types.ReviewerVerdictEntry,
};

pub const Thread = struct {
    state: comments.ThreadState,
    root: bbr.review.Comment,
    replies: []const bbr.review.Comment,
};

const Target = struct { repository: []const u8, id: u64 };

const Args = struct {
    targets: []const Target,
    out_path: ?[]const u8 = null,
};

fn parse(a: std.mem.Allocator, args: []const []const u8) !Args {
    var cur: arg.Cursor = .{ .args = args };
    var targets: std.ArrayList(Target) = .empty;
    var out_path: ?[]const u8 = null;
    while (cur.peek()) |raw| {
        const f = arg.splitFlag(raw) orelse return error.UnknownFlag;
        _ = cur.next();
        if (std.mem.eql(u8, f.name, "pull-request")) {
            const target = try parseTarget(try arg.takeValue(&cur, f));
            for (targets.items) |seen| {
                if (seen.id == target.id and std.mem.eql(u8, seen.repository, target.repository)) break;
            } else try targets.append(a, target);
        } else if (std.mem.eql(u8, f.name, "out")) {
            try arg.setOption([]const u8, &out_path, try arg.takeValue(&cur, f));
        } else return error.UnknownFlag;
    }
    if (targets.items.len == 0) return error.MissingRequired;
    return .{ .targets = targets.items, .out_path = out_path };
}

fn parseTarget(value: []const u8) !Target {
    const slash = std.mem.indexOfScalar(u8, value, '/') orelse return error.BadRequest;
    if (slash == 0) return error.BadRequest;
    return .{ .repository = value[0..slash], .id = try arg.parseU64(value[slash + 1 ..]) };
}

pub fn run(init: std.process.Init, bb: bbr.bitbucket.Client, args: []const []const u8, json: bool) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a, args);

    const pull_requests = try a.alloc(PullRequestSnapshot, p.targets.len);
    var incomplete: usize = 0;
    for (pull_requests, p.targets) |*pull_request, target| {
        pull_request.* = try read(a, bb, target);
        incomplete += pull_request.incompleteParts();
    }
    const snapshot: Snapshot = .{ .workspace = bb.cred.workspace, .pull_requests = pull_requests };
    const encoded = try std.json.Stringify.valueAlloc(a, snapshot, .{ .emit_null_optional_fields = false });
    if (p.out_path) |path| try out.writeFile(init.io, encoded, path);
    if (json) {
        try out.printLine(init, "{s}", .{encoded});
    } else {
        try printText(init, a, snapshot, incomplete);
    }
    if (incomplete != 0) return bbr.cli_failure.fail(init.io, bb.diagnostic, .execute, .{ .zig = error.IncompleteSnapshot }, @src(), writeIncomplete, .{incomplete});
}

/// Each failed part already has its record, so the summary goes out as `error.Reported` with its own message.
fn writeIncomplete(writer: *std.Io.Writer, incomplete: usize) !void {
    try writer.print("bbr api get-pull-request-snapshot: IncompleteSnapshot ({d} incomplete part(s))\n", .{incomplete});
}

fn read(a: std.mem.Allocator, bb: bbr.bitbucket.Client, target: Target) !PullRequestSnapshot {
    var snapshot: PullRequestSnapshot = .{
        .repository = target.repository,
        .id = target.id,
        .details = undefined,
        .threads = undefined,
        .tasks = undefined,
    };
    if (bb.getPullRequest(a, target.repository, target.id)) |pr| {
        snapshot.details = .{ .complete = .{
            .state = pr.state,
            .source_commit = pr.source_commit,
            .destination_commit = pr.destination_commit,
            .reviewer_verdicts = pr.reviewer_verdicts orelse &.{},
        } };
        const head: bbr.bitbucket.types.HeadCommits = .{ .source = pr.source_commit, .destination = pr.destination_commit };
        snapshot.threads = if (bb.getCommentsPage(a, target.repository, target.id, head, .{})) |items|
            .{ .complete = try threads(a, items) }
        else |err|
            try failed([]const Thread, bb, err);
    } else |err| {
        snapshot.details = try failed(Details, bb, err);
        snapshot.threads = .{ .incomplete = snapshot.details.incomplete };
    }
    snapshot.tasks = if (bb.listTasks(a, target.repository, target.id, .{})) |items|
        .{ .complete = items }
    else |err|
        try failed([]const bbr.bitbucket.types.Task, bb, err);
    return snapshot;
}

/// Record the failed read once and mark its part. Allocation failure and cancelation stop the command.
fn failed(comptime T: type, bb: bbr.bitbucket.Client, err: anyerror) !Part(T) {
    switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => {
            _ = bb.diagnostic.failure(.execute, .{ .zig = err }, @src());
            return .{ .incomplete = .{ .@"error" = @errorName(err) } };
        },
    }
}

fn threads(a: std.mem.Allocator, items: []const bbr.review.Comment) ![]const Thread {
    const places = try comments.threadPlaces(a, items);
    const slots = try a.alloc(usize, items.len);
    var heads: std.ArrayList(usize) = .empty;
    for (places, 0..) |place, i| {
        if (place.head != i) continue;
        slots[i] = heads.items.len;
        try heads.append(a, i);
    }
    const replies = try a.alloc(std.ArrayList(bbr.review.Comment), heads.items.len);
    @memset(replies, .empty);
    for (items, places, 0..) |c, place, i| {
        if (place.head != i) try replies[slots[place.head]].append(a, c);
    }
    const result = try a.alloc(Thread, heads.items.len);
    for (result, heads.items, replies) |*thread, head, thread_replies| {
        thread.* = .{ .state = places[head].state, .root = items[head], .replies = thread_replies.items };
    }
    return result;
}

fn printText(init: std.process.Init, a: std.mem.Allocator, snapshot: Snapshot, incomplete: usize) !void {
    for (snapshot.pull_requests, 0..) |pr, index| {
        if (index != 0) try out.printLine(init, "", .{});
        switch (pr.details) {
            .complete => |details| {
                try out.printLine(init, "{s}/{d} [{s}] source {s}", .{ pr.repository, pr.id, details.state, details.source_commit });
                for (details.reviewer_verdicts) |entry| try out.printLine(init, "verdict {s} {s}", .{ entry.account_uuid, @tagName(entry.verdict) });
            },
            .incomplete => |failure| {
                try out.printLine(init, "{s}/{d}", .{ pr.repository, pr.id });
                try out.printLine(init, "incomplete: details ({s})", .{failure.@"error"});
            },
        }
        switch (pr.threads) {
            .complete => |list| for (list) |thread| {
                try comments.printCommentBlock(init, a, thread.root, thread.state);
                for (thread.replies) |reply| try comments.printCommentBlock(init, a, reply, thread.state);
            },
            .incomplete => |failure| try out.printLine(init, "incomplete: threads ({s})", .{failure.@"error"}),
        }
        switch (pr.tasks) {
            .complete => |list| for (list) |task| try out.printLine(init, "task #{d} [{s}] {s}", .{ task.id, @tagName(task.state), out.firstLine(task.content) }),
            .incomplete => |failure| try out.printLine(init, "incomplete: tasks ({s})", .{failure.@"error"}),
        }
    }
    if (incomplete == 0) {
        try out.printLine(init, "ok: {d} pull request(s)", .{snapshot.pull_requests.len});
    } else {
        try out.printLine(init, "incomplete: {d} pull request(s), {d} incomplete part(s)", .{ snapshot.pull_requests.len, incomplete });
    }
}

/// Captures stdout and sends file creation, file writes, and file close to `std.testing.io`.
const TestOutput = struct {
    buffer: [16384]u8 = undefined,
    len: usize = 0,
    stderr_buffer: [512]u8 = undefined,
    stderr_len: usize = 0,

    const real = std.testing.io;
    const vtable: std.Io.VTable = blk: {
        var table = std.Io.failing.vtable.*;
        table.operate = operate;
        table.dirCreateFile = dirCreateFile;
        table.fileClose = fileClose;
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

    fn stderrBytes(self: *const TestOutput) []const u8 {
        return self.stderr_buffer[0..self.stderr_len];
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const write = switch (operation) {
            .file_write_streaming => |write| write,
            else => unreachable,
        };
        const self: *TestOutput = @ptrCast(@alignCast(userdata.?));
        const buffer: []u8, const len: *usize = if (write.file.handle == std.Io.File.stdout().handle)
            .{ &self.buffer, &self.len }
        else if (write.file.handle == std.Io.File.stderr().handle)
            .{ &self.stderr_buffer, &self.stderr_len }
        else
            return real.vtable.operate(real.userdata, operation);
        var writer = std.Io.Writer.fixed(buffer[len.*..]);
        const written = writeParts(&writer, write.header, write.data, write.splat) catch |err| switch (err) {
            error.WriteFailed => return .{ .file_write_streaming = error.NoSpaceLeft },
        };
        len.* += written;
        return .{ .file_write_streaming = written };
    }

    fn writeParts(writer: *std.Io.Writer, header: []const u8, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        try writer.writeAll(header);
        for (data, 0..) |part, index| {
            for (0..if (index + 1 == data.len) splat else 1) |_| try writer.writeAll(part);
        }
        return writer.buffered().len;
    }

    fn dirCreateFile(_: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        return real.vtable.dirCreateFile(real.userdata, dir, path, options);
    }

    fn fileClose(_: ?*anyopaque, files: []const std.Io.File) void {
        real.vtable.fileClose(real.userdata, files);
    }
};

fn testClient(fake: *bbr.http.FakeHttpClient) bbr.bitbucket.Client {
    return bbr.bitbucket.Client.init(fake.httpClient(), .{
        .username = "test@example.test",
        .token = "test-token",
        .workspace = "test-workspace",
    });
}

fn testPullRequest(comptime id: []const u8, comptime source: []const u8, comptime participants: []const u8) []const u8 {
    return "{\"id\":" ++ id ++ ",\"title\":\"Title\",\"state\":\"OPEN\",\"author\":{\"display_name\":\"Ada\",\"uuid\":\"{author}\"}," ++
        "\"source\":{\"branch\":{\"name\":\"feature\"},\"commit\":{\"hash\":\"" ++ source ++ "\"}}," ++
        "\"destination\":{\"branch\":{\"name\":\"main\"},\"commit\":{\"hash\":\"base\"}},\"participants\":" ++ participants ++ "}";
}

const sample_pull_request = testPullRequest("42", "abc123", "[{\"user\":{\"uuid\":\"{reviewer}\"},\"approved\":true,\"state\":\"approved\"},{\"user\":{\"uuid\":\"{other}\"},\"state\":\"changes_requested\"},{\"user\":{\"uuid\":\"{watcher}\"}}]");
const other_pull_request = testPullRequest("7", "def456", "[]");
const sample_comments =
    \\{"values":[
    \\{"id":2,"parent":{"id":1},"user":{"display_name":"Bo","uuid":"{bo}"},"content":{"raw":"first reply"}},
    \\{"id":1,"user":{"display_name":"Ada","uuid":"{ada}"},"inline":{"path":"f.zig","to":8},"content":{"raw":"root"},"resolution":{}},
    \\{"id":3,"user":{"display_name":"Ada"},"inline":{"path":"f.zig","from":4,"outdated":true},"content":{"raw":"old side"}},
    \\{"id":4,"parent":{"id":1},"user":{"display_name":"Ada"},"content":{"raw":"second reply"}}
    \\],"next":"https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/42/comments?page=2"}
;
const sample_comments_last =
    \\{"values":[
    \\{"id":5,"deleted":true},
    \\{"id":6,"parent":{"id":5},"user":{"display_name":"Bo"},"content":{"raw":"under a deleted root"}},
    \\{"id":7,"user":{"display_name":"Bo"},"content":{"raw":"file note"},"inline":{"path":"g.zig"}}
    \\]}
;
const sample_tasks =
    \\{"values":[{"id":31,"content":{"raw":"Add a test.\nWith detail."},"state":"UNRESOLVED"},{"id":32,"content":{"raw":"Rename it."},"state":"RESOLVED"}]}
;
const other_comments =
    \\{"values":[{"id":9,"user":{"display_name":"Cy"},"content":{"raw":"review note"}}]}
;
const empty_page =
    \\{"values":[]}
;
const two_pull_requests = [_][]const u8{ "--pull-request", "sample/42", "--pull-request=other/7" };

fn twoPullRequestResponses() [7]bbr.http.Canned {
    return .{
        .{ .body = sample_pull_request }, .{ .body = sample_comments }, .{ .body = sample_comments_last }, .{ .body = sample_tasks },
        .{ .body = other_pull_request },  .{ .body = other_comments },  .{ .body = empty_page },
    };
}

fn parseSnapshot(bytes: []const u8) !std.json.Parsed(Snapshot) {
    return std.json.parseFromSlice(Snapshot, std.testing.allocator, bytes, .{ .allocate = .alloc_always });
}

fn ids(list: []const bbr.review.Comment) [8]u64 {
    var result: [8]u64 = @splat(0);
    for (list, 0..) |c, i| result[i] = c.id;
    return result;
}

test "get-pull-request-snapshot reads two PullRequests in different Repositories in one command" {
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), &two_pull_requests, true);
    try std.testing.expectEqual(@as(usize, 7), fake.call_count);
    const base = "https://api.bitbucket.org/2.0/repositories/test-workspace/";
    for ([_][]const u8{
        base ++ "sample/pullrequests/42",
        base ++ "sample/pullrequests/42/comments?pagelen=100",
        base ++ "sample/pullrequests/42/comments?page=2",
        base ++ "sample/pullrequests/42/tasks?pagelen=100",
        base ++ "other/pullrequests/7",
        base ++ "other/pullrequests/7/comments?pagelen=100",
        base ++ "other/pullrequests/7/tasks?pagelen=100",
    }, 0..) |url, index| try std.testing.expectEqualStrings(url, fake.urlAt(index).?);

    const parsed = try parseSnapshot(output.bytes());
    defer parsed.deinit();
    const snapshot = parsed.value;
    try std.testing.expectEqual(@as(usize, 2), snapshot.pull_requests.len);
    const sample = snapshot.pull_requests[0];
    const other = snapshot.pull_requests[1];
    try std.testing.expectEqualStrings("sample", sample.repository);
    try std.testing.expectEqual(@as(u64, 42), sample.id);
    try std.testing.expectEqualStrings("other", other.repository);
    try std.testing.expectEqual(@as(u64, 7), other.id);

    try std.testing.expectEqualStrings("abc123", sample.details.complete.source_commit);
    try std.testing.expectEqualStrings("OPEN", sample.details.complete.state);
    const verdicts = sample.details.complete.reviewer_verdicts;
    try std.testing.expectEqual(@as(usize, 3), verdicts.len);
    for (verdicts, [_][]const u8{ "{reviewer}", "{other}", "{watcher}" }, [_]bbr.bitbucket.types.ReviewerVerdict{ .approved, .changes_requested, .no_verdict }) |entry, uuid, verdict| {
        try std.testing.expectEqualStrings(uuid, entry.account_uuid);
        try std.testing.expectEqual(verdict, entry.verdict);
    }
    try std.testing.expectEqualStrings("def456", other.details.complete.source_commit);
    try std.testing.expectEqual(@as(usize, 0), other.details.complete.reviewer_verdicts.len);

    const sample_threads = sample.threads.complete;
    try std.testing.expectEqual(@as(usize, 4), sample_threads.len);
    try std.testing.expectEqual(@as(u64, 1), sample_threads[0].root.id);
    try std.testing.expectEqual(comments.ThreadState.resolved, sample_threads[0].state);
    try std.testing.expectEqualSlices(u64, &.{ 2, 4 }, ids(sample_threads[0].replies)[0..2]);
    try std.testing.expectEqual(@as(u64, 3), sample_threads[1].root.id);
    try std.testing.expectEqual(@as(usize, 0), sample_threads[1].replies.len);
    try std.testing.expectEqual(@as(u64, 5), sample_threads[2].root.id);
    try std.testing.expectEqualSlices(u64, &.{6}, ids(sample_threads[2].replies)[0..1]);
    try std.testing.expectEqual(@as(u64, 7), sample_threads[3].root.id);
    try std.testing.expectEqual(@as(usize, 1), other.threads.complete.len);
    try std.testing.expectEqual(@as(u64, 9), other.threads.complete[0].root.id);

    const tasks = sample.tasks.complete;
    try std.testing.expectEqual(@as(usize, 2), tasks.len);
    try std.testing.expectEqual(@as(u64, 31), tasks[0].id);
    try std.testing.expectEqualStrings("Add a test.\nWith detail.", tasks[0].content);
    try std.testing.expectEqual(bbr.bitbucket.types.TaskState.unresolved, tasks[0].state);
    try std.testing.expectEqual(@as(u64, 32), tasks[1].id);
    try std.testing.expectEqualStrings("Rename it.", tasks[1].content);
    try std.testing.expectEqual(bbr.bitbucket.types.TaskState.resolved, tasks[1].state);
    try std.testing.expectEqual(@as(usize, 0), other.tasks.complete.len);
}

test "get-pull-request-snapshot keeps the id author CommentScope ScopeState resolved and deleted state of each Comment" {
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), &two_pull_requests, true);
    const parsed = try parseSnapshot(output.bytes());
    defer parsed.deinit();
    const threads_ = parsed.value.pull_requests[0].threads.complete;
    const other_threads = parsed.value.pull_requests[1].threads.complete;
    const Expected = struct { comment: bbr.review.Comment, id: u64, author: []const u8, scope: []const u8, state: bbr.review.ScopeState, resolved: bool, deleted: bool };
    for ([_]Expected{
        .{ .comment = threads_[0].root, .id = 1, .author = "Ada", .scope = "inline", .state = .current, .resolved = true, .deleted = false },
        .{ .comment = threads_[0].replies[0], .id = 2, .author = "Bo", .scope = "reply", .state = .current, .resolved = false, .deleted = false },
        .{ .comment = threads_[0].replies[1], .id = 4, .author = "Ada", .scope = "reply", .state = .current, .resolved = false, .deleted = false },
        .{ .comment = threads_[1].root, .id = 3, .author = "Ada", .scope = "inline", .state = .outdated, .resolved = false, .deleted = false },
        .{ .comment = threads_[2].root, .id = 5, .author = "", .scope = "review", .state = .current, .resolved = false, .deleted = true },
        .{ .comment = threads_[2].replies[0], .id = 6, .author = "Bo", .scope = "reply", .state = .current, .resolved = false, .deleted = false },
        .{ .comment = threads_[3].root, .id = 7, .author = "Bo", .scope = "file", .state = .current, .resolved = false, .deleted = false },
        .{ .comment = other_threads[0].root, .id = 9, .author = "Cy", .scope = "review", .state = .current, .resolved = false, .deleted = false },
    }) |case| {
        try std.testing.expectEqual(case.id, case.comment.id);
        try std.testing.expectEqualStrings(case.author, case.comment.author);
        const scope: []const u8 = if (case.comment.parent_id != null) "reply" else @tagName(case.comment.effectiveScope());
        try std.testing.expectEqualStrings(case.scope, scope);
        try std.testing.expectEqual(case.state, case.comment.state);
        try std.testing.expectEqual(case.resolved, case.comment.resolved);
        try std.testing.expectEqual(case.deleted, case.comment.deleted);
    }
    try std.testing.expectEqualStrings("{ada}", threads_[0].root.author_uuid.?);
    try std.testing.expectEqual(@as(?u32, 8), threads_[0].root.effectiveScope().@"inline".to);
    try std.testing.expectEqual(@as(?u32, 4), threads_[1].root.effectiveScope().@"inline".from);
    try std.testing.expectEqualStrings("g.zig", threads_[3].root.effectiveScope().file.path);
    try std.testing.expectEqual(comments.ThreadState.unresolved, threads_[2].state);
}

test "get-pull-request-snapshot text output uses the list-comments Comment blocks" {
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), &two_pull_requests, false);
    try std.testing.expectEqualStrings(
        "sample/42 [OPEN] source abc123\n" ++
            "verdict {reviewer} approved\n" ++
            "verdict {other} changes_requested\n" ++
            "verdict {watcher} no_verdict\n" ++
            "#1 Ada [f.zig:new:8 current] resolved\n  root\n" ++
            "#2 Bo [reply #1] resolved\n  first reply\n" ++
            "#4 Ada [reply #1] resolved\n  second reply\n" ++
            "#3 Ada [f.zig:old:4 outdated]\n  old side\n" ++
            "#5  [review current] deleted\n" ++
            "#6 Bo [reply #5]\n  under a deleted root\n" ++
            "#7 Bo [g.zig current]\n  file note\n" ++
            "task #31 [unresolved] Add a test.\n" ++
            "task #32 [resolved] Rename it.\n" ++
            "\n" ++
            "other/7 [OPEN] source def456\n" ++
            "#9 Cy [review current]\n  review note\n" ++
            "ok: 2 pull request(s)\n",
        output.bytes(),
    );
}

test "get-pull-request-snapshot JSON keeps the raw body of a Comment byte for byte" {
    const raw = "  exact \"body\" \\ end\r\n\ttab \u{00fc}\u{1f600}\n\n```suggestion\nnew\n```\n";
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try std.json.Stringify.value(raw, .{}, &encoded.writer);
    const page = try std.fmt.allocPrint(std.testing.allocator, "{{\"values\":[{{\"id\":1,\"content\":{{\"raw\":{s}}}}}]}}", .{encoded.written()});
    defer std.testing.allocator.free(page);
    const responses = [_]bbr.http.Canned{ .{ .body = other_pull_request }, .{ .body = page }, .{ .body = empty_page } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), &.{ "--pull-request", "other/7" }, true);
    const parsed = try parseSnapshot(output.bytes());
    defer parsed.deinit();
    try std.testing.expectEqualSlices(u8, raw, parsed.value.pull_requests[0].threads.complete[0].root.body);
}

test "get-pull-request-snapshot groups a Reply without a listed root and a parent cycle into Threads of unknown state" {
    const page =
        \\{"values":[{"id":3,"parent":{"id":4}},{"id":1,"parent":{"id":99}},{"id":4,"parent":{"id":3}},{"id":2,"parent":{"id":1}},{"id":5,"parent":{"id":4}}]}
    ;
    const responses = [_]bbr.http.Canned{ .{ .body = other_pull_request }, .{ .body = page }, .{ .body = empty_page } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), &.{ "--pull-request", "other/7" }, true);
    const parsed = try parseSnapshot(output.bytes());
    defer parsed.deinit();
    const list = parsed.value.pull_requests[0].threads.complete;
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(u64, 3), list[0].root.id);
    try std.testing.expectEqualSlices(u64, &.{ 4, 5 }, ids(list[0].replies)[0..2]);
    try std.testing.expectEqual(@as(u64, 1), list[1].root.id);
    try std.testing.expectEqualSlices(u64, &.{2}, ids(list[1].replies)[0..1]);
    for (list) |thread| try std.testing.expectEqual(comments.ThreadState.unknown, thread.state);
}

fn tmpPath(tmp: std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
}

test "get-pull-request-snapshot marks a failed page fetch incomplete, prints and saves the snapshot, then fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    for ([_]bool{ false, true }) |json| {
        const responses = [_]bbr.http.Canned{
            .{ .body = sample_pull_request }, .{ .body = sample_comments }, .{ .status = 500 }, .{ .body = sample_tasks },
            .{ .status = 404 },               .{ .body = empty_page },
        };
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        var output: TestOutput = .{};
        try std.testing.expectError(error.Reported, run(output.init(), testClient(&fake), &.{ "--pull-request=sample/42", "--out", path, "--pull-request=other/7" }, json));
        try std.testing.expectEqual(@as(usize, 6), fake.call_count);
        try std.testing.expectEqualStrings("bbr api get-pull-request-snapshot: IncompleteSnapshot (3 incomplete part(s))\n", output.stderrBytes());

        const saved = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(saved);
        if (json) try std.testing.expectEqualStrings(saved, std.mem.trimEnd(u8, output.bytes(), "\n"));
        const parsed = try parseSnapshot(saved);
        defer parsed.deinit();
        const sample = parsed.value.pull_requests[0];
        const other = parsed.value.pull_requests[1];
        try std.testing.expectEqualStrings("abc123", sample.details.complete.source_commit);
        try std.testing.expectEqualStrings("ServerError", sample.threads.incomplete.@"error");
        try std.testing.expectEqual(@as(usize, 2), sample.tasks.complete.len);
        try std.testing.expectEqualStrings("NotFound", other.details.incomplete.@"error");
        try std.testing.expectEqualStrings("NotFound", other.threads.incomplete.@"error");
        try std.testing.expectEqual(@as(usize, 0), other.tasks.complete.len);
        try std.testing.expect(std.mem.indexOf(u8, saved, "\"id\":1,") == null);

        if (!json) try std.testing.expectEqualStrings(
            "sample/42 [OPEN] source abc123\n" ++
                "verdict {reviewer} approved\n" ++
                "verdict {other} changes_requested\n" ++
                "verdict {watcher} no_verdict\n" ++
                "incomplete: threads (ServerError)\n" ++
                "task #31 [unresolved] Add a test.\n" ++
                "task #32 [resolved] Rename it.\n" ++
                "\n" ++
                "other/7\n" ++
                "incomplete: details (NotFound)\n" ++
                "incomplete: threads (NotFound)\n" ++
                "incomplete: 2 pull request(s), 3 incomplete part(s)\n",
            output.bytes(),
        );
    }
}

test "get-pull-request-snapshot --out writes the JSON snapshot with its format version and Workspace" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), &(two_pull_requests ++ [_][]const u8{ "--out", path }), false);
    try std.testing.expect(std.mem.endsWith(u8, output.bytes(), "ok: 2 pull request(s)\n"));
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(saved);
    const Header = struct { format_version: u32, workspace: []const u8 };
    const header = try std.json.parseFromSlice(Header, std.testing.allocator, saved, .{ .ignore_unknown_fields = true });
    defer header.deinit();
    try std.testing.expectEqual(@as(u32, 1), header.value.format_version);
    try std.testing.expectEqualStrings("test-workspace", header.value.workspace);
    const parsed = try parseSnapshot(saved);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.pull_requests.len);
}

test "get-pull-request-snapshot sends only GET requests" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    for ([_]bool{ false, true }) |json| {
        for ([_]bool{ false, true }) |fail| {
            var responses = twoPullRequestResponses();
            if (fail) responses[2] = .{ .status = 500 };
            var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
            var output: TestOutput = .{};
            const result = run(output.init(), testClient(&fake), &(two_pull_requests ++ [_][]const u8{ "--out", path }), json);
            if (fail) try std.testing.expectError(error.Reported, result) else try result;
            try std.testing.expectEqual(@as(usize, 7), fake.call_count);
            for (0..fake.call_count) |index| try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(index).?);
        }
    }
}

test "get-pull-request-snapshot rejects a malformed --pull-request value before any request" {
    for ([_]struct { args: []const []const u8, err: anyerror }{
        .{ .args = &.{ "--pull-request", "sample" }, .err = error.BadRequest },
        .{ .args = &.{ "--pull-request", "/42" }, .err = error.BadRequest },
        .{ .args = &.{ "--pull-request", "sample/" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--pull-request", "sample/x" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--pull-request", "sample/4/2" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--pull-request", "sample/-1" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--pull-request=other/7", "--pull-request=sample" }, .err = error.BadRequest },
        .{ .args = &.{"--pull-request"}, .err = error.MissingValue },
        .{ .args = &.{ "--out", "snapshot.json" }, .err = error.MissingRequired },
        .{ .args = &.{ "--pull-request=other/7", "--out=a.json", "--out=b.json" }, .err = error.BadRequest },
        .{ .args = &.{ "--pull-request=other/7", "--pull-request-id=7" }, .err = error.UnknownFlag },
    }) |case| {
        var fake: bbr.http.FakeHttpClient = .{};
        var output: TestOutput = .{};
        try std.testing.expectError(case.err, run(output.init(), testClient(&fake), case.args, false));
        try std.testing.expectEqual(@as(usize, 0), fake.call_count);
        try std.testing.expectEqual(@as(usize, 0), output.len);
    }
}

test "get-pull-request-snapshot reads a repeated pair once" {
    const responses = [_]bbr.http.Canned{ .{ .body = other_pull_request }, .{ .body = empty_page }, .{ .body = empty_page } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), &.{ "--pull-request=other/7", "--pull-request", "other/7" }, false);
    try std.testing.expectEqual(@as(usize, 3), fake.call_count);
    try std.testing.expectEqualStrings("other/7 [OPEN] source def456\nok: 1 pull request(s)\n", output.bytes());
}

test "diagnostics get-pull-request-snapshot records each failed request once with its evidence and the incomplete snapshot once" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(home);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = bbr.diagnostics.Sink.init(a, std.testing.io, &env);
    defer sink.deinit();
    try std.testing.expect(sink.setEnabled(true) == .on);
    var leaf: ?bbr.diagnostic.Leaf = null;
    var responses = twoPullRequestResponses();
    responses[2] = .{ .status = 500 };
    responses[4] = .{ .status = 404 };
    responses[5] = .{ .body = empty_page };
    var fake: bbr.http.FakeHttpClient = .{ .responses = responses[0..6] };
    const bb = testClient(&fake).withDiagnostics(sink.handle(.api, .{}).withLeaf(&leaf));
    var output: TestOutput = .{};
    try std.testing.expectError(error.Reported, run(output.init(), bb, &two_pull_requests, false));
    _ = sink.setEnabled(false);

    var dir = try tmp.dir.openDir(std.testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(std.testing.io)).?;
    const bytes = try dir.readFileAlloc(std.testing.io, entry.name, a, .limited(16384));
    defer a.free(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    _ = lines.next();
    var records: std.ArrayList([]const u8) = .empty;
    defer records.deinit(a);
    while (lines.next()) |line| try records.append(a, line);
    try std.testing.expectEqual(@as(usize, 3), records.items.len);
    for (records.items, [_][]const u8{ "boundary_error=ServerError", "boundary_error=NotFound", "error=IncompleteSnapshot" }) |record, name| {
        try std.testing.expect(std.mem.indexOf(u8, record, name) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, records.items[0], "status=500") != null);
    try std.testing.expect(std.mem.indexOf(u8, records.items[1], "status=404") != null);
}
