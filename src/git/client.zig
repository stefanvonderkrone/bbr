//! The `GitClient` seam: a ptr+vtable interface (same shape as `HttpClient`)
//! over the local `git` binary. M4 needs only the read-only inspection subset —
//! the current branch and the tracking Remote — to drive startup PR detection.
//! M14 extends that seam with the committed-data subset used by local review.
//!
//! `ShellGitClient` shells out via `std.process.run`; `FakeGitClient` returns
//! canned values so resolution logic is testable without a real repo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const remote_mod = @import("remote.zig");
const Remote = remote_mod.Remote;
const Rewrite = remote_mod.Rewrite;
const diagnostics = @import("../diagnostics.zig");

pub const GitError = error{
    /// Git failed for a reason other than the named miss.
    GitFailed,
    /// The working directory is not inside a git worktree.
    NotAGitRepo,
    /// HEAD names a branch that has no commit yet.
    UnbornBranch,
    /// No `origin` remote is configured.
    NoRemote,
    /// HEAD is detached — there is no current branch to match a PR against.
    DetachedHead,
    /// A requested revision cannot be resolved to a commit.
    UnknownRef,
    /// Git has no locally recorded default branch for the selected Remote.
    NoDefaultBaseRef,
    /// A requested blob does not exist at the resolved commit.
    BlobNotFound,
};

/// Canonical Ref identity plus the commit captured for one Session.
pub const ResolvedRef = struct {
    canonical: []const u8,
    commit: []const u8,
};

pub const Worktree = struct {
    path: []const u8,
    head: []const u8,
    branch: ?[]const u8 = null,
};

pub const GitClient = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The current worktree's branch name, owned by `allocator`.
        currentBranch: *const fn (ptr: *anyopaque, allocator: Allocator) anyerror![]u8,
        /// The tracking `origin` remote resolved to a Bitbucket workspace/repo.
        /// Both `Remote` slices are owned by `allocator`.
        remote: *const fn (ptr: *anyopaque, allocator: Allocator) anyerror!Remote,
        resolve_ref: *const fn (ptr: *anyopaque, allocator: Allocator, ref: []const u8) anyerror!ResolvedRef,
        default_base_ref: *const fn (ptr: *anyopaque, allocator: Allocator, source_ref: []const u8) anyerror![]u8,
        common_dir: *const fn (ptr: *anyopaque, allocator: Allocator) anyerror![]u8,
        worktrees: *const fn (ptr: *anyopaque, allocator: Allocator) anyerror![]Worktree,
        /// `diagnostic` receives the termination of a failed read. Each caller passes the
        /// slot of its own failure, because one client can serve concurrent reads.
        diff: *const fn (ptr: *anyopaque, allocator: Allocator, base_commit: []const u8, source_commit: []const u8, diagnostic: diagnostics.Handle) anyerror![]u8,
        blob: *const fn (ptr: *anyopaque, allocator: Allocator, commit: []const u8, path: []const u8, diagnostic: diagnostics.Handle) anyerror![]u8,
        repository_remote: *const fn (ptr: *anyopaque, allocator: Allocator, source_ref: []const u8) anyerror![]u8,
    };

    pub fn currentBranch(self: GitClient, allocator: Allocator) ![]u8 {
        return self.vtable.currentBranch(self.ptr, allocator);
    }

    pub fn remote(self: GitClient, allocator: Allocator) !Remote {
        return self.vtable.remote(self.ptr, allocator);
    }

    pub fn resolveRef(self: GitClient, allocator: Allocator, ref: []const u8) !ResolvedRef {
        return self.vtable.resolve_ref(self.ptr, allocator, ref);
    }

    pub fn defaultBaseRef(self: GitClient, allocator: Allocator, source_ref: []const u8) ![]u8 {
        return self.vtable.default_base_ref(self.ptr, allocator, source_ref);
    }

    pub fn commonDir(self: GitClient, allocator: Allocator) ![]u8 {
        return self.vtable.common_dir(self.ptr, allocator);
    }

    pub fn worktrees(self: GitClient, allocator: Allocator) ![]Worktree {
        return self.vtable.worktrees(self.ptr, allocator);
    }

    pub fn diff(self: GitClient, allocator: Allocator, base_commit: []const u8, source_commit: []const u8, diagnostic: diagnostics.Handle) ![]u8 {
        return self.vtable.diff(self.ptr, allocator, base_commit, source_commit, diagnostic);
    }

    pub fn blob(self: GitClient, allocator: Allocator, commit: []const u8, path: []const u8, diagnostic: diagnostics.Handle) ![]u8 {
        return self.vtable.blob(self.ptr, allocator, commit, path, diagnostic);
    }

    pub fn repositoryRemote(self: GitClient, allocator: Allocator, source_ref: []const u8) ![]u8 {
        return self.vtable.repository_remote(self.ptr, allocator, source_ref);
    }
};

