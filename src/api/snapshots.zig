//! `bbr api get-pull-request-snapshot`.

const std = @import("std");
const bbr = @import("bbr");
const arg = @import("args.zig");
const out = @import("output.zig");
const comments = @import("comments.zig");
const adjacent = @import("adjacent.zig");

pub const help =
    \\usage: bbr api get-pull-request-snapshot [--pull-request REPO/ID ...] [--since PATH] [--out PATH] [--json]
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
    \\It prints each Task as a header line, then every content line with a two-space indent.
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
    \\--since PATH reports only the changes since a saved snapshot.
    \\Without --pull-request, --since reads the PullRequest pairs from the file.
    \\Without --since, at least one --pull-request is required.
    \\The report lists new Threads and Replies, edited and deleted Comments, and Thread and ScopeState changes.
    \\It also lists new, deleted, and changed Tasks, changed Reviewer Verdicts, and changed SourceCommits.
    \\It also lists a changed PullRequest state, such as OPEN to MERGED.
    \\An account that is not a participant counts as no_verdict.
    \\The report prints before --out saves the new snapshot.
    \\A PullRequest absent from the file shows all its content as new.
    \\An incomplete part on either side is not compared. The report names each error.
    \\When only the saved part is incomplete, the report shows the whole current part once.
    \\The text marks it as "not compared: NAME (saved ERROR), current content:".
    \\The JSON key of that part is not_compared_current. The exit status stays 0.
    \\The report prints every line of each Comment body and each Task.
    \\--json with --since prints the changes. --out still saves the new snapshot.
    \\--since and --out can name the same file.
    \\An incomplete new snapshot does not replace that file.
    \\A missing file, an unknown format version, or another Workspace fails before a request.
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

pub const Task = bbr.bitbucket.types.Task;
pub const ReviewerVerdict = bbr.bitbucket.types.ReviewerVerdict;
pub const Delta = struct { workspace: []const u8, pull_requests: []const PullRequestDelta };
pub const PullRequestDelta = struct {
    repository: []const u8,
    id: u64,
    saved: bool,
    details: Comparison(DetailsDelta, Details),
    threads: Comparison(ThreadsDelta, []const Thread),
    tasks: Comparison(TasksDelta, []const Task),

    fn notComparedParts(self: PullRequestDelta) usize {
        return @as(usize, @intFromBool(self.details != .compared)) + @intFromBool(self.threads != .compared) + @intFromBool(self.tasks != .compared);
    }
};
pub fn Comparison(comptime Change: type, comptime Content: type) type {
    return union(enum) {
        compared: Change,
        /// Only the saved part is incomplete. The report shows the whole current part once, so no feedback is lost.
        not_compared_current: struct { saved: []const u8, current: Content },
        not_compared: NotCompared,
    };
}
/// The new part is incomplete. `saved` names the error of the saved part when it is incomplete too.
pub const NotCompared = struct { saved: ?[]const u8 = null, new: []const u8 };
pub const DetailsDelta = struct {
    state: ?TextChange = null,
    source_commit: ?TextChange = null,
    reviewer_verdicts: []const VerdictChange,
};
/// `old` is null when the saved snapshot has no entry for the PullRequest.
pub const TextChange = struct { old: ?[]const u8 = null, new: []const u8 };
pub const VerdictChange = struct { account_uuid: []const u8, old: ReviewerVerdict, new: ReviewerVerdict };
pub const ThreadsDelta = struct {
    new: []const NewComments,
    edited: []const Edit,
    thread_states: []const ThreadStateChange,
    deleted: []const bbr.review.Comment,
    scope_states: []const ScopeStateChange,
};
pub const NewComments = struct { root: bbr.review.Comment, new_root: bool, state: comments.ThreadState, replies: []const bbr.review.Comment };
pub const Edit = struct { id: u64, old_body: []const u8, new_body: []const u8 };
pub const ThreadStateChange = struct { root_id: u64, old: comments.ThreadState, new: comments.ThreadState };
pub const ScopeStateChange = struct { id: u64, old: bbr.review.ScopeState, new: bbr.review.ScopeState };
pub const TasksDelta = struct { new: []const Task, deleted: []const Task, changed: []const TaskChange };
pub const TaskChange = struct { old: Task, new: Task };

fn compare(a: std.mem.Allocator, saved: ?PullRequestSnapshot, new: PullRequestSnapshot) !PullRequestDelta {
    const old = saved orelse PullRequestSnapshot{
        .repository = new.repository,
        .id = new.id,
        .details = .{ .complete = .{ .state = "", .source_commit = "", .destination_commit = "", .reviewer_verdicts = &.{} } },
        .threads = .{ .complete = &.{} },
        .tasks = .{ .complete = &.{} },
    };
    return .{
        .repository = new.repository,
        .id = new.id,
        .saved = saved != null,
        .details = notCompared(DetailsDelta, Details, old.details, new.details) orelse
            .{ .compared = try compareDetails(a, if (saved != null) old.details.complete else null, new.details.complete) },
        .threads = notCompared(ThreadsDelta, []const Thread, old.threads, new.threads) orelse
            .{ .compared = try compareThreads(a, old.threads.complete, new.threads.complete) },
        .tasks = notCompared(TasksDelta, []const Task, old.tasks, new.tasks) orelse
            .{ .compared = try compareTasks(a, old.tasks.complete, new.tasks.complete) },
    };
}

fn notCompared(comptime Change: type, comptime Content: type, saved: Part(Content), new: Part(Content)) ?Comparison(Change, Content) {
    const saved_error: ?[]const u8 = switch (saved) {
        .complete => null,
        .incomplete => |failure| failure.@"error",
    };
    return switch (new) {
        .incomplete => |failure| .{ .not_compared = .{ .saved = saved_error, .new = failure.@"error" } },
        .complete => |current| if (saved_error) |name| .{ .not_compared_current = .{ .saved = name, .current = current } } else null,
    };
}

/// Bitbucket lists each commenter as a participant with no verdict, so an absent entry equals `no_verdict`.
fn verdictOf(list: []const bbr.bitbucket.types.ReviewerVerdictEntry, uuid: []const u8) ?ReviewerVerdict {
    for (list) |entry| {
        if (std.mem.eql(u8, entry.account_uuid, uuid)) return entry.verdict;
    }
    return null;
}

fn compareDetails(a: std.mem.Allocator, saved: ?Details, new: Details) !DetailsDelta {
    const old_verdicts = if (saved) |old| old.reviewer_verdicts else &.{};
    var verdicts: std.ArrayList(VerdictChange) = .empty;
    for (new.reviewer_verdicts) |entry| {
        const old = verdictOf(old_verdicts, entry.account_uuid) orelse .no_verdict;
        if (old != entry.verdict) try verdicts.append(a, .{ .account_uuid = entry.account_uuid, .old = old, .new = entry.verdict });
    }
    for (old_verdicts) |entry| {
        if (entry.verdict != .no_verdict and verdictOf(new.reviewer_verdicts, entry.account_uuid) == null)
            try verdicts.append(a, .{ .account_uuid = entry.account_uuid, .old = entry.verdict, .new = .no_verdict });
    }
    return .{
        .state = textChange(if (saved) |old| old.state else null, new.state),
        .source_commit = textChange(if (saved) |old| old.source_commit else null, new.source_commit),
        .reviewer_verdicts = verdicts.items,
    };
}

fn textChange(old: ?[]const u8, new: []const u8) ?TextChange {
    if (old) |value| {
        if (std.mem.eql(u8, value, new)) return null;
    }
    return .{ .old = old, .new = new };
}

const CommentIndex = std.AutoHashMap(u64, bbr.review.Comment);

fn indexComments(a: std.mem.Allocator, list: []const Thread) !CommentIndex {
    var index = CommentIndex.init(a);
    errdefer index.deinit();
    for (list) |thread| {
        try index.put(thread.root.id, thread.root);
        for (thread.replies) |reply| try index.put(reply.id, reply);
    }
    return index;
}

