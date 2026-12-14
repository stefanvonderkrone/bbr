const std = @import("std");
const bbr = @import("bbr");

pub const WorkspaceSource = enum { remote, saved_snapshot };

pub const Context = struct {
    allocator: std.mem.Allocator,
    branch: ?[]u8 = null,
    found_workspace: ?[]u8 = null,
    found_in: WorkspaceSource = .remote,
    selected_workspace: ?[]u8 = null,

    pub fn deinit(self: *Context) void {
        if (self.branch) |value| self.allocator.free(value);
        if (self.found_workspace) |value| self.allocator.free(value);
        if (self.selected_workspace) |value| self.allocator.free(value);
        self.* = .{ .allocator = self.allocator };
    }

    pub fn setBranch(self: *Context, value: []const u8) !void {
        const owned = try self.allocator.dupe(u8, value);
        if (self.branch) |old| self.allocator.free(old);
        self.branch = owned;
    }

    pub fn setWorkspaceMismatch(self: *Context, source: WorkspaceSource, found: []const u8, selected: []const u8) !void {
        const found_owned = try self.allocator.dupe(u8, found);
        errdefer self.allocator.free(found_owned);
        const selected_owned = try self.allocator.dupe(u8, selected);
        if (self.found_workspace) |old| self.allocator.free(old);
        if (self.selected_workspace) |old| self.allocator.free(old);
        self.found_workspace = found_owned;
        self.found_in = source;
        self.selected_workspace = selected_owned;
    }
};

pub const Lookup = struct {
    git: bbr.git.GitClient,
    context: *Context,
};

pub const Ids = struct {
    repository: []const u8,
    pr_id: u64,
};

pub fn find(allocator: std.mem.Allocator, bb: bbr.bitbucket.Client, lookup: Lookup, repository: ?[]const u8) !Ids {
    const location = try bbr.startup.locate(allocator, lookup.git, repository);
    if (location.remote_workspace) |workspace| {
        if (!std.ascii.eqlIgnoreCase(workspace, bb.cred.workspace)) {
            try lookup.context.setWorkspaceMismatch(.remote, workspace, bb.cred.workspace);
            return error.WorkspaceMismatch;
        }
    }
    const branch = location.branch orelse return error.DetachedHead;
    try lookup.context.setBranch(branch);
    const source_repository = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ bb.cred.workspace, location.repo_slug });
    const items = try bb.listPullRequests(allocator, location.repo_slug, .{ .source_branch = branch });
    var found: ?u64 = null;
    for (items) |item| {
        if (!std.ascii.eqlIgnoreCase(item.source_repository, source_repository)) continue;
        if (found != null) return error.SeveralAdjacentPullRequests;
        found = item.id;
    }
    return .{
        .repository = location.repo_slug,
        .pr_id = found orelse return error.NoAdjacentPullRequest,
    };
}