/// Real implementation: runs `git` in `cwd` (default: the process CWD).
pub const ShellGitClient = struct {
    gpa: Allocator,
    io: Io,
    cwd: std.process.Child.Cwd = .inherit,
    /// Copies this environment with LC_ALL=C.
    environ_map: *const std.process.Environ.Map,
    /// Receives the termination or launch error behind each failure of a command other than
    /// `diff` and `blob`, which take the handle of their caller. The client records nothing.
    diagnostic: diagnostics.Handle = .{},

    pub fn init(gpa: Allocator, io: Io, environ_map: *const std.process.Environ.Map) ShellGitClient {
        return .{ .gpa = gpa, .io = io, .environ_map = environ_map };
    }

    pub fn gitClient(self: *ShellGitClient) GitClient {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: GitClient.VTable = .{
        .currentBranch = currentBranch,
        .remote = remote,
        .resolve_ref = resolveRef,
        .default_base_ref = defaultBaseRef,
        .common_dir = commonDir,
        .worktrees = worktrees,
        .diff = diff,
        .blob = blob,
        .repository_remote = repositoryRemote,
    };

    const parent_search_miss = "not a git repository (or any";

    const Miss = union(enum) {
        /// Every failed termination returns this error.
        any: anyerror,
        /// A matching exit returns the miss. Other failed terminations return GitFailed.
        exact: struct { err: anyerror, code: ?u8 = null, stderr: ?[]const u8 = null },
    };

    /// Returns trimmed stdout owned by `allocator`. Stderr only classifies an exact miss.
    fn run(
        self: *ShellGitClient,
        allocator: Allocator,
        args: []const []const u8,
        miss: Miss,
    ) ![]u8 {
        const stdout = try self.runRaw(allocator, args, miss, self.diagnostic);
        errdefer allocator.free(stdout);
        const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
        // Shrink to the trimmed extent so the caller owns exactly what it sees.
        if (trimmed.len != stdout.len) {
            const owned = try allocator.dupe(u8, trimmed);
            allocator.free(stdout);
            return owned;
        }
        return stdout;
    }

    /// Run Git while preserving stdout byte-for-byte. Diff and blob content use
    /// this path; metadata commands use `run`, which trims line endings.
    /// A launch failure, such as a missing git binary, keeps its own error.
    fn runRaw(self: *ShellGitClient, allocator: Allocator, args: []const []const u8, miss: Miss, diagnostic: diagnostics.Handle) ![]u8 {
        var environ_map = try self.environ_map.clone(allocator);
        defer environ_map.deinit();
        try environ_map.put("LC_ALL", "C");
        const res = std.process.run(allocator, self.io, .{
            .argv = args,
            .cwd = self.cwd,
            .environ_map = &environ_map,
        }) catch |err| {
            diagnostic.note(.{ .err = err, .phase = .launch });
            return err;
        };
        defer allocator.free(res.stderr);
        errdefer allocator.free(res.stdout);

        const termination: @FieldType(diagnostics.Cause, "git") = switch (res.term) {
            .exited => |code| if (code == 0) return res.stdout else .{ .kind = .exited, .code = code },
            .signal => |signal| .{ .kind = .signal, .code = @intFromEnum(signal) },
            .stopped => |signal| .{ .kind = .stopped, .code = @intFromEnum(signal) },
            .unknown => |code| .{ .kind = .unknown, .code = code },
        };
        const err = switch (miss) {
            .any => |err| err,
            .exact => |exact| switch (res.term) {
                .exited => |code| if ((exact.code != null and exact.code.? == code) or
                    (exact.stderr != null and std.mem.indexOf(u8, res.stderr, exact.stderr.?) != null))
                    exact.err
                else
                    error.GitFailed,
                .signal, .stopped, .unknown => error.GitFailed,
            },
        };
        var cause = termination;
        cause.err = err;
        diagnostic.note(.{ .err = err, .phase = .execute, .cause = .{ .git = cause } });
        return err;
    }

    fn currentBranch(ptr: *anyopaque, allocator: Allocator) anyerror![]u8 {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        const branch = self.run(allocator, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" }, .{ .exact = .{ .err = error.NotAGitRepo, .stderr = parent_search_miss } }) catch |err| switch (err) {
            error.GitFailed => {
                var leaf: ?diagnostics.Leaf = null;
                var lookup = self.*;
                lookup.diagnostic = self.diagnostic.withLeaf(&leaf);
                const symbolic = lookup.run(allocator, &.{ "git", "symbolic-ref", "-q", "HEAD" }, .{ .any = error.GitFailed }) catch |probe_err| switch (probe_err) {
                    error.GitFailed => return err,
                    else => {
                        self.diagnostic.adopt(&leaf);
                        return probe_err;
                    },
                };
                allocator.free(symbolic);
                return error.UnbornBranch;
            },
            else => return err,
        };
        errdefer allocator.free(branch);
        // `rev-parse --abbrev-ref HEAD` prints "HEAD" verbatim when detached.
        if (std.mem.eql(u8, branch, "HEAD")) {
            return GitError.DetachedHead;
        }
        return branch;
    }

    fn remote(ptr: *anyopaque, allocator: Allocator) anyerror!Remote {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));

        // Everything transient (raw URL, config output, parsed rewrites) lives in
        // a scratch arena; only the final Remote is duped into `allocator`.
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const url = try self.run(sa, &.{ "git", "remote", "get-url", "origin" }, .{ .exact = .{ .err = error.NoRemote, .code = 2, .stderr = parent_search_miss } });
        const rewrites = try self.readInsteadOf(sa);

        const r = try remote_mod.parse(url, rewrites);
        return .{
            .workspace = try allocator.dupe(u8, r.workspace),
            .repo_slug = try allocator.dupe(u8, r.repo_slug),
        };
    }

    fn resolveRef(ptr: *anyopaque, allocator: Allocator, ref: []const u8) anyerror!ResolvedRef {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const commit_expr = try std.fmt.allocPrint(sa, "{s}^{{commit}}", .{ref});
        const commit = try self.run(sa, &.{ "git", "rev-parse", "--verify", "--end-of-options", commit_expr }, .{ .any = error.UnknownRef });
        const symbolic = try self.run(sa, &.{ "git", "rev-parse", "--symbolic-full-name", "--verify", "--end-of-options", ref }, .{ .any = error.UnknownRef });
        return .{
            .canonical = try allocator.dupe(u8, if (symbolic.len > 0) symbolic else commit),
            .commit = try allocator.dupe(u8, commit),
        };
    }

    fn defaultBaseRef(ptr: *anyopaque, allocator: Allocator, source_ref: []const u8) anyerror![]u8 {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();

        var remote_name: []const u8 = "origin";
        const heads = "refs/heads/";
        if (std.mem.startsWith(u8, source_ref, heads)) {
            const branch = source_ref[heads.len..];
            const key = try std.fmt.allocPrint(sa, "branch.{s}.remote", .{branch});
            var leaf: ?diagnostics.Leaf = null;
            var lookup = self.*;
            lookup.diagnostic = self.diagnostic.withLeaf(&leaf);
            remote_name = lookup.run(sa, &.{ "git", "config", "--get", key }, .{ .any = error.NoRemote }) catch |err| switch (err) {
                error.Canceled => {
                    self.diagnostic.adopt(&leaf);
                    return error.Canceled;
                },
                error.OutOfMemory => {
                    self.diagnostic.adopt(&leaf);
                    return error.OutOfMemory;
                },
                else => "origin",
            };
            if (std.mem.eql(u8, remote_name, ".")) return error.NoDefaultBaseRef;
        }
        const remote_head = try std.fmt.allocPrint(sa, "refs/remotes/{s}/HEAD", .{remote_name});
        const base = try self.run(sa, &.{ "git", "symbolic-ref", remote_head }, .{ .any = error.NoDefaultBaseRef });
        return allocator.dupe(u8, base);
    }

    fn commonDir(ptr: *anyopaque, allocator: Allocator) anyerror![]u8 {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        return self.run(allocator, &.{ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" }, .{ .exact = .{ .err = error.NotAGitRepo, .stderr = parent_search_miss } });
    }

    fn worktrees(ptr: *anyopaque, allocator: Allocator) anyerror![]Worktree {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const raw = try self.run(scratch.allocator(), &.{ "git", "worktree", "list", "--porcelain" }, .{ .exact = .{ .err = error.NotAGitRepo, .stderr = parent_search_miss } });

        var result: std.ArrayList(Worktree) = .empty;
        errdefer {
            for (result.items) |tree| {
                allocator.free(tree.path);
                allocator.free(tree.head);
                if (tree.branch) |branch| allocator.free(branch);
            }
            result.deinit(allocator);
        }
        var path: ?[]const u8 = null;
        var head: ?[]const u8 = null;
        var branch: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) {
                if (path != null and head != null) {
                    try result.append(allocator, .{
                        .path = try allocator.dupe(u8, path.?),
                        .head = try allocator.dupe(u8, head.?),
                        .branch = if (branch) |name| try allocator.dupe(u8, name) else null,
                    });
                }
                path = null;
                head = null;
                branch = null;
            } else if (std.mem.startsWith(u8, line, "worktree ")) {
                path = line["worktree ".len..];
            } else if (std.mem.startsWith(u8, line, "HEAD ")) {
                head = line["HEAD ".len..];
            } else if (std.mem.startsWith(u8, line, "branch ")) {
                branch = line["branch ".len..];
            }
        }
        if (path != null and head != null) {
            try result.append(allocator, .{
                .path = try allocator.dupe(u8, path.?),
                .head = try allocator.dupe(u8, head.?),
                .branch = if (branch) |name| try allocator.dupe(u8, name) else null,
            });
        }
        return result.toOwnedSlice(allocator);
    }

    fn diff(ptr: *anyopaque, allocator: Allocator, base_commit: []const u8, source_commit: []const u8, diagnostic: diagnostics.Handle) anyerror![]u8 {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        return self.runRaw(allocator, &.{ "git", "diff", "--find-renames", "--full-index", "--no-ext-diff", "--no-color", base_commit, source_commit }, .{ .any = error.UnknownRef }, diagnostic);
    }

    fn blob(ptr: *anyopaque, allocator: Allocator, commit: []const u8, path: []const u8, diagnostic: diagnostics.Handle) anyerror![]u8 {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const spec = try std.fmt.allocPrint(scratch.allocator(), "{s}:{s}", .{ commit, path });
        const contents = try self.runRaw(scratch.allocator(), &.{ "git", "show", spec }, .{ .any = error.BlobNotFound }, diagnostic);
        return allocator.dupe(u8, contents);
    }

    fn repositoryRemote(ptr: *anyopaque, allocator: Allocator, source_ref: []const u8) anyerror![]u8 {
        const self: *ShellGitClient = @ptrCast(@alignCast(ptr));
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var remote_name: []const u8 = "origin";
        const heads = "refs/heads/";
        if (std.mem.startsWith(u8, source_ref, heads)) {
            const branch = source_ref[heads.len..];
            const key = try std.fmt.allocPrint(sa, "branch.{s}.remote", .{branch});
            var leaf: ?diagnostics.Leaf = null;
            var lookup = self.*;
            lookup.diagnostic = self.diagnostic.withLeaf(&leaf);
            remote_name = lookup.run(sa, &.{ "git", "config", "--get", key }, .{ .any = error.NoRemote }) catch |err| switch (err) {
                error.Canceled => {
                    self.diagnostic.adopt(&leaf);
                    return error.Canceled;
                },
                error.OutOfMemory => {
                    self.diagnostic.adopt(&leaf);
                    return error.OutOfMemory;
                },
                else => "origin",
            };
            if (std.mem.eql(u8, remote_name, ".")) return error.NoRemote;
        }
        const url = try self.run(sa, &.{ "git", "remote", "get-url", remote_name }, .{ .exact = .{ .err = error.NoRemote, .code = 2, .stderr = parent_search_miss } });
        return remote_mod.normalize(allocator, url, try self.readInsteadOf(sa));
    }

    /// Read `url.<base>.insteadOf` rewrites via `git config --get-regexp`. Git
    /// lowercases the key, so the output lines read `url.<base>.insteadof <alias>`.
    /// Returns an empty slice when none are configured. All memory is `sa`-owned.
    fn readInsteadOf(self: *ShellGitClient, sa: Allocator) ![]Rewrite {
        // A missing key makes git exit 1; treat that as "no rewrites".
        var leaf: ?diagnostics.Leaf = null;
        var lookup = self.*;
        lookup.diagnostic = self.diagnostic.withLeaf(&leaf);
        const out = lookup.run(sa, &.{ "git", "config", "--get-regexp", "url\\..*\\.insteadof" }, .{ .any = error.NoRemote }) catch |err| switch (err) {
            error.Canceled => {
                self.diagnostic.adopt(&leaf);
                return error.Canceled;
            },
            error.OutOfMemory => {
                self.diagnostic.adopt(&leaf);
                return error.OutOfMemory;
            },
            else => return &.{},
        };

        var list: std.ArrayList(Rewrite) = .empty;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const key = line[0..sp];
            const alias = line[sp + 1 ..];
            const prefix = "url.";
            const suffix = ".insteadof";
            if (!std.mem.startsWith(u8, key, prefix)) continue;
            if (!std.mem.endsWith(u8, key, suffix)) continue;
            const base = key[prefix.len .. key.len - suffix.len];
            if (base.len == 0 or alias.len == 0) continue;
            try list.append(sa, .{ .alias = alias, .base = base });
        }
        return list.toOwnedSlice(sa);
    }
};