fn compareThreads(a: std.mem.Allocator, saved: []const Thread, new: []const Thread) !ThreadsDelta {
    var old_comments = try indexComments(a, saved);
    defer old_comments.deinit();
    var new_comments = try indexComments(a, new);
    defer new_comments.deinit();
    var old_states = std.AutoHashMap(u64, comments.ThreadState).init(a);
    defer old_states.deinit();
    for (saved) |thread| try old_states.put(thread.root.id, thread.state);
    var added: std.ArrayList(NewComments) = .empty;
    var edited: std.ArrayList(Edit) = .empty;
    var states: std.ArrayList(ThreadStateChange) = .empty;
    var deleted: std.ArrayList(bbr.review.Comment) = .empty;
    var scopes: std.ArrayList(ScopeStateChange) = .empty;
    for (new) |thread| {
        const new_root = old_comments.get(thread.root.id) == null;
        var replies: std.ArrayList(bbr.review.Comment) = .empty;
        for (thread.replies) |reply| {
            if (old_comments.get(reply.id) == null) try replies.append(a, reply);
        }
        if (new_root or replies.items.len != 0)
            try added.append(a, .{ .root = thread.root, .new_root = new_root, .state = thread.state, .replies = replies.items });
        if (old_states.get(thread.root.id)) |state| {
            if (!thread.root.deleted and state != thread.state) try states.append(a, .{ .root_id = thread.root.id, .old = state, .new = thread.state });
        }
        try compareComment(a, old_comments, thread.root, &edited, &scopes);
        for (thread.replies) |reply| try compareComment(a, old_comments, reply, &edited, &scopes);
    }
    for (saved) |thread| {
        try compareDeletion(a, new_comments, thread.root, &deleted);
        for (thread.replies) |reply| try compareDeletion(a, new_comments, reply, &deleted);
    }
    return .{ .new = added.items, .edited = edited.items, .thread_states = states.items, .deleted = deleted.items, .scope_states = scopes.items };
}

fn compareComment(a: std.mem.Allocator, saved: CommentIndex, new: bbr.review.Comment, edited: *std.ArrayList(Edit), scopes: *std.ArrayList(ScopeStateChange)) !void {
    if (new.deleted) return;
    const old = saved.get(new.id) orelse return;
    if (!std.mem.eql(u8, old.body, new.body))
        try edited.append(a, .{ .id = new.id, .old_body = old.body, .new_body = new.body });
    if (old.state != new.state) try scopes.append(a, .{ .id = new.id, .old = old.state, .new = new.state });
}

fn compareDeletion(a: std.mem.Allocator, new: CommentIndex, old: bbr.review.Comment, deleted: *std.ArrayList(bbr.review.Comment)) !void {
    if (old.deleted) return;
    if (new.get(old.id)) |comment| {
        if (!comment.deleted) return;
    }
    try deleted.append(a, old);
}

fn compareTasks(a: std.mem.Allocator, saved: []const Task, new: []const Task) !TasksDelta {
    var old_tasks = std.AutoHashMap(u64, Task).init(a);
    defer old_tasks.deinit();
    var new_tasks = std.AutoHashMap(u64, Task).init(a);
    defer new_tasks.deinit();
    for (saved) |task| try old_tasks.put(task.id, task);
    for (new) |task| try new_tasks.put(task.id, task);
    var added: std.ArrayList(Task) = .empty;
    var deleted: std.ArrayList(Task) = .empty;
    var changed: std.ArrayList(TaskChange) = .empty;
    for (new) |task| {
        if (old_tasks.get(task.id)) |old| {
            if (old.state != task.state or !std.mem.eql(u8, old.content, task.content))
                try changed.append(a, .{ .old = old, .new = task });
        } else try added.append(a, task);
    }
    for (saved) |task| {
        if (new_tasks.get(task.id) == null) try deleted.append(a, task);
    }
    return .{ .new = added.items, .deleted = deleted.items, .changed = changed.items };
}

fn hasChanges(pr: PullRequestDelta) bool {
    if (pr.details == .compared) {
        const details = pr.details.compared;
        if (details.state != null or details.source_commit != null or details.reviewer_verdicts.len != 0) return true;
    }
    if (pr.threads == .compared) {
        const list = pr.threads.compared;
        if (list.new.len + list.edited.len + list.thread_states.len + list.deleted.len + list.scope_states.len != 0) return true;
    }
    if (pr.tasks == .compared) {
        const list = pr.tasks.compared;
        if (list.new.len + list.deleted.len + list.changed.len != 0) return true;
    }
    return false;
}

fn printDelta(init: std.process.Init, a: std.mem.Allocator, delta: Delta) !void {
    var changed: usize = 0;
    var incomplete: usize = 0;
    for (delta.pull_requests, 0..) |pr, index| {
        if (index != 0) try out.printLine(init, "", .{});
        const count = pr.notComparedParts();
        incomplete += count;
        const changes = hasChanges(pr);
        if (changes) changed += 1;
        if (!changes and count == 0) {
            try out.printLine(init, "{f}/{d}: no changes", .{ out.line(pr.repository), pr.id });
            continue;
        }
        try out.printLine(init, "{f}/{d}{s}", .{ out.line(pr.repository), pr.id, if (pr.saved) @as([]const u8, "") else ": not in the saved snapshot" });
        if (pr.details == .compared) {
            const details = pr.details.compared;
            if (details.state) |state| try out.printLine(init, "state {f} -> {f}", .{ out.line(state.old orelse "none"), out.line(state.new) });
            if (details.source_commit) |source| try out.printLine(init, "source {f} -> {f}", .{ out.line(source.old orelse "none"), out.line(source.new) });
            for (details.reviewer_verdicts) |verdict| try out.printLine(init, "verdict {f} {s} -> {s}", .{ out.line(verdict.account_uuid), @tagName(verdict.old), @tagName(verdict.new) });
        }
        if (pr.threads == .compared) {
            const list = pr.threads.compared;
            for (list.new) |thread| {
                try out.printLine(init, "{s} #{d}", .{ if (thread.new_root) @as([]const u8, "new thread") else "new replies in thread", thread.root.id });
                try comments.printCommentBlock(init, a, thread.root, thread.state);
                for (thread.replies) |reply| try comments.printCommentBlock(init, a, reply, thread.state);
            }
            for (list.edited) |edit| {
                try out.printLine(init, "edited #{d}", .{edit.id});
                try out.printIndented(init, "  - ", edit.old_body);
                try out.printIndented(init, "  + ", edit.new_body);
            }
            for (list.thread_states) |state| try out.printLine(init, "thread #{d} {s} -> {s}", .{ state.root_id, @tagName(state.old), @tagName(state.new) });
            for (list.deleted) |comment| try out.printLine(init, "deleted #{d} {f}", .{ comment.id, out.line(comment.author) });
            for (list.scope_states) |state| try out.printLine(init, "scope #{d} {s} -> {s}", .{ state.id, @tagName(state.old), @tagName(state.new) });
        }
        if (pr.tasks == .compared) {
            const list = pr.tasks.compared;
            for (list.new) |task| try printTaskBlock(init, "new task", task);
            for (list.deleted) |task| try printTaskBlock(init, "deleted task", task);
            for (list.changed) |task| {
                try out.printLine(init, "changed task #{d} [{s}] -> [{s}]", .{ task.new.id, @tagName(task.old.state), @tagName(task.new.state) });
                if (std.mem.eql(u8, task.old.content, task.new.content)) {
                    try out.printIndented(init, "  ", task.new.content);
                } else {
                    try out.printIndented(init, "  - ", task.old.content);
                    try out.printIndented(init, "  + ", task.new.content);
                }
            }
        }
        switch (pr.details) {
            .compared => {},
            .not_compared => |failure| try printNotCompared(init, "details", failure),
            .not_compared_current => |current| {
                try printCurrentHeader(init, "details", current.saved);
                try printDetails(init, current.current);
            },
        }
        switch (pr.threads) {
            .compared => {},
            .not_compared => |failure| try printNotCompared(init, "threads", failure),
            .not_compared_current => |current| {
                try printCurrentHeader(init, "threads", current.saved);
                try printThreads(init, a, current.current);
            },
        }
        switch (pr.tasks) {
            .compared => {},
            .not_compared => |failure| try printNotCompared(init, "tasks", failure),
            .not_compared_current => |current| {
                try printCurrentHeader(init, "tasks", current.saved);
                try printTasks(init, current.current);
            },
        }
    }
    if (incomplete == 0) {
        try out.printLine(init, "ok: {d} pull request(s), {d} with changes", .{ delta.pull_requests.len, changed });
    } else {
        try out.printLine(init, "incomplete: {d} pull request(s), {d} with changes, {d} part(s) not compared", .{ delta.pull_requests.len, changed, incomplete });
    }
}

