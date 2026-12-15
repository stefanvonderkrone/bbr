//! A loaded review session and the blocking acquisition that builds one. Each
//! Session owns everything the viewer renders. ReviewHeader, Diff, and Threads
//! live in its private arena; lazily acquired File Enrichment sides retain
//! their transferred arenas so switching PRs is still "build, swap, destroy".
//!
//! The arena is backed by a caller-supplied allocator. When a Session is built
//! off-thread (the async Picker switch, app.zig), that backing is the stateless
//! `page_allocator` so the worker never races the main thread's allocator.
//!
//! `loadWith` takes an HttpClient seam and is therefore testable with a fake.

const std = @import("std");
const terminal_text = @import("terminal_text.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const bbr = @import("bbr");
const file_enrichment = @import("file_enrichment.zig");
const buffer = @import("buffer.zig");
const review_body = @import("review_body.zig");
const read_only = @import("read_only.zig");

const PullRequest = bbr.bitbucket.PullRequest;
const Client = bbr.bitbucket.Client;

pub const RawLines = std.AutoHashMapUnmanaged(*const bbr.diff.Line, []const u8);

/// Replace the text of each diff Line with its visible text. Layout, paint,
/// Buffer Search, intra-line emphasis, and yank then read no control byte.
/// `raw_lines` keeps the authored text of each changed Line.
pub fn sanitizeDiff(allocator: Allocator, diff: bbr.diff.Diff, raw_lines: *RawLines) Allocator.Error!void {
    for (diff.files) |file| for (file.hunks) |hunk| for (@constCast(hunk.lines)) |*line| {
        const text = try terminal_text.sanitize(allocator, line.text);
        if (text.unchanged()) continue;
        try raw_lines.put(allocator, line, line.text);
        line.text = text.visible;
    };
}

pub const ReviewHeader = struct {
    title: []const u8,
    source_ref: []const u8,
    base_ref: []const u8,
    source_commit: []const u8,
    base_commit: []const u8,
    author: ?[]const u8 = null,
    locator: []const u8,
    source_label: []const u8,
    pull_request_id: ?u64 = null,
};

pub const LocalContext = struct {
    common_dir: []const u8,
};

pub const SourceContext = union(enum) {
    remote: PullRequest,
    local: LocalContext,
};

pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    references: std.atomic.Value(usize),
    acquisition_arenas: [4]?std.heap.ArenaAllocator = @splat(null),
    header: ReviewHeader,
    source: SourceContext,
    diff: bbr.diff.Diff,
    threads: []const bbr.review.Thread,
    /// `resolveMentions` sets it once, so a published Session never changes it.
    mention_names: *const review_body.MentionNames = &.{},
    /// The authored text of each diff Line whose visible text differs.
    raw_lines: RawLines = .empty,
    enrichment: file_enrichment.Storage,
    emphasis_cache: ?buffer.EmphasisCache = null,
    /// Built by the first SideBySide build. Only the Presentation thread reads
    /// or sets it. A worker gets a copy of the pointer when its build starts.
    side_by_side_plans: ?*buffer.SideBySidePlans = null,
    /// Independently acquired mutation capability. A missing UUID never makes
    /// the read-only Session unusable.
    authenticated_account_uuid: ?[]const u8 = null,
    authenticated_account_unauthorized: bool = false,

    /// Free transferred File Enrichment sides, the Session arena, and finally
    /// the Session struct itself.
    pub fn destroy(self: *Session) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        const backing = self.arena.child_allocator;
        self.enrichment.deinit();
        if (self.side_by_side_plans) |plans| plans.destroy();
        self.arena.deinit();
        for (&self.acquisition_arenas) |*arena| if (arena.*) |*owned| owned.deinit();
        backing.destroy(self);
    }

    pub fn retain(self: *Session) void {
        _ = self.references.fetchAdd(1, .acq_rel);
    }

    pub fn initializeEnrichment(self: *Session) !void {
        const next = try file_enrichment.Storage.init(self.arena.allocator(), self.diff.files, self.enrichment.ready_grammars);
        self.enrichment.deinit();
        self.enrichment = next;
    }

    /// Diff Lines enter the TUI here, so every Line holds only visible text.
    fn loadDiff(self: *Session, source: bbr.diff.DiffSource) !void {
        self.diff = try bbr.diff.loadFromSource(self.arena.allocator(), source);
        try sanitizeDiff(self.arena.allocator(), self.diff, &self.raw_lines);
    }

    /// The authored text of `line`, for a suggestion seed or an Anchor snapshot.
    pub fn rawText(self: *const Session, line: *const bbr.diff.Line) []const u8 {
        return self.raw_lines.get(line) orelse line.text;
    }

    pub fn prepareEmphasis(self: *Session) !void {
        self.emphasis_cache = try buffer.EmphasisCache.build(self.arena.allocator(), self.diff);
    }

    fn resolveMentions(self: *Session, bb: Client, comments: []const bbr.review.Comment) !void {
        const a = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        var labels: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer labels.deinit(self.arena.child_allocator);
        for (comments) |comment| {
            if (comment.deleted) continue;
            // The precheck reads the same filtered text that the parser reads.
            const text = try terminal_text.sanitize(scratch.allocator(), comment.body);
            if (std.mem.indexOf(u8, text.visible, "@{") == null) continue;
            const body = try review_body.ReviewBody.parse(scratch.allocator(), text);
            for (body.blocks) |block| for (block.spans) |span| {
                if (span.mention.len == 0) continue;
                const entry = try labels.getOrPut(self.arena.child_allocator, span.mention);
                if (entry.found_existing) continue;
                entry.key_ptr.* = try a.dupe(u8, span.mention);
                entry.value_ptr.* = "";
                const user = bb.getUser(scratch.allocator(), span.mention) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.OutOfMemory => return err,
                    else => {
                        _ = bb.diagnostic.failure(.read, .{ .zig = err }, @src());
                        continue;
                    },
                };
                const name = if (validMentionName(user.display_name)) user.display_name else user.nickname;
                if (validMentionName(name)) entry.value_ptr.* = try std.fmt.allocPrint(a, "@{s}", .{name});
            };
            if (!scratch.reset(.{ .retain_with_limit = 64 * 1024 })) return error.OutOfMemory;
        }
        const pairs = try scratch.allocator().alloc(review_body.MentionName, labels.count());
        var entries = labels.iterator();
        for (pairs) |*pair| {
            const entry = entries.next().?;
            pair.* = .{ entry.key_ptr.*, entry.value_ptr.* };
        }
        const names = try a.create(review_body.MentionNames);
        names.* = try review_body.MentionNames.init(pairs, a);
        self.mention_names = names;
    }

    pub fn remotePullRequest(self: *Session) ?*PullRequest {
        return switch (self.source) {
            .remote => |*pr| pr,
            .local => null,
        };
    }

    pub fn remotePullRequestConst(self: *const Session) ?*const PullRequest {
        return switch (self.source) {
            .remote => |*pr| pr,
            .local => null,
        };
    }
};