test "diagnostics Git metadata distinguishes true misses from failed Git runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("HOME", root);
    try env.put("GIT_CEILING_DIRECTORIES", root);
    try env.put("LC_ALL", "de_DE.UTF-8");
    try tmp.dir.createDirPath(testing.io, "broken");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "broken/.git", .data = "garbage\n" });
    const broken = try std.fs.path.join(testing.allocator, &.{ root, "broken" });
    defer testing.allocator.free(broken);
    var shell = ShellGitClient.init(testing.allocator, testing.io, &env);
    shell.cwd = .{ .path = broken };
    var leaf: ?diagnostics.Leaf = null;
    shell.diagnostic = (diagnostics.Handle{}).withLeaf(&leaf);
    const client = shell.gitClient();
    try testing.expectError(error.GitFailed, client.currentBranch(testing.allocator));
    try testing.expectEqual(error.GitFailed, leaf.?.err);
    try testing.expectEqual(.exited, leaf.?.cause.?.git.kind);
    try testing.expectEqual(@as(u32, 128), leaf.?.cause.?.git.code);
    try testing.expectEqual(error.GitFailed, leaf.?.cause.?.git.err.?);
    leaf = null;
    try testing.expectError(error.GitFailed, client.remote(testing.allocator));
    try testing.expectEqual(error.GitFailed, leaf.?.err);
    try testing.expectEqual(.exited, leaf.?.cause.?.git.kind);
    try testing.expectEqual(@as(u32, 128), leaf.?.cause.?.git.code);
    try testing.expectEqual(error.GitFailed, leaf.?.cause.?.git.err.?);

    const missing_gitdir = try std.fmt.allocPrint(testing.allocator, "gitdir: {s}/missing\n", .{root});
    defer testing.allocator.free(missing_gitdir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "broken/.git", .data = missing_gitdir });
    leaf = null;
    try testing.expectError(error.GitFailed, client.currentBranch(testing.allocator));
    try testing.expectEqual(error.GitFailed, leaf.?.err);
    try testing.expectEqual(@as(u32, 128), leaf.?.cause.?.git.code);
    leaf = null;
    try testing.expectError(error.GitFailed, client.remote(testing.allocator));
    try testing.expectEqual(error.GitFailed, leaf.?.err);
    try testing.expectEqual(@as(u32, 128), leaf.?.cause.?.git.code);
    try testing.expectError(error.GitFailed, client.commonDir(testing.allocator));

    try tmp.dir.createDirPath(testing.io, "plain");
    const plain = try std.fs.path.join(testing.allocator, &.{ root, "plain" });
    defer testing.allocator.free(plain);
    shell.cwd = .{ .path = plain };
    try testing.expectError(error.NotAGitRepo, client.currentBranch(testing.allocator));
    try testing.expectError(error.NotAGitRepo, client.commonDir(testing.allocator));
    try testing.expectError(error.NoRemote, client.remote(testing.allocator));

    try tmp.dir.createDirPath(testing.io, "repository");
    const repository = try std.fs.path.join(testing.allocator, &.{ root, "repository" });
    defer testing.allocator.free(repository);
    const commands = [_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "-c", "user.name=bbr", "-c", "user.email=bbr@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "base" },
        &.{ "git", "checkout", "-q", "--detach" },
    };
    for (commands) |argv| {
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = argv,
            .cwd = .{ .path = repository },
            .environ_map = &env,
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        if (std.mem.eql(u8, argv[1], "init")) {
            shell.cwd = .{ .path = repository };
            try testing.expectError(error.UnbornBranch, client.currentBranch(testing.allocator));
        }
    }
    shell.cwd = .{ .path = repository };
    try testing.expectError(error.NoRemote, client.remote(testing.allocator));
    try testing.expectError(error.DetachedHead, client.currentBranch(testing.allocator));
    try testing.expectEqualStrings("de_DE.UTF-8", env.get("LC_ALL").?);
}