fn printTaskBlock(init: std.process.Init, label: []const u8, task: Task) !void {
    try out.printLine(init, "{s} #{d} [{s}]", .{ label, task.id, @tagName(task.state) });
    try out.printIndented(init, "  ", task.content);
}

fn printNotCompared(init: std.process.Init, name: []const u8, failure: NotCompared) !void {
    if (failure.saved) |saved| {
        try out.printLine(init, "not compared: {s} (saved {f}, new {f})", .{ name, out.line(saved), out.line(failure.new) });
    } else try out.printLine(init, "not compared: {s} (new {f})", .{ name, out.line(failure.new) });
}

fn printCurrentHeader(init: std.process.Init, name: []const u8, saved: []const u8) !void {
    try out.printLine(init, "not compared: {s} (saved {f}), current content:", .{ name, out.line(saved) });
}

fn printDetails(init: std.process.Init, details: Details) !void {
    try out.printLine(init, "state {f}", .{out.line(details.state)});
    try out.printLine(init, "source {f}", .{out.line(details.source_commit)});
    for (details.reviewer_verdicts) |entry| try out.printLine(init, "verdict {f} {s}", .{ out.line(entry.account_uuid), @tagName(entry.verdict) });
}

fn printThreads(init: std.process.Init, a: std.mem.Allocator, list: []const Thread) !void {
    for (list) |thread| {
        try comments.printCommentBlock(init, a, thread.root, thread.state);
        for (thread.replies) |reply| try comments.printCommentBlock(init, a, reply, thread.state);
    }
}

fn printTasks(init: std.process.Init, list: []const Task) !void {
    for (list) |task| try printTaskBlock(init, "task", task);
}

const Target = struct { repository: []const u8, id: u64 };

const Args = struct {
    targets: []const Target,
    out_path: ?[]const u8 = null,
    since_path: ?[]const u8 = null,
};

fn parse(a: std.mem.Allocator, args: []const []const u8) !Args {
    var cur: arg.Cursor = .{ .args = args };
    var targets: std.ArrayList(Target) = .empty;
    var out_path: ?[]const u8 = null;
    var since_path: ?[]const u8 = null;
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
        } else if (std.mem.eql(u8, f.name, "since")) {
            try arg.setOption([]const u8, &since_path, try arg.takeValue(&cur, f));
        } else return error.UnknownFlag;
    }
    if (targets.items.len == 0 and since_path == null) return error.MissingRequired;
    return .{ .targets = targets.items, .out_path = out_path, .since_path = since_path };
}

fn parseTarget(value: []const u8) !Target {
    const slash = std.mem.indexOfScalar(u8, value, '/') orelse return error.BadRequest;
    if (slash == 0) return error.BadRequest;
    return .{ .repository = value[0..slash], .id = try arg.parseU64(value[slash + 1 ..]) };
}

pub fn run(init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var p = try parse(a, args);
    const saved: ?Snapshot = if (p.since_path) |path| try loadSaved(init.io, a, path) else null;
    if (saved) |previous| {
        if (!std.ascii.eqlIgnoreCase(previous.workspace, bb.cred.workspace)) {
            try lookup.context.setWorkspaceMismatch(.saved_snapshot, previous.workspace, bb.cred.workspace);
            return error.WorkspaceMismatch;
        }
        if (p.targets.len == 0) {
            const targets = try a.alloc(Target, previous.pull_requests.len);
            for (targets, previous.pull_requests) |*target, pr| target.* = .{ .repository = pr.repository, .id = pr.id };
            p.targets = targets;
        }
    }

    const pull_requests = try a.alloc(PullRequestSnapshot, p.targets.len);
    var incomplete: usize = 0;
    for (pull_requests, p.targets) |*pull_request, target| {
        pull_request.* = try read(a, bb, target);
        incomplete += pull_request.incompleteParts();
    }
    const snapshot: Snapshot = .{ .workspace = bb.cred.workspace, .pull_requests = pull_requests };
    const encoded = try std.json.Stringify.valueAlloc(a, snapshot, .{ .emit_null_optional_fields = false });
    var delta: ?Delta = null;
    if (saved) |previous| {
        const changes = try a.alloc(PullRequestDelta, pull_requests.len);
        for (changes, pull_requests) |*change, pr| {
            var old: ?PullRequestSnapshot = null;
            for (previous.pull_requests) |candidate| {
                if (candidate.id == pr.id and std.mem.eql(u8, candidate.repository, pr.repository)) {
                    old = candidate;
                    break;
                }
            }
            change.* = try compare(a, old, pr);
        }
        delta = .{ .workspace = bb.cred.workspace, .pull_requests = changes };
    }
    if (delta) |changes| {
        // The report goes out first. A reader that stops early then leaves the --since file in place for the next run.
        if (json) {
            try out.printLine(init, "{s}", .{try std.json.Stringify.valueAlloc(a, changes, .{ .emit_null_optional_fields = false })});
        } else try printDelta(init, a, changes);
        if (p.out_path) |path| {
            if (incomplete != 0 and try sameFile(init.io, p.since_path.?, path)) {
                try out.printWarning(init.io, "get-pull-request-snapshot", "the snapshot is incomplete, so --out did not replace the --since file", .{});
            } else try out.writeFile(init.io, encoded, path);
        }
    } else {
        if (p.out_path) |path| try out.writeFile(init.io, encoded, path);
        if (json) {
            try out.printLine(init, "{s}", .{encoded});
        } else try printText(init, a, snapshot, incomplete);
    }
    if (incomplete != 0) return bbr.cli_failure.fail(init.io, bb.diagnostic, .execute, .{ .zig = error.IncompleteSnapshot }, @src(), writeIncomplete, .{incomplete});
}

const max_snapshot_bytes = 64 * 1024 * 1024;

fn loadSaved(io: std.Io, a: std.mem.Allocator, path: []const u8) !Snapshot {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_snapshot_bytes + 1));
    const header = try parseSaved(struct { format_version: u32 }, a, bytes, .{ .ignore_unknown_fields = true });
    if (header.format_version != format_version) return error.UnknownSnapshotFormat;
    return parseSaved(Snapshot, a, bytes, .{ .allocate = .alloc_always });
}

fn parseSaved(comptime T: type, a: std.mem.Allocator, bytes: []const u8, options: std.json.ParseOptions) error{ OutOfMemory, InvalidSnapshot }!T {
    return std.json.parseFromSliceLeaky(T, a, bytes, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong, error.UnexpectedToken, error.InvalidNumber, error.Overflow, error.InvalidEnumTag, error.DuplicateField, error.UnknownField, error.MissingField, error.LengthMismatch, error.InvalidCharacter => error.InvalidSnapshot,
    };
}