comptime {
    read_only.assert(@FieldType(Session, "diff"), "Session.diff");
    read_only.assert(@FieldType(Session, "threads"), "Session.threads");
    read_only.assert(@FieldType(Session, "mention_names"), "Session.mention_names");
}

fn validMentionName(name: []const u8) bool {
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    // A label reaches layout as is, so it must hold nothing the display filter removes.
    return terminal_text.isVisible(name);
}

/// Allocate an empty Session (arena initialized, fields unset) so a caller can
/// fill it from data it owns — used by the offline `demo`, which has no network
/// fetch. Fill `header`, `source`, `diff`, and `threads` using its arena.
pub fn create(backing: Allocator) !*Session {
    const s = try backing.create(Session);
    errdefer backing.destroy(s);
    s.arena = std.heap.ArenaAllocator.init(backing);
    s.references = .init(1);
    s.acquisition_arenas = @splat(null);
    s.emphasis_cache = null;
    s.side_by_side_plans = null;
    s.mention_names = &.{};
    s.raw_lines = .empty;
    errdefer s.arena.deinit();
    s.threads = &.{};
    // Presentation sets the ready set when it publishes the Session.
    s.enrichment = try file_enrichment.Storage.init(s.arena.allocator(), &.{}, .initEmpty());
    return s;
}

/// Build a Session for `repo`/`id` over an existing Bitbucket client. Fetches
/// the PR, its diff, and its comments, parses the diff, and nests the comment
/// threads — all into the Session's own arena. On any error the partial Session
/// is torn down and the error propagates.
/// `backing` must be thread-safe because branch arenas allocate concurrently.
/// Production passes `std.heap.page_allocator`.
pub fn loadWith(io: Io, backing: Allocator, bb: Client, repo: []const u8, id: u64) !*Session {
    var pr_branch: Branch(PullRequest) = .init(backing);
    var account_branch: Branch([]u8) = .init(backing);
    var diff_branch: Branch([]u8) = .init(backing);
    var comments_branch: Branch([]bbr.review.Comment) = .init(backing);
    var transfer = false;
    defer if (!transfer) {
        pr_branch.arena.deinit();
        account_branch.arena.deinit();
        diff_branch.arena.deinit();
        comments_branch.arena.deinit();
    };

    const Completion = union(enum) { pull_request: void, account: void, raw_diff: void, comments: void };
    var completion_buffer: [4]Completion = undefined;
    var select = Io.Select(Completion).init(io, &completion_buffer);
    // Every branch has finished on success. After an error, such as a load
    // timeout, cancel the branches that still wait on Bitbucket.
    defer select.group.cancel(io);
    var active: usize = 0;
    var comments_ready = false;
    var raw_diff_started = false;
    var comments_started = false;
    var required_failed = false;

    // Each branch task binds its branch's slot, and the join below adopts the slot of the returned failure.
    const task_bb = bb.withDiagnostics(bb.diagnostic.withLeaf(null));
    try bbr.diagnostics.selectConcurrent(&select, .pull_request, acquirePullRequest, .{ &pr_branch, task_bb, repo, id });
    active += 1;
    try bbr.diagnostics.selectConcurrent(&select, .account, acquireAccount, .{ &account_branch, task_bb });
    active += 1;

    while (active > 0) {
        switch (try select.await()) {
            .pull_request => {
                active -= 1;
                if (pr_branch.err == null) {
                    comments_ready = true;
                } else {
                    required_failed = true;
                }
            },
            .account => {
                active -= 1;
                if (account_branch.err) |err| switch (err) {
                    error.Canceled, error.OutOfMemory => required_failed = true,
                    else => {},
                };
            },
            .raw_diff => {
                active -= 1;
                required_failed = required_failed or diff_branch.err != null;
            },
            .comments => {
                active -= 1;
                required_failed = required_failed or comments_branch.err != null;
            },
        }
        while (!required_failed and active < 2) {
            if (comments_ready and !comments_started) {
                const pr = pr_branch.value.?;
                try bbr.diagnostics.selectConcurrent(&select, .comments, acquireComments, .{ &comments_branch, task_bb, repo, id, pr.source_commit, pr.destination_commit });
                comments_started = true;
                active += 1;
            } else if (!raw_diff_started) {
                try bbr.diagnostics.selectConcurrent(&select, .raw_diff, acquireRawDiff, .{ &diff_branch, task_bb, repo, id });
                raw_diff_started = true;
                active += 1;
            } else break;
        }
    }

    // The worker records the returned failure with its branch's evidence. A second failed
    // branch has no other record.
    var failed: ?anyerror = null;
    const outcomes = [_]struct { err: ?anyerror, leaf: *?bbr.diagnostic.Leaf }{
        .{ .err = if (account_branch.err) |err| switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => null,
        } else null, .leaf = &account_branch.leaf },
        .{ .err = pr_branch.err, .leaf = &pr_branch.leaf },
        .{ .err = diff_branch.err, .leaf = &diff_branch.leaf },
        .{ .err = comments_branch.err, .leaf = &comments_branch.leaf },
    };
    for (outcomes) |outcome| if (outcome.err) |err| switch (err) {
        error.Canceled => failed = error.Canceled,
        else => {},
    };
    for (outcomes) |outcome| if (outcome.err) |err| switch (err) {
        error.Canceled => {},
        else => {
            if (failed == null) {
                failed = err;
                bb.diagnostic.adopt(outcome.leaf);
            } else _ = bb.diagnostic.withLeaf(outcome.leaf).failure(.read, .{ .zig = err }, @src());
        },
    };
    if (failed) |err| return err;

    const s = try backing.create(Session);
    errdefer backing.destroy(s);
    s.arena = std.heap.ArenaAllocator.init(backing);
    s.references = .init(1);
    s.acquisition_arenas = @splat(null);
    s.emphasis_cache = null;
    s.side_by_side_plans = null;
    s.mention_names = &.{};
    s.raw_lines = .empty;
    errdefer s.arena.deinit();
    const a = s.arena.allocator();

    s.authenticated_account_uuid = account_branch.value;
    s.authenticated_account_unauthorized = if (account_branch.err) |err| switch (err) {
        error.Unauthorized => true,
        else => false,
    } else false;

    const pr = pr_branch.value.?;
    s.source = .{ .remote = pr };
    s.header = .{
        .title = pr.title,
        .source_ref = pr.source_branch,
        .base_ref = pr.destination_branch,
        .source_commit = pr.source_commit,
        .base_commit = pr.destination_commit,
        .author = pr.author_display_name,
        .locator = repo,
        .source_label = "Bitbucket",
        .pull_request_id = pr.id,
    };
    const raw = diff_branch.value.?;
    var diff_source: bbr.diff.TextDiffSource = .{ .text = raw };
    try s.loadDiff(diff_source.source());
    s.enrichment = try file_enrichment.Storage.init(a, s.diff.files, .initEmpty());
    errdefer s.enrichment.deinit();
    const comments = comments_branch.value.?;
    s.threads = try bbr.review.buildThreads(a, comments);
    try s.resolveMentions(bb, comments);
    try s.prepareEmphasis();
    const account_arena: ?std.heap.ArenaAllocator = if (account_branch.err == null)
        account_branch.arena
    else blk: {
        account_branch.arena.deinit();
        break :blk null;
    };
    s.acquisition_arenas = .{ pr_branch.arena, account_arena, diff_branch.arena, comments_branch.arena };
    transfer = true;

    return s;
}