test "diagnostics an unborn-branch probe launch failure reaches the boundary once" {
    const Failure = struct {
        var calls: usize = 0;

        fn spawn(userdata: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
            calls += 1;
            if (calls == 1) return testing.io.vtable.processSpawn(userdata, options);
            return error.SystemResources;
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git", .data = "garbage\n" });
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("HOME", root);
    try env.put("GIT_CEILING_DIRECTORIES", root);
    try env.put("XDG_STATE_HOME", root);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    var leaf: ?diagnostics.Leaf = null;
    const diagnostic = sink.handle(.startup, .{}).withLeaf(&leaf);
    var vtable = testing.io.vtable.*;
    vtable.processSpawn = Failure.spawn;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    var shell = ShellGitClient.init(testing.allocator, io, &env);
    shell.cwd = .{ .path = root };
    shell.diagnostic = diagnostic;
    Failure.calls = 0;

    try testing.expectError(error.SystemResources, shell.gitClient().currentBranch(testing.allocator));
    try testing.expectEqual(error.SystemResources, leaf.?.err);
    try testing.expectEqual(.launch, leaf.?.phase.?);
    try testing.expect(leaf.?.cause == null);
    try testing.expectEqual(@as(u64, 0), sink.sequence);
    const failure = diagnostic.failure(.read, .{ .zig = error.SystemResources }, @src());
    try testing.expectEqual(.launch, failure.phase);
    try testing.expectEqual(error.SystemResources, failure.cause.zig);
    try testing.expect(leaf == null);
    try testing.expectEqual(@as(u64, 1), sink.sequence);
}

test "diagnostics Git metadata fallbacks leave no evidence for a later failure" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    try runTestProcess(path, &.{ "git", "init", "-b", "main" });
    try runTestProcess(path, &.{ "git", "remote", "add", "origin", "https://bitbucket.org/team/repo.git" });
    try runTestProcess(path, &.{ "git", "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    var shell = ShellGitClient.init(testing.allocator, testing.io, &env);
    shell.cwd = .{ .path = path };
    var leaf: ?diagnostics.Leaf = null;
    shell.diagnostic = (diagnostics.Handle{}).withLeaf(&leaf);
    const client = shell.gitClient();

    const base = try client.defaultBaseRef(testing.allocator, "refs/heads/main");
    defer testing.allocator.free(base);
    try testing.expectEqualStrings("refs/remotes/origin/main", base);
    try testing.expect(shell.diagnostic.failure(.validate, .{ .zig = error.NoRemote }, @src()).cause == .zig);

    const remote_name = try client.repositoryRemote(testing.allocator, "refs/heads/main");
    defer testing.allocator.free(remote_name);
    try testing.expectEqualStrings("bitbucket.org/team/repo", remote_name);
    try testing.expect(shell.diagnostic.failure(.validate, .{ .zig = error.NoRemote }, @src()).cause == .zig);

    const remote_value = try client.remote(testing.allocator);
    defer testing.allocator.free(remote_value.workspace);
    defer testing.allocator.free(remote_value.repo_slug);
    try testing.expectEqualStrings("team", remote_value.workspace);
    try testing.expect(shell.diagnostic.failure(.validate, .{ .zig = error.NoRemote }, @src()).cause == .zig);
}

test "diagnostics Git metadata fallbacks propagate cancellation and allocation failure" {
    const Failure = struct {
        var err: std.process.SpawnError = error.Canceled;
        var calls: usize = 0;

        fn spawn(_: ?*anyopaque, _: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
            calls += 1;
            return err;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.processSpawn = Failure.spawn;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    for ([_]std.process.SpawnError{ error.Canceled, error.OutOfMemory }) |err| {
        Failure.err = err;
        var shell = ShellGitClient.init(testing.allocator, io, &env);
        Failure.calls = 0;
        try testing.expectError(err, shell.gitClient().defaultBaseRef(testing.allocator, "refs/heads/main"));
        try testing.expectEqual(@as(usize, 1), Failure.calls);
        Failure.calls = 0;
        try testing.expectError(err, shell.gitClient().repositoryRemote(testing.allocator, "refs/heads/main"));
        try testing.expectEqual(@as(usize, 1), Failure.calls);
        Failure.calls = 0;
        try testing.expectError(err, shell.readInsteadOf(testing.allocator));
        try testing.expectEqual(@as(usize, 1), Failure.calls);
    }
}

/// Test double: returns canned values (or errors) for each seam call.
pub const FakeGitClient = struct {
    pub const BlobOutcome = union(enum) { content: []const u8, failure: anyerror };
    pub const BlobFixture = struct {
        commit: []const u8,
        path: []const u8,
        outcome: BlobOutcome,
    };

    branch: anyerror![]const u8 = error.NotAGitRepo,
    remote_result: anyerror!Remote = error.NoRemote,
    resolved_ref: anyerror!ResolvedRef = error.UnknownRef,
    default_base: anyerror![]const u8 = error.NoDefaultBaseRef,
    common_dir_result: anyerror![]const u8 = error.NotAGitRepo,
    worktree_result: anyerror![]const Worktree = error.NotAGitRepo,
    diff_result: anyerror![]const u8 = error.UnknownRef,
    blob_result: anyerror![]const u8 = error.BlobNotFound,
    blob_fixtures: []const BlobFixture = &.{},
    repository_remote_result: anyerror![]const u8 = error.NoRemote,
    diff_calls: usize = 0,
    blob_calls: usize = 0,

    pub fn gitClient(self: *FakeGitClient) GitClient {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: GitClient.VTable = .{
        .currentBranch = currentBranch,
        .remote = remote,
        .resolve_ref = resolveRef,
        .default_base_ref = defaultBaseRef,
        .common_dir = commonDir,
        .worktrees = worktrees,
        .diff = diff,
        .blob = blob,
        .repository_remote = repositoryRemote,
    };

    fn currentBranch(ptr: *anyopaque, allocator: Allocator) anyerror![]u8 {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        const b = try self.branch;
        return allocator.dupe(u8, b);
    }

    fn remote(ptr: *anyopaque, allocator: Allocator) anyerror!Remote {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        const r = try self.remote_result;
        return .{
            .workspace = try allocator.dupe(u8, r.workspace),
            .repo_slug = try allocator.dupe(u8, r.repo_slug),
        };
    }

    fn resolveRef(ptr: *anyopaque, allocator: Allocator, _: []const u8) anyerror!ResolvedRef {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        const ref = try self.resolved_ref;
        return .{ .canonical = try allocator.dupe(u8, ref.canonical), .commit = try allocator.dupe(u8, ref.commit) };
    }

    fn defaultBaseRef(ptr: *anyopaque, allocator: Allocator, _: []const u8) anyerror![]u8 {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        return allocator.dupe(u8, try self.default_base);
    }

    fn commonDir(ptr: *anyopaque, allocator: Allocator) anyerror![]u8 {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        return allocator.dupe(u8, try self.common_dir_result);
    }

    fn worktrees(ptr: *anyopaque, allocator: Allocator) anyerror![]Worktree {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        const source = try self.worktree_result;
        const copy = try allocator.alloc(Worktree, source.len);
        errdefer allocator.free(copy);
        for (source, 0..) |tree, i| copy[i] = .{
            .path = try allocator.dupe(u8, tree.path),
            .head = try allocator.dupe(u8, tree.head),
            .branch = if (tree.branch) |branch| try allocator.dupe(u8, branch) else null,
        };
        return copy;
    }

    fn diff(ptr: *anyopaque, allocator: Allocator, _: []const u8, _: []const u8, _: diagnostics.Handle) anyerror![]u8 {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        self.diff_calls += 1;
        return allocator.dupe(u8, try self.diff_result);
    }

    fn blob(ptr: *anyopaque, allocator: Allocator, commit: []const u8, path: []const u8, _: diagnostics.Handle) anyerror![]u8 {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        if (self.blob_fixtures.len > 0) {
            const fixture_index = self.blob_calls;
            self.blob_calls += 1;
            if (fixture_index >= self.blob_fixtures.len) return error.UnexpectedBlobRead;
            const fixture = self.blob_fixtures[fixture_index];
            if (!std.mem.eql(u8, fixture.commit, commit)) return error.UnexpectedCommit;
            if (!std.mem.eql(u8, fixture.path, path)) return error.UnexpectedPath;
            return switch (fixture.outcome) {
                .content => |content| allocator.dupe(u8, content),
                .failure => |err| err,
            };
        }
        self.blob_calls += 1;
        return allocator.dupe(u8, try self.blob_result);
    }

    fn repositoryRemote(ptr: *anyopaque, allocator: Allocator, _: []const u8) anyerror![]u8 {
        const self: *FakeGitClient = @ptrCast(@alignCast(ptr));
        return allocator.dupe(u8, try self.repository_remote_result);
    }
};

const testing = std.testing;

test "Git failures return their typed error and leave the record to the boundary" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    try runTestProcess(home, &.{ "git", "init", "-b", "main" });
    var shell = ShellGitClient.init(testing.allocator, testing.io, &env);
    shell.cwd = .{ .path = home };
    try testing.expectError(error.UnknownRef, shell.gitClient().resolveRef(testing.allocator, "missing-ref"));
    try testing.expectError(error.UnknownRef, shell.gitClient().diff(testing.allocator, "missing-base", "missing-source", .{}));
    try testing.expectError(error.NoRemote, shell.run(testing.allocator, &.{ "git", "config", "--file", "/dev/null", "--get", "bbr.missing" }, .{ .any = error.NoRemote }));
    try testing.expectError(error.FileNotFound, shell.runRaw(testing.allocator, &.{"/bbr-no-such-executable"}, .{ .any = error.NotAGitRepo }, .{}));
}

test "fake reports the current branch" {
    var fake: FakeGitClient = .{ .branch = "feature/timeout" };
    const gc = fake.gitClient();
    const b = try gc.currentBranch(testing.allocator);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("feature/timeout", b);
}

test "fake surfaces a detached-head error" {
    var fake: FakeGitClient = .{ .branch = GitError.DetachedHead };
    const gc = fake.gitClient();
    try testing.expectError(GitError.DetachedHead, gc.currentBranch(testing.allocator));
}

test "fake resolves a remote, caller owns the strings" {
    var fake: FakeGitClient = .{ .remote_result = .{ .workspace = "check24", .repo_slug = "sample" } };
    const gc = fake.gitClient();
    const r = try gc.remote(testing.allocator);
    defer testing.allocator.free(r.workspace);
    defer testing.allocator.free(r.repo_slug);
    try testing.expectEqualStrings("check24", r.workspace);
    try testing.expectEqualStrings("sample", r.repo_slug);
}

test "fake surfaces a missing remote" {
    var fake: FakeGitClient = .{ .remote_result = GitError.NoRemote };
    const gc = fake.gitClient();
    try testing.expectError(GitError.NoRemote, gc.remote(testing.allocator));
}

test "shell client resolves refs and acquires committed review material" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo_path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(repo_path);

    try runTestProcess(repo_path, &.{ "git", "init", "-b", "main" });
    try runTestProcess(repo_path, &.{ "git", "config", "user.email", "reviewer@example.test" });
    try runTestProcess(repo_path, &.{ "git", "config", "user.name", "Reviewer" });
    try runTestProcess(repo_path, &.{ "sh", "-c", "printf 'old\\n' > f.zig" });
    try runTestProcess(repo_path, &.{ "git", "add", "f.zig" });
    try runTestProcess(repo_path, &.{ "git", "commit", "-m", "base" });
    try runTestProcess(repo_path, &.{ "git", "remote", "add", "origin", "https://example.test/team/repo.git" });
    try runTestProcess(repo_path, &.{ "git", "update-ref", "refs/remotes/origin/main", "HEAD" });
    try runTestProcess(repo_path, &.{ "git", "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    try runTestProcess(repo_path, &.{ "git", "switch", "-c", "feature" });
    try runTestProcess(repo_path, &.{ "git", "config", "branch.feature.remote", "origin" });
    try runTestProcess(repo_path, &.{ "git", "config", "branch.feature.merge", "refs/heads/feature" });
    try runTestProcess(repo_path, &.{ "sh", "-c", "printf 'new\\n' > f.zig" });
    try runTestProcess(repo_path, &.{ "git", "commit", "-am", "feature" });

    var shell = ShellGitClient.init(testing.allocator, testing.io, &env);
    shell.cwd = .{ .path = repo_path };
    const client = shell.gitClient();

    const source = try client.resolveRef(testing.allocator, "feature");
    defer testing.allocator.free(source.canonical);
    defer testing.allocator.free(source.commit);
    try testing.expectEqualStrings("refs/heads/feature", source.canonical);
    try testing.expectEqual(@as(usize, 40), source.commit.len);

    const base_name = try client.defaultBaseRef(testing.allocator, source.canonical);
    defer testing.allocator.free(base_name);
    try testing.expectEqualStrings("refs/remotes/origin/main", base_name);
    const base = try client.resolveRef(testing.allocator, base_name);
    defer testing.allocator.free(base.canonical);
    defer testing.allocator.free(base.commit);

    const raw = try client.diff(testing.allocator, base.commit, source.commit, .{});
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "-old") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "+new") != null);

    const contents = try client.blob(testing.allocator, source.commit, "f.zig", .{});
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("new\n", contents);

    const common = try client.commonDir(testing.allocator);
    defer testing.allocator.free(common);
    try testing.expect(std.mem.endsWith(u8, common, "/.git"));
    const normalized_remote = try client.repositoryRemote(testing.allocator, source.canonical);
    defer testing.allocator.free(normalized_remote);
    try testing.expectEqualStrings("example.test/team/repo", normalized_remote);
    const trees = try client.worktrees(testing.allocator);
    defer {
        for (trees) |tree| {
            testing.allocator.free(tree.path);
            testing.allocator.free(tree.head);
            if (tree.branch) |branch| testing.allocator.free(branch);
        }
        testing.allocator.free(trees);
    }
    try testing.expectEqual(@as(usize, 1), trees.len);
    try testing.expectEqualStrings("refs/heads/feature", trees[0].branch.?);

    try runTestProcess(repo_path, &.{ "git", "config", "branch.feature.remote", "." });
    try testing.expectError(error.NoDefaultBaseRef, client.defaultBaseRef(testing.allocator, source.canonical));
}

test "M22 read shell client diff gives full binary blob ids whatever core.abbrev is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo_path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(repo_path);

    try runTestProcess(repo_path, &.{ "git", "init", "-b", "main" });
    try runTestProcess(repo_path, &.{ "git", "config", "user.email", "reviewer@example.test" });
    try runTestProcess(repo_path, &.{ "git", "config", "user.name", "Reviewer" });
    try runTestProcess(repo_path, &.{ "git", "config", "core.abbrev", "4" });
    try runTestProcess(repo_path, &.{ "sh", "-c", "printf 'old\\000' > logo.bin" });
    try runTestProcess(repo_path, &.{ "git", "add", "logo.bin" });
    try runTestProcess(repo_path, &.{ "git", "commit", "-m", "base" });
    try runTestProcess(repo_path, &.{ "sh", "-c", "printf 'new\\000' > logo.bin" });
    try runTestProcess(repo_path, &.{ "git", "commit", "-am", "feature" });

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var shell = ShellGitClient.init(testing.allocator, testing.io, &env);
    shell.cwd = .{ .path = repo_path };
    const client = shell.gitClient();
    const base = try client.resolveRef(testing.allocator, "main~1");
    defer testing.allocator.free(base.canonical);
    defer testing.allocator.free(base.commit);
    const source = try client.resolveRef(testing.allocator, "main");
    defer testing.allocator.free(source.canonical);
    defer testing.allocator.free(source.commit);

    const raw = try client.diff(testing.allocator, base.commit, source.commit, .{});
    defer testing.allocator.free(raw);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try @import("../diff/parser.zig").parse(arena.allocator(), raw);
    try testing.expectEqual(@as(usize, 1), parsed.files.len);
    try testing.expect(parsed.files[0].content.new.? == .binary);
    const ids = parsed.files[0].blob_ids.?;
    // `git hash-object` names the same blobs, so the ids are the full ids.
    try expectBlobId(repo_path, "old\x00", ids.old);
    try expectBlobId(repo_path, "new\x00", ids.new);
}

fn expectBlobId(cwd: []const u8, contents: []const u8, id: []const u8) !void {
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/blob", .{cwd});
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = contents });
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "git", "hash-object", "blob" }, .cwd = .{ .path = cwd } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(@as(usize, 40), id.len);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, result.stdout, "\n"), id);
}

fn runTestProcess(cwd: []const u8, argv: []const []const u8) !void {
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = argv, .cwd = .{ .path = cwd } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.TestProcessFailed,
        else => return error.TestProcessFailed,
    }
}