/// Two paths name one file when their inodes match, so a hard link or a symlink counts as the same file.
/// `std.Io.File.Stat` has no device id. A match across two file systems only keeps the old file, which is safe.
/// The size and the times can change between the two stats, so they must not decide.
fn sameFile(io: std.Io, since: []const u8, path: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    const saved = try cwd.statFile(io, since, .{});
    const target = cwd.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return saved.inode == target.inode;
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
                try out.printLine(init, "{f}/{d} [{f}] source {f}", .{ out.line(pr.repository), pr.id, out.line(details.state), out.line(details.source_commit) });
                for (details.reviewer_verdicts) |entry| try out.printLine(init, "verdict {f} {s}", .{ out.line(entry.account_uuid), @tagName(entry.verdict) });
            },
            .incomplete => |failure| {
                try out.printLine(init, "{f}/{d}", .{ out.line(pr.repository), pr.id });
                try out.printLine(init, "incomplete: details ({f})", .{out.line(failure.@"error")});
            },
        }
        switch (pr.threads) {
            .complete => |list| try printThreads(init, a, list),
            .incomplete => |failure| try out.printLine(init, "incomplete: threads ({f})", .{out.line(failure.@"error")}),
        }
        switch (pr.tasks) {
            .complete => |list| try printTasks(init, list),
            .incomplete => |failure| try out.printLine(init, "incomplete: tasks ({f})", .{out.line(failure.@"error")}),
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
    git: bbr.git.FakeGitClient = .{},
    context: adjacent.Context = .{ .allocator = std.testing.allocator },
    /// Each later `dirStatFile` call adds this many nanoseconds to the ctime, like a chmod between two stats.
    ctime_step: i96 = 0,
    stat_calls: i96 = 0,

    fn lookup(self: *TestOutput) adjacent.Lookup {
        return .{ .git = self.git.gitClient(), .context = &self.context };
    }

    const real = std.testing.io;
    const vtable: std.Io.VTable = blk: {
        var table = std.Io.failing.vtable.*;
        table.operate = operate;
        table.dirCreateFile = dirCreateFile;
        table.fileClose = fileClose;
        table.dirOpenFile = dirOpenFile;
        table.fileReadPositional = fileReadPositional;
        table.fileStat = fileStat;
        table.dirStatFile = dirStatFile;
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
            else => return real.vtable.operate(real.userdata, operation),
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

    fn dirOpenFile(_: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        return real.vtable.dirOpenFile(real.userdata, dir, path, options);
    }

    fn fileReadPositional(_: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        return real.vtable.fileReadPositional(real.userdata, file, data, offset);
    }

    fn fileStat(_: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
        return real.vtable.fileStat(real.userdata, file);
    }

    fn dirStatFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        const self: *TestOutput = @ptrCast(@alignCast(userdata.?));
        var stat = try real.vtable.dirStatFile(real.userdata, dir, path, options);
        stat.ctime.nanoseconds += self.stat_calls * self.ctime_step;
        self.stat_calls += 1;
        return stat;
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

const delta_old_comments =
    \\{"values":[
    \\{"id":1,"user":{"display_name":"Ada","uuid":"{ada}"},"content":{"raw":"reply context"}},
    \\{"id":10,"parent":{"id":1},"user":{"display_name":"Jo"},"content":{"raw":"existing reply"}},
    \\{"id":2,"user":{"display_name":"Bo","uuid":"{bo}"},"content":{"raw":"old body\nold detail"}},
    \\{"id":3,"user":{"display_name":"Cy"},"content":{"raw":"resolve this"}},
    \\{"id":4,"user":{"display_name":"Di"},"content":{"raw":"reopen this"},"resolution":{}},
    \\{"id":5,"user":{"display_name":"Eli"},"content":{"raw":"delete this"}},
    \\{"id":6,"user":{"display_name":"Flo"},"inline":{"path":"f.zig","to":8},"content":{"raw":"scope note"}},
    \\{"id":7,"user":{"display_name":"Gil"},"content":{"raw":"removed comment"}}
    \\]}
;
const delta_new_comments =
    \\{"values":[
    \\{"id":1,"user":{"display_name":"Ada","uuid":"{ada}"},"content":{"raw":"reply context"}},
    \\{"id":10,"parent":{"id":1},"user":{"display_name":"Jo"},"content":{"raw":"existing reply"}},
    \\{"id":2,"user":{"display_name":"Bo","uuid":"{bo}"},"content":{"raw":"new body\nnew detail"}},
    \\{"id":3,"user":{"display_name":"Cy"},"content":{"raw":"resolve this"},"resolution":{}},
    \\{"id":4,"user":{"display_name":"Di"},"content":{"raw":"reopen this"}},
    \\{"id":5,"deleted":true},
    \\{"id":6,"user":{"display_name":"Flo"},"inline":{"path":"f.zig","to":8,"outdated":true},"content":{"raw":"scope note"}},
    \\{"id":8,"user":{"display_name":"Hal","uuid":"{hal}"},"content":{"raw":"new finding"}},
    \\{"id":9,"parent":{"id":1},"user":{"display_name":"Ira","uuid":"{ira}"},"content":{"raw":"new reply"}}
    \\]}
;
const delta_old_tasks =
    \\{"values":[
    \\{"id":31,"content":{"raw":"Remove task."},"state":"UNRESOLVED"},
    \\{"id":32,"content":{"raw":"Finish task."},"state":"UNRESOLVED"},
    \\{"id":33,"content":{"raw":"Old task.\nOld detail."},"state":"UNRESOLVED"}
    \\]}
;
const delta_new_tasks =
    \\{"values":[
    \\{"id":32,"content":{"raw":"Finish task."},"state":"RESOLVED"},
    \\{"id":33,"content":{"raw":"New task.\nNew detail."},"state":"UNRESOLVED"},
    \\{"id":34,"content":{"raw":"Add task."},"state":"UNRESOLVED"}
    \\]}
;
const delta_old_verdicts = "[{\"user\":{\"uuid\":\"{reviewer}\"}}]";
const delta_new_verdicts = "[{\"user\":{\"uuid\":\"{reviewer}\"},\"approved\":true,\"state\":\"approved\"}]";

test "get-pull-request-snapshot --since reports every feedback change for each of two PullRequests in text and JSON" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "delta-baseline.json");
    defer std.testing.allocator.free(path);
    const baseline_responses = [_]bbr.http.Canned{
        .{ .body = testPullRequest("42", "abc123", delta_old_verdicts) },
        .{ .body = delta_old_comments },
        .{ .body = delta_old_tasks },
        .{ .body = testPullRequest("7", "def456", delta_old_verdicts) },
        .{ .body = delta_old_comments },
        .{ .body = delta_old_tasks },
    };
    var baseline_fake: bbr.http.FakeHttpClient = .{ .responses = &baseline_responses };
    var baseline_output: TestOutput = .{};
    try run(baseline_output.init(), testClient(&baseline_fake), baseline_output.lookup(), &(two_pull_requests ++ [_][]const u8{ "--out", path }), true);
    try std.testing.expectEqual(@as(usize, 6), baseline_fake.call_count);

    const changed_responses = [_]bbr.http.Canned{
        .{ .body = testPullRequest("42", "next123", delta_new_verdicts) },
        .{ .body = delta_new_comments },
        .{ .body = delta_new_tasks },
        .{ .body = testPullRequest("7", "next456", delta_new_verdicts) },
        .{ .body = delta_new_comments },
        .{ .body = delta_new_tasks },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &changed_responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path }, false);
    try std.testing.expectEqual(@as(usize, 6), fake.call_count);
    try std.testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/42",
        fake.urlAt(0).?,
    );
    try std.testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/test-workspace/other/pullrequests/7",
        fake.urlAt(3).?,
    );
    const delta_feedback_text =
        "verdict {reviewer} no_verdict -> approved\n" ++
        "new replies in thread #1\n" ++
        "#1 Ada [review current]\n  reply context\n" ++
        "#9 Ira [reply #1]\n  new reply\n" ++
        "new thread #8\n" ++
        "#8 Hal [review current]\n  new finding\n" ++
        "edited #2\n" ++
        "  - old body\n  - old detail\n" ++
        "  + new body\n  + new detail\n" ++
        "thread #3 unresolved -> resolved\n" ++
        "thread #4 resolved -> unresolved\n" ++
        "deleted #5 Eli\n" ++
        "deleted #7 Gil\n" ++
        "scope #6 current -> outdated\n" ++
        "new task #34 [unresolved]\n  Add task.\n" ++
        "deleted task #31 [unresolved]\n  Remove task.\n" ++
        "changed task #32 [unresolved] -> [resolved]\n  Finish task.\n" ++
        "changed task #33 [unresolved] -> [unresolved]\n  - Old task.\n  - Old detail.\n  + New task.\n  + New detail.\n";
    try std.testing.expectEqualStrings(
        "sample/42\nsource abc123 -> next123\n" ++
            delta_feedback_text ++
            "\nother/7\nsource def456 -> next456\n" ++
            delta_feedback_text ++
            "ok: 2 pull request(s), 2 with changes\n",
        output.bytes(),
    );
    fake = .{ .responses = &changed_responses };
    output = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path }, true);
    try std.testing.expectEqual(@as(usize, 6), fake.call_count);
    const parsed = try std.json.parseFromSlice(Delta, std.testing.allocator, output.bytes(), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("test-workspace", parsed.value.workspace);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.pull_requests.len);
    for (parsed.value.pull_requests, [_][]const u8{ "sample", "other" }, [_]u64{ 42, 7 }, [_][]const u8{ "abc123", "def456" }, [_][]const u8{ "next123", "next456" }) |pr, repository, id, old_source, new_source| {
        try std.testing.expectEqualStrings(repository, pr.repository);
        try std.testing.expectEqual(id, pr.id);
        try std.testing.expect(pr.saved);
        const details = pr.details.compared;
        try std.testing.expectEqualStrings(old_source, details.source_commit.?.old.?);
        try std.testing.expectEqualStrings(new_source, details.source_commit.?.new);
        try std.testing.expectEqual(@as(usize, 1), details.reviewer_verdicts.len);
        const verdict = details.reviewer_verdicts[0];
        try std.testing.expectEqualStrings("{reviewer}", verdict.account_uuid);
        try std.testing.expectEqual(ReviewerVerdict.no_verdict, verdict.old);
        try std.testing.expectEqual(ReviewerVerdict.approved, verdict.new);

        const feedback = pr.threads.compared;
        try std.testing.expectEqual(@as(usize, 2), feedback.new.len);
        const reply = feedback.new[0];
        try std.testing.expect(!reply.new_root);
        try std.testing.expectEqual(comments.ThreadState.unresolved, reply.state);
        try std.testing.expectEqual(@as(u64, 1), reply.root.id);
        try std.testing.expectEqualStrings("Ada", reply.root.author);
        try std.testing.expectEqualStrings("{ada}", reply.root.author_uuid.?);
        try std.testing.expectEqualStrings("reply context", reply.root.body);
        try std.testing.expectEqual(@as(usize, 1), reply.replies.len);
        try std.testing.expectEqual(@as(u64, 9), reply.replies[0].id);
        try std.testing.expectEqual(@as(?u64, 1), reply.replies[0].parent_id);
        try std.testing.expectEqualStrings("Ira", reply.replies[0].author);
        try std.testing.expectEqualStrings("{ira}", reply.replies[0].author_uuid.?);
        try std.testing.expectEqualStrings("new reply", reply.replies[0].body);
        const finding = feedback.new[1];
        try std.testing.expect(finding.new_root);
        try std.testing.expectEqual(comments.ThreadState.unresolved, finding.state);
        try std.testing.expectEqual(@as(u64, 8), finding.root.id);
        try std.testing.expectEqual(@as(?u64, null), finding.root.parent_id);
        try std.testing.expectEqualStrings("Hal", finding.root.author);
        try std.testing.expectEqualStrings("{hal}", finding.root.author_uuid.?);
        try std.testing.expectEqualStrings("new finding", finding.root.body);
        try std.testing.expectEqual(@as(usize, 0), finding.replies.len);

        try std.testing.expectEqual(@as(usize, 1), feedback.edited.len);
        try std.testing.expectEqual(@as(u64, 2), feedback.edited[0].id);
        try std.testing.expectEqualStrings("old body\nold detail", feedback.edited[0].old_body);
        try std.testing.expectEqualStrings("new body\nnew detail", feedback.edited[0].new_body);
        try std.testing.expectEqual(@as(usize, 2), feedback.thread_states.len);
        try std.testing.expectEqual(@as(u64, 3), feedback.thread_states[0].root_id);
        try std.testing.expectEqual(comments.ThreadState.unresolved, feedback.thread_states[0].old);
        try std.testing.expectEqual(comments.ThreadState.resolved, feedback.thread_states[0].new);
        try std.testing.expectEqual(@as(u64, 4), feedback.thread_states[1].root_id);
        try std.testing.expectEqual(comments.ThreadState.resolved, feedback.thread_states[1].old);
        try std.testing.expectEqual(comments.ThreadState.unresolved, feedback.thread_states[1].new);
        try std.testing.expectEqual(@as(usize, 2), feedback.deleted.len);
        for (feedback.deleted, [_]u64{ 5, 7 }, [_][]const u8{ "Eli", "Gil" }, [_][]const u8{ "delete this", "removed comment" }) |deleted, deleted_id, author, body| {
            try std.testing.expectEqual(deleted_id, deleted.id);
            try std.testing.expectEqualStrings(author, deleted.author);
            try std.testing.expectEqualStrings(body, deleted.body);
        }
        try std.testing.expectEqual(@as(usize, 1), feedback.scope_states.len);
        try std.testing.expectEqual(@as(u64, 6), feedback.scope_states[0].id);
        try std.testing.expectEqual(bbr.review.ScopeState.current, feedback.scope_states[0].old);
        try std.testing.expectEqual(bbr.review.ScopeState.outdated, feedback.scope_states[0].new);

        const tasks = pr.tasks.compared;
        try std.testing.expectEqual(@as(usize, 1), tasks.new.len);
        try std.testing.expectEqual(@as(u64, 34), tasks.new[0].id);
        try std.testing.expectEqual(bbr.bitbucket.types.TaskState.unresolved, tasks.new[0].state);
        try std.testing.expectEqualStrings("Add task.", tasks.new[0].content);
        try std.testing.expectEqual(@as(usize, 1), tasks.deleted.len);
        try std.testing.expectEqual(@as(u64, 31), tasks.deleted[0].id);
        try std.testing.expectEqual(bbr.bitbucket.types.TaskState.unresolved, tasks.deleted[0].state);
        try std.testing.expectEqualStrings("Remove task.", tasks.deleted[0].content);
        try std.testing.expectEqual(@as(usize, 2), tasks.changed.len);
        try std.testing.expectEqual(@as(u64, 32), tasks.changed[0].old.id);
        try std.testing.expectEqual(@as(u64, 32), tasks.changed[0].new.id);
        try std.testing.expectEqual(bbr.bitbucket.types.TaskState.unresolved, tasks.changed[0].old.state);
        try std.testing.expectEqual(bbr.bitbucket.types.TaskState.resolved, tasks.changed[0].new.state);
        try std.testing.expectEqualStrings("Finish task.", tasks.changed[0].old.content);
        try std.testing.expectEqualStrings("Finish task.", tasks.changed[0].new.content);
        try std.testing.expectEqual(@as(u64, 33), tasks.changed[1].old.id);
        try std.testing.expectEqual(@as(u64, 33), tasks.changed[1].new.id);
        try std.testing.expectEqual(bbr.bitbucket.types.TaskState.unresolved, tasks.changed[1].old.state);
        try std.testing.expectEqual(bbr.bitbucket.types.TaskState.unresolved, tasks.changed[1].new.state);
        try std.testing.expectEqualStrings("Old task.\nOld detail.", tasks.changed[1].old.content);
        try std.testing.expectEqualStrings("New task.\nNew detail.", tasks.changed[1].new.content);
    }
}