/// Benchmark control for the opt-in acquisition gate. Production calls only
/// `loadWith`, so the repository has one production policy.
pub fn loadSequentialWith(backing: Allocator, bb: Client, repo: []const u8, id: u64) !*Session {
    const s = try backing.create(Session);
    errdefer backing.destroy(s);
    s.arena = std.heap.ArenaAllocator.init(backing);
    s.references = .init(1);
    s.acquisition_arenas = @splat(null);
    s.emphasis_cache = null;
    s.side_by_side_plans = null;
    s.mention_names = &.{};
    s.raw_lines = .empty;
    errdefer s.arena.deinit();
    const a = s.arena.allocator();

    s.authenticated_account_unauthorized = false;
    s.authenticated_account_uuid = bb.getAuthenticatedAccountUuid(a) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            _ = bb.diagnostic.failure(.read, .{ .zig = err }, @src());
            s.authenticated_account_unauthorized = switch (err) {
                error.Unauthorized => true,
                else => false,
            };
            break :blk null;
        },
    };
    const pr = try bb.getPullRequest(a, repo, id);
    s.source = .{ .remote = pr };
    s.header = remoteHeader(pr, repo);
    const raw = try bb.getDiff(a, repo, id);
    var diff_source: bbr.diff.TextDiffSource = .{ .text = raw };
    try s.loadDiff(diff_source.source());
    s.enrichment = try file_enrichment.Storage.init(a, s.diff.files, .initEmpty());
    errdefer s.enrichment.deinit();
    const comments = try bb.getComments(a, repo, id, .{ .source = pr.source_commit, .destination = pr.destination_commit });
    s.threads = try bbr.review.buildThreads(a, comments);
    try s.resolveMentions(bb, comments);
    try s.prepareEmphasis();
    return s;
}

fn remoteHeader(pr: PullRequest, repo: []const u8) ReviewHeader {
    return .{
        .title = pr.title,
        .source_ref = pr.source_branch,
        .base_ref = pr.destination_branch,
        .source_commit = pr.source_commit,
        .base_commit = pr.destination_commit,
        .author = pr.author_display_name,
        .locator = repo,
        .source_label = "Bitbucket",
        .pull_request_id = pr.id,
    };
}

fn Branch(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: ?T = null,
        err: ?anyerror = null,
        /// The branch's own evidence slot, because branches fetch concurrently.
        leaf: ?bbr.diagnostic.Leaf = null,

        fn client(self: *@This(), bb: Client) Client {
            return bb.withDiagnostics(bb.diagnostic.withLeaf(&self.leaf));
        }

        fn init(backing: Allocator) @This() {
            return .{ .arena = std.heap.ArenaAllocator.init(backing) };
        }
    };
}

fn acquirePullRequest(branch: *Branch(PullRequest), bb: Client, repo: []const u8, id: u64) void {
    branch.value = branch.client(bb).getPullRequest(branch.arena.allocator(), repo, id) catch |err| {
        branch.err = err;
        return;
    };
}

