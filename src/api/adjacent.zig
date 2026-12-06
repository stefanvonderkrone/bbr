const std = @import("std");
const bbr = @import("bbr");

pub const Context = struct {
    allocator: std.mem.Allocator,
    branch: ?[]u8 = null,
    remote_workspace: ?[]u8 = null,
    selected_workspace: ?[]u8 = null,

    pub fn deinit(self: *Context) void {
        if (self.branch) |value| self.allocator.free(value);
        if (self.remote_workspace) |value| self.allocator.free(value);
        if (self.selected_workspace) |value| self.allocator.free(value);
        self.* = .{ .allocator = self.allocator };
    }

    pub fn setBranch(self: *Context, value: []const u8) !void {
        const owned = try self.allocator.dupe(u8, value);
        if (self.branch) |old| self.allocator.free(old);
        self.branch = owned;
    }

    pub fn setWorkspaces(self: *Context, remote: []const u8, selected: []const u8) !void {
        const remote_owned = try self.allocator.dupe(u8, remote);
        errdefer self.allocator.free(remote_owned);
        const selected_owned = try self.allocator.dupe(u8, selected);
        if (self.remote_workspace) |old| self.allocator.free(old);
        if (self.selected_workspace) |old| self.allocator.free(old);
        self.remote_workspace = remote_owned;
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
            try lookup.context.setWorkspaces(workspace, bb.cred.workspace);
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