test "get-pull-request-snapshot reads two PullRequests in different Repositories in one command" {
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &two_pull_requests, true);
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
    try run(output.init(), testClient(&fake), output.lookup(), &two_pull_requests, true);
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
    try run(output.init(), testClient(&fake), output.lookup(), &two_pull_requests, false);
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
            "task #31 [unresolved]\n  Add a test.\n  With detail.\n" ++
            "task #32 [resolved]\n  Rename it.\n" ++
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
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--pull-request", "other/7" }, true);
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
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--pull-request", "other/7" }, true);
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
        try std.testing.expectError(error.Reported, run(output.init(), testClient(&fake), output.lookup(), &.{ "--pull-request=sample/42", "--out", path, "--pull-request=other/7" }, json));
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
                "task #31 [unresolved]\n  Add a test.\n  With detail.\n" ++
                "task #32 [resolved]\n  Rename it.\n" ++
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
    try run(output.init(), testClient(&fake), output.lookup(), &(two_pull_requests ++ [_][]const u8{ "--out", path }), false);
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
            const result = run(output.init(), testClient(&fake), output.lookup(), &(two_pull_requests ++ [_][]const u8{ "--out", path }), json);
            if (fail) try std.testing.expectError(error.Reported, result) else try result;
            try std.testing.expectEqual(@as(usize, 7), fake.call_count);
            for (0..fake.call_count) |index| try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(index).?);
        }
    }
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path }, false);
    try std.testing.expectEqual(@as(usize, 7), fake.call_count);
    for (0..fake.call_count) |index| try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(index).?);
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
        .{ .args = &.{ "--since=a.json", "--since=b.json" }, .err = error.BadRequest },
        .{ .args = &.{"--since"}, .err = error.MissingValue },
        .{ .args = &.{ "--pull-request=other/7", "--pull-request-id=7" }, .err = error.UnknownFlag },
    }) |case| {
        var fake: bbr.http.FakeHttpClient = .{};
        var output: TestOutput = .{};
        try std.testing.expectError(case.err, run(output.init(), testClient(&fake), output.lookup(), case.args, false));
        try std.testing.expectEqual(@as(usize, 0), fake.call_count);
        try std.testing.expectEqual(@as(usize, 0), output.len);
    }
}