fn acquireAccount(branch: *Branch([]u8), bb: Client) void {
    const client = branch.client(bb);
    branch.value = client.getAuthenticatedAccountUuid(branch.arena.allocator()) catch |err| {
        switch (err) {
            error.Canceled, error.OutOfMemory => {},
            else => _ = client.diagnostic.failure(.read, .{ .zig = err }, @src()),
        }
        branch.err = err;
        return;
    };
}

fn acquireRawDiff(branch: *Branch([]u8), bb: Client, repo: []const u8, id: u64) void {
    branch.value = branch.client(bb).getDiff(branch.arena.allocator(), repo, id) catch |err| {
        branch.err = err;
        return;
    };
}

fn acquireComments(branch: *Branch([]bbr.review.Comment), bb: Client, repo: []const u8, id: u64, source: []const u8, destination: []const u8) void {
    branch.value = branch.client(bb).getComments(branch.arena.allocator(), repo, id, .{ .source = source, .destination = destination }) catch |err| {
        branch.err = err;
        return;
    };
}

/// Build a committed local Session through the same DiffSource/parser path.
/// `source_ref` defaults to the current Worktree branch; `base_ref` defaults to
/// the selected Remote's locally recorded HEAD and is never guessed otherwise.
pub fn loadLocalWith(
    backing: Allocator,
    git: bbr.git.GitClient,
    base_ref: ?[]const u8,
    source_ref: ?[]const u8,
    diagnostic: bbr.diagnostics.Handle,
) !*Session {
    const s = try backing.create(Session);
    errdefer backing.destroy(s);
    s.arena = std.heap.ArenaAllocator.init(backing);
    s.references = .init(1);
    s.acquisition_arenas = @splat(null);
    s.emphasis_cache = null;
    s.side_by_side_plans = null;
    s.mention_names = &.{};
    s.raw_lines = .empty;
    errdefer s.arena.deinit();
    const a = s.arena.allocator();

    const source_input = if (source_ref) |ref| try a.dupe(u8, ref) else try git.currentBranch(a);
    const source = try git.resolveRef(a, source_input);
    const base_input = if (base_ref) |ref| try a.dupe(u8, ref) else try git.defaultBaseRef(a, source.canonical);
    const base = try git.resolveRef(a, base_input);
    const common_dir = try git.commonDir(a);

    var diff_source: bbr.diff.GitDiffSource = .{
        .git = git,
        .base_commit = base.commit,
        .source_commit = source.commit,
        .diagnostic = diagnostic,
    };
    try s.loadDiff(diff_source.source());
    s.enrichment = try file_enrichment.Storage.init(a, s.diff.files, .initEmpty());
    errdefer s.enrichment.deinit();
    s.threads = &.{};
    s.source = .{ .local = .{ .common_dir = common_dir } };
    s.header = .{
        .title = "Local review",
        .source_ref = source.canonical,
        .base_ref = base.canonical,
        .source_commit = source.commit,
        .base_commit = base.commit,
        .locator = common_dir,
        .source_label = "Git",
    };
    try s.prepareEmphasis();
    return s;
}

// ---------------------------------------------------------------------------
// Tests — loadWith over a scripted FakeHttpClient (no network).
// ---------------------------------------------------------------------------
const testing = std.testing;
const FakeHttpClient = bbr.http.FakeHttpClient;
const Canned = bbr.http.Canned;

test "loadWith builds a session in order and owns everything" {
    const pr_json =
        \\{ "id": 7, "title": "T", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature/x" }, "commit": { "hash": "aaaa" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "bbbb" } },
        \\  "participants": [] }
    ;
    const diff_text =
        "diff --git a/f.zig b/f.zig\n--- a/f.zig\n+++ b/f.zig\n@@ -1 +1 @@\n-a\n+b\n";
    const comments_json =
        \\{ "values": [
        \\  { "id": 1, "content": { "raw": "nice" },
        \\    "user": { "display_name": "Ada" } } ] }
    ;
    // Authenticated Account capability is independent, then the read-only load.
    const responses = [_]Canned{
        .{ .request_key = "/user", .status = 200, .body = "{ \"uuid\": \"{ada}\" }" },
        .{ .request_key = "/pullrequests/7/diff", .status = 200, .body = diff_text },
        .{ .request_key = "/pullrequests/7/comments", .status = 200, .body = comments_json },
        .{ .request_key = "/pullrequests/7", .status = 200, .body = pr_json },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });

    const s = try loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7);
    defer s.destroy();

    try testing.expectEqual(@as(?u64, 7), s.header.pull_request_id);
    try testing.expectEqualStrings("feature/x", s.header.source_ref);
    try testing.expect(s.remotePullRequestConst() != null);
    try testing.expectEqual(@as(usize, 1), s.diff.files.len);
    try testing.expect(s.emphasis_cache.?.entries.get(&s.diff.files[0].hunks[0]) != null);
    try testing.expectEqual(@as(usize, 1), s.threads.len);
    try testing.expectEqualStrings("{ada}", s.authenticated_account_uuid.?);
    try testing.expectEqual(@as(usize, 4), fake.call_count);
    try testing.expect(fake.maxActiveRequests() <= 2);

    try testing.expectEqual(@as(usize, 1), s.enrichment.len());
    const projection = s.enrichment.projection();
    try testing.expect(projection.blobs[0].new == null);
    try testing.expect(s.enrichment.status(0).old == .pending);
    try testing.expect(s.enrichment.status(0).new == .pending);
}

test "a loaded Session holds only visible diff Line text and keeps the authored text" {
    const pr_json =
        \\{ "id": 7, "title": "T", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature/x" }, "commit": { "hash": "aaaa" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "bbbb" } },
        \\  "participants": [] }
    ;
    const diff_text = "diff --git a/f.zig b/f.zig\n--- a/f.zig\n+++ b/f.zig\n@@ -1,2 +1,2 @@\n-a\x1b[31m\r\n+b\x1b]0;t\x07c\n plain\n";
    const responses = [_]Canned{
        .{ .request_key = "/user", .status = 200, .body = "{ \"uuid\": \"{ada}\" }" },
        .{ .request_key = "/pullrequests/7/diff", .status = 200, .body = diff_text },
        .{ .request_key = "/pullrequests/7/comments", .status = 200, .body = "{ \"values\": [] }" },
        .{ .request_key = "/pullrequests/7", .status = 200, .body = pr_json },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    const s = try loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7);
    defer s.destroy();
    const lines = s.diff.files[0].hunks[0].lines;
    for ([_][2][]const u8{ .{ "a", "a\x1b[31m\r" }, .{ "bc", "b\x1b]0;t\x07c" }, .{ "plain", "plain" } }, lines) |expected, *line| {
        try testing.expectEqualStrings(expected[0], line.text);
        try testing.expectEqualStrings(expected[1], s.rawText(line));
    }
    try testing.expect(s.rawText(&lines[2]).ptr == lines[2].text.ptr);
    try testing.expectEqual(@as(u32, 2), s.raw_lines.count());
}

test "terminal text: a diff filters each Line alone, so an OSC across a Line break shows its payload" {
    const pr_json =
        \\{ "id": 7, "title": "T", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature/x" }, "commit": { "hash": "aaaa" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "bbbb" } },
        \\  "participants": [] }
    ;
    const diff_text = "diff --git a/f.zig b/f.zig\n--- a/f.zig\n+++ b/f.zig\n@@ -0,0 +1,2 @@\n+\x1b]0;title\n+payload\x07suffix\n";
    const responses = [_]Canned{
        .{ .request_key = "/user", .status = 200, .body = "{ \"uuid\": \"{ada}\" }" },
        .{ .request_key = "/pullrequests/7/diff", .status = 200, .body = diff_text },
        .{ .request_key = "/pullrequests/7/comments", .status = 200, .body = "{ \"values\": [] }" },
        .{ .request_key = "/pullrequests/7", .status = 200, .body = pr_json },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    const s = try loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7);
    defer s.destroy();
    const lines = s.diff.files[0].hunks[0].lines;
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("]0;title", lines[0].text);
    try testing.expectEqualStrings("payloadsuffix", lines[1].text);
}

test "remote Session resolves each prose mention once and retains failed mentions" {
    const base = testRemoteResponses(200);
    const responses = [_]Canned{
        .{ .request_key = "/users/id", .body = "{\"uuid\":\"{id}\",\"display_name\":\"Ada von der Lovelace\"}" },
        .{ .request_key = "/users/nick", .body = "{\"uuid\":\"{nick}\",\"nickname\":\"Ada\"}" },
        .{ .request_key = "/users/missing", .status = 404 },
        .{ .request_key = "/users/control", .body = "{\"uuid\":\"{control}\",\"display_name\":\"bad\\nname\"}" },
        .{ .request_key = "/users/filtered", .body = "{\"uuid\":\"{filtered}\",\"display_name\":\"Cy\"}" },
        .{ .request_key = "/users/fallback", .body = "{\"uuid\":\"{fallback}\",\"display_name\":\"bad\\nname\",\"nickname\":\"Bo\"}" },
        base[0],
        base[1],
        .{ .request_key = "/pullrequests/7/comments", .body =
        \\{"values":[
        \\ {"id":1,"content":{"raw":"@{id} @{id} @{missing} @{nick} @{control} `@{code}` [link](url/@{url})"},"user":{"display_name":"Ada"}},
        \\ {"id":2,"parent":{"id":1},"content":{"raw":"**@{id}** @{missing} @{fallback}"},"user":{"display_name":"Bo"}},
        \\ {"id":3,"content":{"raw":"@\r{filtered}"},"user":{"display_name":"Cy"}}
        \\]}
        },
        base[3],
    };
    for ([_]bool{ false, true }) |sequential| {
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
        const s = if (sequential) try loadSequentialWith(testing.allocator, bb, "repo", 7) else try loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7);
        defer s.destroy();
        try testing.expectEqualStrings("@Ada von der Lovelace", s.mention_names.get("id").?);
        try testing.expectEqualStrings("@Ada", s.mention_names.get("nick").?);
        try testing.expectEqualStrings("", s.mention_names.get("missing").?);
        try testing.expectEqualStrings("", s.mention_names.get("control").?);
        try testing.expectEqualStrings("@Bo", s.mention_names.get("fallback").?);
        // The CR is filtered before parsing, so `@\r{filtered}` is a mention and resolves.
        try testing.expectEqualStrings("@Cy", s.mention_names.get("filtered").?);
        try testing.expectEqual(@as(usize, 6), s.mention_names.keys().len);
        try testing.expectEqual(@as(usize, 10), fake.callCount());
        try testing.expect(fake.maxActiveRequests() <= 2);
        try testing.expect(std.mem.startsWith(u8, s.threads[0].root.body, "@{id} @{id}"));
    }
}

test "diagnostics mention cancellation stops the sequential and concurrent Session load" {
    for ([_]bool{ false, true }) |sequential| {
        const base = testRemoteResponses(200);
        const responses = [_]Canned{
            .{ .request_key = "/users/id", .send_error = error.Canceled },
            base[0],
            base[1],
            .{ .request_key = "/pullrequests/7/comments", .body = "{\"values\":[{\"id\":1,\"content\":{\"raw\":\"@{id}\"},\"user\":{\"display_name\":\"Ada\"}}]}" },
            base[3],
        };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
        const result = if (sequential) loadSequentialWith(testing.allocator, bb, "repo", 7) else loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7);
        if (result) |s| {
            s.destroy();
            return error.TestUnexpectedResult;
        } else |_| {}
        try testing.expectError(error.Canceled, result);
    }
}