test "get-pull-request-snapshot reads a repeated pair once" {
    const responses = [_]bbr.http.Canned{ .{ .body = other_pull_request }, .{ .body = empty_page }, .{ .body = empty_page } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--pull-request=other/7", "--pull-request", "other/7" }, false);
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
    try std.testing.expectError(error.Reported, run(output.init(), bb, output.lookup(), &two_pull_requests, false));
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

fn saveTestSnapshot(path: []const u8) !void {
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &(two_pull_requests ++ [_][]const u8{ "--out", path }), false);
}

test "get-pull-request-snapshot --since reads saved pairs in order and reports no changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    try saveTestSnapshot(path);
    const responses = twoPullRequestResponses();
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path }, false);
    try std.testing.expectEqualStrings("sample/42: no changes\n\nother/7: no changes\nok: 2 pull request(s), 0 with changes\n", output.bytes());
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/sample/pullrequests/42", fake.urlAt(0).?);
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/test-workspace/other/pullrequests/7", fake.urlAt(4).?);
    for (0..fake.call_count) |index| try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(index).?);
}

test "get-pull-request-snapshot --since validates the saved file before any request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    const Case = struct { content: ?[]const u8, err: anyerror };
    for ([_]Case{
        .{ .content = null, .err = error.FileNotFound },
        .{ .content = "{\"format_version\":2}", .err = error.UnknownSnapshotFormat },
        .{ .content = "{", .err = error.InvalidSnapshot },
        .{ .content = "{\"format_version\":1}", .err = error.InvalidSnapshot },
        .{ .content = "{\"format_version\":1,\"workspace\":\"other\",\"pull_requests\":[]}", .err = error.WorkspaceMismatch },
    }) |case| {
        if (case.content) |content| try out.writeFile(std.testing.io, content, path);
        var fake: bbr.http.FakeHttpClient = .{};
        var output: TestOutput = .{};
        defer output.context.deinit();
        try std.testing.expectError(case.err, run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path }, false));
        try std.testing.expectEqual(@as(usize, 0), fake.call_count);
        try std.testing.expectEqualStrings("", output.bytes());
        if (case.err == error.WorkspaceMismatch) {
            try std.testing.expectEqual(adjacent.WorkspaceSource.saved_snapshot, output.context.found_in);
            try std.testing.expectEqualStrings("other", output.context.found_workspace.?);
            try std.testing.expectEqualStrings("test-workspace", output.context.selected_workspace.?);
        }
    }
}

test "get-pull-request-snapshot --since reports a changed PullRequest state in text and JSON" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    try saveTestSnapshot(path);
    const merged = try std.mem.replaceOwned(u8, std.testing.allocator, other_pull_request, "\"OPEN\"", "\"MERGED\"");
    defer std.testing.allocator.free(merged);
    for ([_]bool{ false, true }) |json| {
        const responses = [_]bbr.http.Canned{ .{ .body = merged }, .{ .body = other_comments }, .{ .body = empty_page } };
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        var output: TestOutput = .{};
        try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path, "--pull-request=other/7" }, json);
        if (!json) {
            try std.testing.expectEqualStrings("other/7\nstate OPEN -> MERGED\nok: 1 pull request(s), 1 with changes\n", output.bytes());
            continue;
        }
        try std.testing.expect(std.mem.indexOf(u8, output.bytes(), "\"state\":{\"old\":\"OPEN\",\"new\":\"MERGED\"}") != null);
    }
}

test "get-pull-request-snapshot --since and --out on the same path compare old content before replacing it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    try saveTestSnapshot(path);
    const responses = [_]bbr.http.Canned{
        .{ .body = testPullRequest("7", "new-source", "[]") }, .{ .body = other_comments }, .{ .body = empty_page },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path, "--out", path, "--pull-request=other/7" }, false);
    try std.testing.expectEqualStrings("other/7\nsource def456 -> new-source\nok: 1 pull request(s), 1 with changes\n", output.bytes());
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(saved);
    const parsed = try parseSnapshot(saved);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("new-source", parsed.value.pull_requests[0].details.complete.source_commit);
}

test "get-pull-request-snapshot --since keeps the --since file when stdout fails before --out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    try saveTestSnapshot(path);
    const before = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(before);
    const long_body = "x" ** 20000;
    const page = "{\"values\":[{\"id\":50,\"user\":{\"display_name\":\"Cy\"},\"content\":{\"raw\":\"" ++ long_body ++ "\"}}]}";
    const responses = [_]bbr.http.Canned{
        .{ .body = testPullRequest("7", "new-source", "[]") }, .{ .body = page }, .{ .body = empty_page },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    if (run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path, "--out", path, "--pull-request=other/7" }, false)) |_| return error.TestExpectedError else |_| {}
    const after = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "get-pull-request-snapshot --since never compares incomplete parts and preserves the same saved file under another path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    const link_path = try tmpPath(tmp, "link.json");
    defer std.testing.allocator.free(link_path);
    const different_path = try tmpPath(tmp, "incomplete.json");
    defer std.testing.allocator.free(different_path);
    try saveTestSnapshot(path);
    try tmp.dir.hardLink("snapshot.json", tmp.dir, "link.json", std.testing.io, .{});
    const original = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(original);
    for ([_][]const u8{ path, link_path, different_path }) |out_path| {
        const responses = [_]bbr.http.Canned{
            .{ .body = other_pull_request }, .{ .status = 500 }, .{ .body = empty_page },
        };
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        var output: TestOutput = .{};
        try std.testing.expectError(error.Reported, run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path, "--out", out_path, "--pull-request=other/7" }, false));
        try std.testing.expectEqualStrings("other/7\nnot compared: threads (new ServerError)\nincomplete: 1 pull request(s), 0 with changes, 1 part(s) not compared\n", output.bytes());
        const after = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(original, after);
        if (!std.mem.eql(u8, different_path, out_path)) {
            try std.testing.expect(std.mem.indexOf(u8, output.stderrBytes(), "the snapshot is incomplete, so --out did not replace the --since file") != null);
        }
    }
    const incomplete_bytes = try tmp.dir.readFileAlloc(std.testing.io, "incomplete.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(incomplete_bytes);
    const parsed = try parseSnapshot(incomplete_bytes);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ServerError", parsed.value.pull_requests[0].threads.incomplete.@"error");
    const responses = [_]bbr.http.Canned{
        .{ .body = other_pull_request }, .{ .body = other_comments }, .{ .body = empty_page },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", different_path }, false);
    try std.testing.expectEqualStrings(
        "other/7\nnot compared: threads (saved ServerError), current content:\n#9 Cy [review current]\n  review note\nincomplete: 1 pull request(s), 0 with changes, 1 part(s) not compared\n",
        output.bytes(),
    );
    fake = .{ .responses = &responses };
    output = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", different_path }, true);
    const parsed_delta = try std.json.parseFromSlice(Delta, std.testing.allocator, output.bytes(), .{ .allocate = .alloc_always });
    defer parsed_delta.deinit();
    const current = parsed_delta.value.pull_requests[0].threads.not_compared_current;
    try std.testing.expectEqualStrings("ServerError", current.saved);
    try std.testing.expectEqual(@as(u64, 9), current.current[0].root.id);
    try std.testing.expectEqualStrings("review note", current.current[0].root.body);
}

test "get-pull-request-snapshot --since keeps the --since file when its ctime changes between the two stats" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    try saveTestSnapshot(path);
    const original = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(original);
    const responses = [_]bbr.http.Canned{ .{ .body = other_pull_request }, .{ .status = 500 }, .{ .body = empty_page } };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{ .ctime_step = 1 };
    try std.testing.expectError(error.Reported, run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path, "--out", path, "--pull-request=other/7" }, false));
    try std.testing.expectEqual(@as(i96, 2), output.stat_calls);
    const after = try tmp.dir.readFileAlloc(std.testing.io, "snapshot.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(original, after);
}