test "diagnostics account cancellation and allocation failure stop the sequential and concurrent Session load" {
    for ([_]bool{ false, true }) |sequential| {
        for ([_]anyerror{ error.Canceled, error.OutOfMemory }) |err| {
            const base = testRemoteResponses(200);
            const responses = [_]Canned{
                .{ .request_key = "/user", .send_error = err },
                base[1],
                base[2],
                base[3],
            };
            var fake: FakeHttpClient = .{ .responses = &responses };
            const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
            const result = if (sequential) loadSequentialWith(testing.allocator, bb, "repo", 7) else loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7);
            if (result) |s| {
                s.destroy();
                return error.TestUnexpectedResult;
            } else |_| {}
            try testing.expectError(err, result);
        }
    }
}

test "diagnostics Session cancellation takes priority over another failed acquisition" {
    const responses = [_]Canned{
        .{ .request_key = "/user", .send_error = error.Canceled },
        .{ .request_key = "/pullrequests/7", .send_error = error.OutOfMemory },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    try testing.expectError(error.Canceled, loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7));
    try testing.expectEqual(@as(usize, 2), fake.callCount());
}

test "mention acquisition failures keep a usable Session and release failed allocations" {
    for ([_]u16{ 401, 403, 404, 429, 503 }) |status| {
        const base = testRemoteResponses(200);
        const responses = [_]Canned{
            .{ .request_key = "/users/id", .status = status },
            base[0],
            base[1],
            .{ .request_key = "/pullrequests/7/comments", .body = "{\"values\":[{\"id\":1,\"content\":{\"raw\":\"@{id} @{id}\"},\"user\":{\"display_name\":\"Ada\"}}]}" },
            base[3],
        };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
        const s = try loadSequentialWith(testing.allocator, bb, "repo", 7);
        defer s.destroy();
        try testing.expectEqualStrings("", s.mention_names.get("id").?);
        try testing.expectEqual(@as(usize, 5), fake.callCount());
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: Allocator) !void {
            const s = try create(a);
            defer s.destroy();
            var fake: FakeHttpClient = .{ .body = "{\"uuid\":\"{id}\",\"display_name\":\"Ada\"}" };
            const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
            try s.resolveMentions(bb, &.{.{ .id = 1, .author = "Bo", .body = "@{id} @{id}" }});
        }
    }.run, .{});
}

test "loadLocalWith resolves defaults and builds a source-neutral Session" {
    const raw =
        "diff --git a/f.zig b/f.zig\n--- a/f.zig\n+++ b/f.zig\n" ++
        "@@ -1 +1 @@\n-old\n+new\n";
    var fake: bbr.git.FakeGitClient = .{
        .branch = "feature",
        .resolved_ref = .{ .canonical = "refs/heads/feature", .commit = "source-hash" },
        .default_base = "refs/remotes/origin/main",
        .common_dir_result = "/repo/.git",
        .diff_result = raw,
    };
    // The fake returns one canned resolution, so pass a base spelling whose
    // identity is not asserted here; the shell integration test covers both.
    const s = try loadLocalWith(std.heap.page_allocator, fake.gitClient(), "main", null, .{});
    defer s.destroy();

    try testing.expectEqualStrings("Git", s.header.source_label);
    try testing.expectEqualStrings("refs/heads/feature", s.header.source_ref);
    try testing.expectEqualStrings("source-hash", s.header.source_commit);
    try testing.expect(s.header.pull_request_id == null);
    try testing.expect(s.remotePullRequestConst() == null);
    try testing.expectEqual(@as(usize, 1), s.diff.files.len);
    try testing.expectEqual(@as(usize, 0), s.threads.len);
}

test "loadWith surfaces an error and leaks nothing" {
    const responses = [_]Canned{
        .{ .request_key = "/user", .status = 200, .body = "{}" },
        .{ .request_key = "/pullrequests/7", .status = 404 },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    try testing.expectError(error.NotFound, loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7));
    try testing.expect(fake.callCount() >= 2);
    try testing.expect(fake.callCount() <= 3);
}

test "diagnostics a returned acquisition failure is left to the worker boundary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = bbr.diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const responses = [_]Canned{
        .{ .request_key = "/user", .status = 200, .body = "{ \"uuid\": \"{ada}\" }" },
        .{ .request_key = "/pullrequests/7/diff", .body = "" },
        .{ .request_key = "/pullrequests/7/comments", .body = "{ \"values\": [] }" },
        .{ .request_key = "/pullrequests/7", .send_error = error.ConnectionReset, .send_phase = .receive_head },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    var leaf: ?bbr.diagnostic.Leaf = null;
    const boundary = sink.handle(.session_load, .{}).withLeaf(&leaf);
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" }).withDiagnostics(boundary);
    try testing.expectError(error.ConnectionReset, loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7));
    try testing.expectEqual(@as(u64, 0), sink.sequence);
    // The worker boundary's record carries the transport phase of the failed branch.
    const recorded = boundary.failure(.execute, .{ .zig = error.ConnectionReset }, @src());
    try testing.expectEqual(bbr.diagnostic.Phase.receive_head, recorded.phase);
    try testing.expectEqual(@as(u64, 1), sink.sequence);
}

test "Authenticated Account failure preserves a read-only Candidate Session" {
    const responses = testRemoteResponses(401);
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });

    const s = try loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7);
    defer s.destroy();

    try testing.expect(s.authenticated_account_uuid == null);
    try testing.expect(s.authenticated_account_unauthorized);
    try testing.expectEqual(@as(usize, 1), s.diff.files.len);
}

test "each required acquisition failure rejects the Candidate Session" {
    for ([_]usize{ 1, 2, 3 }) |failed_index| {
        var responses = testRemoteResponses(200);
        responses[failed_index].status = 404;
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
        try testing.expectError(error.NotFound, loadWith(testing.io, std.heap.page_allocator, bb, "repo", 7));
    }
}

test "required failure reporting follows logical acquisition order" {
    var release_account: std.atomic.Value(bool) = .init(false);
    var release_diff: std.atomic.Value(bool) = .init(false);
    var release_comments: std.atomic.Value(bool) = .init(false);
    var responses = testRemoteResponses(200);
    responses[0].released = &release_account;
    responses[1].status = 403;
    responses[1].released = &release_diff;
    responses[2].status = 404;
    responses[2].released = &release_comments;
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var future = try testing.io.concurrent(loadTestSession, .{ testing.io, bb });
    defer {
        release_account.store(true, .release);
        release_diff.store(true, .release);
        release_comments.store(true, .release);
        if (future.await(testing.io)) |candidate| candidate.destroy() else |_| {}
    }

    try spinUntil(&fake, .{ .call_count = 3 });
    release_account.store(true, .release);
    try spinUntil(&fake, .{ .call_count = 4 });
    release_comments.store(true, .release);
    release_diff.store(true, .release);

    try testing.expectError(error.Forbidden, future.await(testing.io));
}

test "required failure awaits started Authenticated Account acquisition" {
    var release_pr: std.atomic.Value(bool) = .init(false);
    var release_account: std.atomic.Value(bool) = .init(false);
    var responses = testRemoteResponses(200);
    responses[0].released = &release_account;
    responses[3].released = &release_pr;
    responses[3].status = 404;
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var schedule: TestLoadSchedule = .init(&.{ &release_pr, &release_account });
    defer schedule.threaded.deinit();
    defer {
        release_pr.store(true, .release);
        release_account.store(true, .release);
    }

    try expectTestSessionNotFound(schedule.io(), bb);
    try testing.expectEqual(@as(usize, 2), schedule.released);
    try testing.expectEqual(@as(usize, 2), fake.callCount());
}

test "RawDiff failure prevents later Comments acquisition" {
    var release_pr: std.atomic.Value(bool) = .init(false);
    var release_account: std.atomic.Value(bool) = .init(false);
    var release_diff: std.atomic.Value(bool) = .init(false);
    var responses = testRemoteResponses(200);
    responses[0].released = &release_account;
    responses[1].status = 404;
    responses[1].released = &release_diff;
    responses[3].released = &release_pr;
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var schedule: TestLoadSchedule = .init(&.{ &release_account, &release_diff, &release_pr });
    defer schedule.threaded.deinit();
    defer {
        release_pr.store(true, .release);
        release_account.store(true, .release);
        release_diff.store(true, .release);
    }

    try expectTestSessionNotFound(schedule.io(), bb);
    try testing.expectEqual(@as(usize, 3), schedule.released);
    try testing.expectEqual(@as(usize, 3), fake.callCount());
}

test "Comments failure prevents later RawDiff acquisition" {
    var release_pr: std.atomic.Value(bool) = .init(false);
    var release_account: std.atomic.Value(bool) = .init(false);
    var release_comments: std.atomic.Value(bool) = .init(false);
    var responses = testRemoteResponses(200);
    responses[0].released = &release_account;
    responses[2].status = 404;
    responses[2].released = &release_comments;
    responses[3].released = &release_pr;
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var schedule: TestLoadSchedule = .init(&.{ &release_pr, &release_comments, &release_account });
    defer schedule.threaded.deinit();
    defer {
        release_pr.store(true, .release);
        release_account.store(true, .release);
        release_comments.store(true, .release);
    }

    try expectTestSessionNotFound(schedule.io(), bb);
    try testing.expectEqual(@as(usize, 3), schedule.released);
    try testing.expectEqual(@as(usize, 3), fake.callCount());
}

test "PullRequest completion gives Comments priority over RawDiff" {
    var release_pr: std.atomic.Value(bool) = .init(false);
    var release_account: std.atomic.Value(bool) = .init(false);
    var release_comments: std.atomic.Value(bool) = .init(false);
    var release_diff: std.atomic.Value(bool) = .init(false);
    const base = testRemoteResponses(200);
    const responses = [_]Canned{
        withRelease(base[0], &release_account),
        withRelease(base[1], &release_diff),
        withRelease(base[2], &release_comments),
        withRelease(base[3], &release_pr),
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var claimed = false;
    var future = try testing.io.concurrent(loadTestSession, .{ testing.io, bb });
    defer {
        release_pr.store(true, .release);
        release_account.store(true, .release);
        release_comments.store(true, .release);
        release_diff.store(true, .release);
        if (future.await(testing.io)) |candidate| {
            if (!claimed) candidate.destroy();
        } else |_| {}
    }

    try spinUntil(&fake, .{ .call_count = 2 });
    release_pr.store(true, .release);
    try spinUntil(&fake, .{ .call_count = 3 });
    try testing.expect(std.mem.indexOf(u8, fake.lastUrl().?, "/comments") != null);
    release_account.store(true, .release);
    release_comments.store(true, .release);
    try spinUntil(&fake, .{ .call_count = 4 });
    release_diff.store(true, .release);

    const s = try future.await(testing.io);
    claimed = true;
    defer s.destroy();
    try testing.expectEqual(@as(usize, 2), fake.maxActiveRequests());
}

fn loadTestSession(io: Io, bb: Client) !*Session {
    return loadWith(io, std.heap.page_allocator, bb, "repo", 7);
}

fn expectTestSessionNotFound(io: Io, bb: Client) !void {
    if (loadTestSession(io, bb)) |session| {
        session.destroy();
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expectEqual(error.NotFound, err);
    }
}

const TestLoadSchedule = struct {
    threaded: Io.Threaded,
    vtable: Io.VTable = undefined,
    coordinator: std.Thread.Id = undefined,
    releases: []const *std.atomic.Value(bool),
    released: usize = 0,

    fn init(releases: []const *std.atomic.Value(bool)) TestLoadSchedule {
        return .{ .threaded = .init(std.heap.page_allocator, .{}), .releases = releases };
    }

    fn io(self: *TestLoadSchedule) Io {
        const underlying = self.threaded.io();
        self.vtable = underlying.vtable.*;
        self.vtable.futexWait = wait;
        self.vtable.groupCancel = cancel;
        self.coordinator = std.Thread.getCurrentId();
        return .{ .userdata = underlying.userdata, .vtable = &self.vtable };
    }

    fn cancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(userdata.?));
        const self: *TestLoadSchedule = @fieldParentPtr("threaded", threaded);
        for (self.releases) |released| released.store(true, .release);
        threaded.io().vtable.groupCancel(userdata, group, token);
    }

    fn wait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(userdata.?));
        const self: *TestLoadSchedule = @fieldParentPtr("threaded", threaded);
        const underlying = threaded.io();
        if (std.Thread.getCurrentId() != self.coordinator or expected != 0)
            return underlying.vtable.futexWait(userdata, ptr, expected, timeout);

        // Select awaits an empty completion queue through a fresh Condition.
        // The next queue wait follows consumption of the previous completion.
        std.debug.assert(timeout == .none);
        // A completion put between the unlock and this wait is not consumed yet.
        if (@atomicLoad(u32, ptr, .acquire) != expected) return;
        if (self.released == self.releases.len) return error.Canceled;
        self.releases[self.released].store(true, .release);
        self.released += 1;
        // A spurious wake must not release the next response before consumption.
        while (@atomicLoad(u32, ptr, .acquire) == expected)
            try underlying.vtable.futexWait(userdata, ptr, expected, timeout);
    }
};