test "get-pull-request-snapshot --since JSON marks an absent PullRequest and all its content as new" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    try out.writeFile(std.testing.io, "{\"format_version\":1,\"workspace\":\"TEST-WORKSPACE\",\"pull_requests\":[]}", path);
    const responses = [_]bbr.http.Canned{
        .{ .body = sample_pull_request }, .{ .body = other_comments }, .{ .body = sample_tasks },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path, "--pull-request=sample/42" }, true);
    const parsed = try std.json.parseFromSlice(Delta, std.testing.allocator, output.bytes(), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const change = parsed.value.pull_requests[0];
    try std.testing.expect(!change.saved);
    try std.testing.expectEqualStrings("abc123", change.details.compared.source_commit.?.new);
    try std.testing.expect(change.details.compared.source_commit.?.old == null);
    try std.testing.expectEqual(@as(usize, 2), change.details.compared.reviewer_verdicts.len);
    try std.testing.expect(change.threads.compared.new[0].new_root);
    try std.testing.expectEqual(@as(usize, 2), change.tasks.compared.new.len);
    fake = .{ .responses = &responses };
    output.len = 0;
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path, "--pull-request=sample/42" }, false);
    try std.testing.expect(std.mem.startsWith(u8, output.bytes(), "sample/42: not in the saved snapshot\nstate none -> OPEN\nsource none -> abc123\n"));
}

test "get-pull-request-snapshot --since names every incomplete side without comparing its content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const complete: PullRequestSnapshot = .{
        .repository = "sample",
        .id = 42,
        .details = .{ .complete = .{ .state = "OPEN", .source_commit = "source", .destination_commit = "base", .reviewer_verdicts = &.{} } },
        .threads = .{ .complete = &.{.{ .state = .unresolved, .root = .{ .id = 1, .author = "Ada", .body = "root" }, .replies = &.{} }} },
        .tasks = .{ .complete = &.{.{ .id = 1, .content = "task", .state = .unresolved }} },
    };
    var incomplete = complete;
    incomplete.details = .{ .incomplete = .{ .@"error" = "DetailsError" } };
    incomplete.threads = .{ .incomplete = .{ .@"error" = "ThreadsError" } };
    incomplete.tasks = .{ .incomplete = .{ .@"error" = "TasksError" } };
    const new_side = try compare(arena.allocator(), complete, incomplete);
    try std.testing.expect(!hasChanges(new_side));
    try std.testing.expectEqualStrings("DetailsError", new_side.details.not_compared.new);
    try std.testing.expectEqualStrings("ThreadsError", new_side.threads.not_compared.new);
    try std.testing.expectEqualStrings("TasksError", new_side.tasks.not_compared.new);
    try std.testing.expect(new_side.threads.not_compared.saved == null);

    const saved_side = try compare(arena.allocator(), incomplete, complete);
    try std.testing.expect(!hasChanges(saved_side));
    try std.testing.expectEqualStrings("DetailsError", saved_side.details.not_compared_current.saved);
    try std.testing.expectEqualStrings("source", saved_side.details.not_compared_current.current.source_commit);
    try std.testing.expectEqualStrings("ThreadsError", saved_side.threads.not_compared_current.saved);
    try std.testing.expectEqual(@as(u64, 1), saved_side.threads.not_compared_current.current[0].root.id);
    try std.testing.expectEqualStrings("TasksError", saved_side.tasks.not_compared_current.saved);
    try std.testing.expectEqual(@as(u64, 1), saved_side.tasks.not_compared_current.current[0].id);

    const both = try compare(arena.allocator(), incomplete, incomplete);
    var output: TestOutput = .{};
    try printDelta(output.init(), arena.allocator(), .{ .workspace = "test-workspace", .pull_requests = &.{ both, saved_side } });
    try std.testing.expectEqualStrings(
        "sample/42\n" ++
            "not compared: details (saved DetailsError, new DetailsError)\n" ++
            "not compared: threads (saved ThreadsError, new ThreadsError)\n" ++
            "not compared: tasks (saved TasksError, new TasksError)\n" ++
            "\n" ++
            "sample/42\n" ++
            "not compared: details (saved DetailsError), current content:\n" ++
            "state OPEN\n" ++
            "source source\n" ++
            "not compared: threads (saved ThreadsError), current content:\n" ++
            "#1 Ada [review current]\n  root\n" ++
            "not compared: tasks (saved TasksError), current content:\n" ++
            "task #1 [unresolved]\n  task\n" ++
            "incomplete: 2 pull request(s), 0 with changes, 6 part(s) not compared\n",
        output.bytes(),
    );
}

test "get-pull-request-snapshot --since prints every line of each Task in the report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const details: Part(Details) = .{ .complete = .{ .state = "OPEN", .source_commit = "source", .destination_commit = "base", .reviewer_verdicts = &.{} } };
    const saved: PullRequestSnapshot = .{
        .repository = "sample",
        .id = 42,
        .details = details,
        .threads = .{ .complete = &.{} },
        .tasks = .{ .complete = &.{
            .{ .id = 1, .content = "Remove it.\nOld reason.", .state = .unresolved },
            .{ .id = 2, .content = "Add tests.\nCover errors.", .state = .unresolved },
            .{ .id = 3, .content = "Rename it.\nUse the glossary.", .state = .unresolved },
        } },
    };
    var new = saved;
    new.tasks = .{ .complete = &.{
        .{ .id = 2, .content = "Add tests.\nCover cancellation.", .state = .unresolved },
        .{ .id = 3, .content = "Rename it.\nUse the glossary.", .state = .resolved },
        .{ .id = 4, .content = "Log it.\r\nWith the id.\n", .state = .unresolved },
    } };
    var current = saved;
    current.repository = "other";
    current.tasks = .{ .incomplete = .{ .@"error" = "ServerError" } };
    var current_new = new;
    current_new.repository = "other";
    const changes = try compare(arena.allocator(), saved, new);
    const fallback = try compare(arena.allocator(), current, current_new);
    var output: TestOutput = .{};
    try printDelta(output.init(), arena.allocator(), .{ .workspace = "test-workspace", .pull_requests = &.{ changes, fallback } });
    try std.testing.expectEqualStrings(
        "sample/42\n" ++
            "new task #4 [unresolved]\n  Log it.\n  With the id.\n" ++
            "deleted task #1 [unresolved]\n  Remove it.\n  Old reason.\n" ++
            "changed task #2 [unresolved] -> [unresolved]\n  - Add tests.\n  - Cover errors.\n  + Add tests.\n  + Cover cancellation.\n" ++
            "changed task #3 [unresolved] -> [resolved]\n  Rename it.\n  Use the glossary.\n" ++
            "\n" ++
            "other/42\n" ++
            "not compared: tasks (saved ServerError), current content:\n" ++
            "task #2 [unresolved]\n  Add tests.\n  Cover cancellation.\n" ++
            "task #3 [resolved]\n  Rename it.\n  Use the glossary.\n" ++
            "task #4 [unresolved]\n  Log it.\n  With the id.\n" ++
            "incomplete: 2 pull request(s), 1 with changes, 1 part(s) not compared\n",
        output.bytes(),
    );
}