const TestWait = union(enum) {
    call_count: usize,
};

fn spinUntil(fake: *FakeHttpClient, wait: TestWait) !void {
    for (0..100_000_000) |_| {
        const ready = switch (wait) {
            .call_count => |count| fake.callCount() >= count,
        };
        if (ready) return;
        std.atomic.spinLoopHint();
    }
    return error.TestTimeout;
}

fn withRelease(canned: Canned, released: *std.atomic.Value(bool)) Canned {
    var controlled = canned;
    controlled.released = released;
    return controlled;
}

fn testRemoteResponses(account_status: u16) [4]Canned {
    const pr_json =
        \\{ "id": 7, "title": "T", "state": "OPEN", "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature/x" }, "commit": { "hash": "aaaa" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "bbbb" } },
        \\  "participants": [] }
    ;
    const diff_text = "diff --git a/f.zig b/f.zig\n--- a/f.zig\n+++ b/f.zig\n@@ -1 +1 @@\n-a\n+b\n";
    return .{
        .{ .request_key = "/user", .status = account_status, .body = "{ \"uuid\": \"{ada}\" }" },
        .{ .request_key = "/pullrequests/7/diff", .body = diff_text },
        .{ .request_key = "/pullrequests/7/comments", .body = "{ \"values\": [] }" },
        .{ .request_key = "/pullrequests/7", .body = pr_json },
    };
}

test "diagnostics a failed local git command keeps its termination in the worker record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = bbr.diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    var leaf: ?bbr.diagnostic.Leaf = null;
    const boundary = sink.handle(.session_load, .{}).withLeaf(&leaf);
    // The file system root is not inside a Git worktree, so git rev-parse exits with 128.
    var git = bbr.git.ShellGitClient.init(testing.allocator, testing.io, &env);
    git.cwd = .{ .path = "/" };
    git.diagnostic = boundary;
    try testing.expectError(error.NotAGitRepo, loadLocalWith(testing.allocator, git.gitClient(), null, null, boundary));
    const recorded = boundary.failure(.execute, .{ .zig = error.NotAGitRepo }, @src());
    try testing.expectEqual(bbr.diagnostic.Phase.execute, recorded.phase);
    try testing.expectEqual(error.NotAGitRepo, recorded.cause.git.err.?);
    try testing.expectEqual(@as(u32, 128), recorded.cause.git.code);
}

test "diagnostics a failed local diff keeps its termination in one worker record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    try env.put("HOME", home);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    const commands = [_][]const []const u8{
        &.{ "git", "init", "-b", "main" },
        &.{ "git", "-c", "user.name=Reviewer", "-c", "user.email=reviewer@example.test", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "--allow-empty", "-m", "base" },
        &.{ "git", "config", "diff.algorithm", "invalid" },
    };
    for (commands) |argv| {
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = argv,
            .cwd = .{ .path = home },
            .environ_map = &env,
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }
    var sink = bbr.diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    var leaf: ?bbr.diagnostic.Leaf = null;
    const boundary = sink.handle(.session_load, .{}).withLeaf(&leaf);
    var git = bbr.git.ShellGitClient.init(testing.allocator, testing.io, &env);
    git.cwd = .{ .path = home };
    git.diagnostic = boundary;

    try testing.expectError(error.UnknownRef, loadLocalWith(testing.allocator, git.gitClient(), "main", "main", boundary));
    try testing.expectEqual(@as(u64, 0), sink.sequence);
    const recorded = boundary.failure(.execute, .{ .zig = error.UnknownRef }, @src());
    try testing.expectEqual(@as(u64, 1), sink.sequence);
    try testing.expectEqual(bbr.diagnostic.Phase.execute, recorded.phase);
    try testing.expectEqual(.git, std.meta.activeTag(recorded.cause));
    try testing.expectEqual(error.UnknownRef, recorded.cause.git.err.?);
    try testing.expectEqual(.exited, recorded.cause.git.kind);
    try testing.expectEqual(@as(u32, 128), recorded.cause.git.code);
}

test "a mention label holds nothing the display filter removes" {
    try std.testing.expect(validMentionName("Ada \xe2\x80\x9cA\xe2\x80\x9d"));
    for ([_][]const u8{ "Ada\xc2\x85", "A\xe2\x80\xaeB", "A\x1b[31m", "A\x07" }) |name| try std.testing.expect(!validMentionName(name));
}