test "get-pull-request-snapshot text output deletes control sequences" {
    const responses = [_]bbr.http.Canned{
        .{ .body =
        \\{"id":42,"title":"Title","state":"OPEN\u001b[2J\u202e\n","author":{"display_name":"Author","uuid":"{author}"},"source":{"branch":{"name":"feature"},"commit":{"hash":"source\u001b[2J\u202e\n"}},"destination":{"branch":{"name":"main"},"commit":{"hash":"base"}},"participants":[{"user":{"uuid":"reviewer\u001b[2J\u202e\n"},"approved":true}]}
        },
        .{ .body =
        \\{"values":[{"id":7,"user":{"display_name":"author\u001b[2J\u202e\n"},"inline":{"path":"path\u001b[2J\u202e\n","to":8},"content":{"raw":"body\u001b[2J\rlone\nnext"}}]}
        },
        .{ .body =
        \\{"values":[{"id":3,"state":"UNRESOLVED","content":{"raw":"task\u001b[2J\rlone\nnext"}}]}
        },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    defer output.context.deinit();
    try run(output.init(), testClient(&fake), output.lookup(), &.{"--pull-request=sample\x1b[2J\u{202e}\n/42"}, false);
    try std.testing.expectEqualStrings(
        "sample/42 [OPEN] source source\n" ++
            "verdict reviewer approved\n" ++
            "#7 author [path:new:8 current]\n  bodylone\n  next\n" ++
            "task #3 [unresolved]\n  tasklone\n  next\nok: 1 pull request(s)\n",
        output.bytes(),
    );
}

test "terminal text: get-pull-request-snapshot text output deletes a sequence that crosses a line break" {
    const responses = [_]bbr.http.Canned{
        .{ .body = testPullRequest("42", "abc123", "[]") },
        .{ .body =
        \\{"values":[{"id":7,"user":{"display_name":"Ada"},"content":{"raw":"before\u001b]52;c;payload\nafter\u0007visible\nnext"}}]}
        },
        .{ .body =
        \\{"values":[{"id":3,"state":"UNRESOLVED","content":{"raw":"before\u001b]title\nhidden\u0007after\nnext"}}]}
        },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    defer output.context.deinit();
    try run(output.init(), testClient(&fake), output.lookup(), &.{"--pull-request=sample/42"}, false);
    try std.testing.expectEqualStrings(
        "sample/42 [OPEN] source abc123\n" ++
            "#7 Ada [review current]\n  beforevisible\n  next\n" ++
            "task #3 [unresolved]\n  beforeafter\n  next\nok: 1 pull request(s)\n",
        output.bytes(),
    );
}

test "get-pull-request-snapshot --since text output deletes control sequences in saved Comment authors and Task lines" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "snapshot.json");
    defer std.testing.allocator.free(path);
    const saved =
        \\{"format_version":1,"workspace":"test-workspace","pull_requests":[{"repository":"sample","id":42,
        \\"details":{"complete":{"state":"OPEN","source_commit":"abc123","destination_commit":"base","reviewer_verdicts":[]}},
        \\"threads":{"complete":[{"state":"unresolved","root":{"id":7,"author":"saved\u001b[2J\u202e\n","body":"old"},"replies":[]}]},
        \\"tasks":{"complete":[{"id":1,"state":"unresolved","content":"deleted\u001b[2J\rlone\nnext","creator_uuid":""},{"id":2,"state":"unresolved","content":"old\u001b[2J\rlone\nnext","creator_uuid":""}]}}]}
    ;
    try out.writeFile(std.testing.io, saved, path);
    const responses = [_]bbr.http.Canned{
        .{ .body = testPullRequest("42", "abc123", "[]") },
        .{ .body = empty_page },
        .{ .body =
        \\{"values":[{"id":2,"state":"RESOLVED","content":{"raw":"new\u001b[2J\rlone\nnext"}},{"id":3,"state":"UNRESOLVED","content":{"raw":"added\u001b[2J\rlone\nnext"}}]}
        },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var output: TestOutput = .{};
    defer output.context.deinit();
    try run(output.init(), testClient(&fake), output.lookup(), &.{ "--since", path }, false);
    try std.testing.expectEqualStrings(
        "sample/42\ndeleted #7 saved\n" ++
            "new task #3 [unresolved]\n  addedlone\n  next\n" ++
            "deleted task #1 [unresolved]\n  deletedlone\n  next\n" ++
            "changed task #2 [unresolved] -> [resolved]\n  - oldlone\n  - next\n  + newlone\n  + next\n" ++
            "ok: 1 pull request(s), 1 with changes\n",
        output.bytes(),
    );
}

test "get-pull-request-snapshot comparison keys Comments across Threads, treats an absent Verdict as no_verdict, and ignores the state of a deleted Comment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = "root" };
    const reply: bbr.review.Comment = .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "reply" };
    const tombstone: bbr.review.Comment = .{ .id = 3, .author = "", .body = "", .deleted = true };
    const outdated: bbr.review.Comment = .{ .id = 4, .author = "Cy", .body = "old finding", .resolved = true, .state = .outdated };
    const saved: PullRequestSnapshot = .{
        .repository = "sample",
        .id = 42,
        .details = .{ .complete = .{
            .state = "OPEN",
            .source_commit = "source",
            .destination_commit = "base",
            .reviewer_verdicts = &.{
                .{ .account_uuid = "{removed}", .verdict = .approved },
                .{ .account_uuid = "{kept}", .verdict = .no_verdict },
                .{ .account_uuid = "{left}", .verdict = .no_verdict },
            },
        } },
        .threads = .{ .complete = &.{
            .{ .root = root, .state = .unresolved, .replies = &.{reply} },
            .{ .root = tombstone, .state = .unresolved, .replies = &.{} },
            .{ .root = outdated, .state = .resolved, .replies = &.{} },
        } },
        .tasks = .{ .complete = &.{} },
    };
    var new = saved;
    new.details.complete.reviewer_verdicts = &.{
        .{ .account_uuid = "{added}", .verdict = .changes_requested },
        .{ .account_uuid = "{kept}", .verdict = .approved },
        .{ .account_uuid = "{commenter}", .verdict = .no_verdict },
    };
    new.threads = .{ .complete = &.{
        .{ .root = reply, .state = .unknown, .replies = &.{} },
        .{ .root = root, .state = .resolved, .replies = &.{} },
        .{ .root = .{ .id = 4, .author = "", .body = "", .deleted = true }, .state = .unresolved, .replies = &.{} },
    } };
    const delta = try compare(arena.allocator(), saved, new);
    const verdicts = delta.details.compared.reviewer_verdicts;
    try std.testing.expectEqual(@as(usize, 3), verdicts.len);
    try std.testing.expectEqualStrings("{added}", verdicts[0].account_uuid);
    try std.testing.expectEqual(ReviewerVerdict.no_verdict, verdicts[0].old);
    try std.testing.expectEqualStrings("{kept}", verdicts[1].account_uuid);
    try std.testing.expectEqualStrings("{removed}", verdicts[2].account_uuid);
    try std.testing.expectEqual(ReviewerVerdict.approved, verdicts[2].old);
    try std.testing.expectEqual(ReviewerVerdict.no_verdict, verdicts[2].new);
    const feedback = delta.threads.compared;
    try std.testing.expectEqual(@as(usize, 0), feedback.new.len);
    try std.testing.expectEqual(@as(usize, 1), feedback.deleted.len);
    try std.testing.expectEqual(@as(u64, 4), feedback.deleted[0].id);
    try std.testing.expectEqual(@as(usize, 0), feedback.scope_states.len);
    try std.testing.expectEqual(@as(usize, 0), feedback.edited.len);
    try std.testing.expectEqual(@as(usize, 1), feedback.thread_states.len);
    try std.testing.expectEqual(@as(u64, 1), feedback.thread_states[0].root_id);
}

test "get-pull-request-snapshot comparison reports a new root once and keeps its saved Reply out of the new Replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root: bbr.review.Comment = .{ .id = 1, .author = "Ada", .body = "root" };
    const reply: bbr.review.Comment = .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "reply" };
    const new_reply: bbr.review.Comment = .{ .id = 3, .parent_id = 1, .author = "Cy", .body = "later reply" };
    const details: Part(Details) = .{ .complete = .{ .state = "OPEN", .source_commit = "source", .destination_commit = "base", .reviewer_verdicts = &.{} } };
    const saved: PullRequestSnapshot = .{
        .repository = "sample",
        .id = 42,
        .details = details,
        .threads = .{ .complete = &.{.{ .root = reply, .state = .unknown, .replies = &.{} }} },
        .tasks = .{ .complete = &.{} },
    };
    var new = saved;
    new.threads = .{ .complete = &.{.{ .root = root, .state = .unresolved, .replies = &.{ reply, new_reply } }} };
    const added = (try compare(arena.allocator(), saved, new)).threads.compared.new;
    try std.testing.expectEqual(@as(usize, 1), added.len);
    try std.testing.expect(added[0].new_root);
    try std.testing.expectEqual(@as(u64, 1), added[0].root.id);
    try std.testing.expectEqualSlices(u64, &.{3}, ids(added[0].replies)[0..1]);
    try std.testing.expectEqual(@as(usize, 1), added[0].replies.len);
}
