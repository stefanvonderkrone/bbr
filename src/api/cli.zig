//! `bbr api` dispatcher: one verb table row per endpoint, global
//! `--profile` / `--workspace` / `--json` / `--help`, per-verb long flags. Never starts
//! the TUI: this module only builds `StdHttpClient` + `Client` and runs one
//! verb. Add a new endpoint as one `Client` method + one table row (+ one
//! function in the matching `src/api/*.zig` resource file).

const std = @import("std");
const bbr = @import("bbr");
const arg = @import("args.zig");
const workspaces = @import("workspaces.zig");
const repositories = @import("repositories.zig");
const pullrequests = @import("pullrequests.zig");
const comments = @import("comments.zig");
const adjacent = @import("adjacent.zig");
const tasks = @import("tasks.zig");
const files = @import("files.zig");
const commits = @import("commits.zig");
const branches = @import("branches.zig");
const users = @import("users.zig");
const snapshots = @import("snapshots.zig");
const out = @import("output.zig");

pub const Verb = struct {
    name: []const u8,
    summary: []const u8,
    help: []const u8,
    example: []const u8,
    /// Long flags without `--`, except the `global_flags` that every verb takes.
    value_flags: []const []const u8 = &.{},
    switch_flags: []const []const u8 = &.{},
    handler: union(enum) {
        bitbucket: *const fn (std.process.Init, bbr.bitbucket.Client, []const []const u8, bool) anyerror!void,
        adjacent: *const fn (std.process.Init, bbr.bitbucket.Client, adjacent.Lookup, []const []const u8, bool) anyerror!void,
    },

    pub fn dispatch(self: Verb, init: std.process.Init, bb: bbr.bitbucket.Client, lookup: adjacent.Lookup, args: []const []const u8, json: bool) !void {
        return switch (self.handler) {
            .bitbucket => |handler| handler(init, bb, args, json),
            .adjacent => |handler| handler(init, bb, lookup, args, json),
        };
    }
};

pub const verbs = [_]Verb{
    .{ .name = "list-workspaces", .summary = "list workspaces for the authenticated account", .help = workspaces.list_help, .example = "bbr api list-workspaces --pagelen 10 --no-follow", .value_flags = &.{ "pagelen", "page", "query", "sort", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = workspaces.runList } },
    .{ .name = "get-workspace", .summary = "get one workspace", .help = workspaces.get_help, .example = "bbr api get-workspace --workspace demo", .handler = .{ .bitbucket = workspaces.runGet } },
    .{ .name = "list-workspace-members", .summary = "list Workspace Member names and UUIDs", .help = workspaces.members_help, .example = "bbr api list-workspace-members --json", .value_flags = &.{ "pagelen", "page", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = workspaces.runListMembers } },
    .{ .name = "search-workspace-members", .summary = "find Workspace Member UUIDs by name", .help = workspaces.search_members_help, .example = "bbr api search-workspace-members --name 'Ada Lovelace' --json", .value_flags = &.{ "name", "pagelen", "concurrency", "limit" }, .handler = .{ .bitbucket = workspaces.runSearchMembers } },
    .{ .name = "list-repositories", .summary = "list repositories in a workspace", .help = repositories.list_help, .example = "bbr api list-repositories --workspace demo --limit 10", .value_flags = &.{ "pagelen", "page", "query", "sort", "concurrency", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = repositories.runList } },
    .{ .name = "get-repository", .summary = "get one repository", .help = repositories.get_help, .example = "bbr api get-repository --workspace demo --repository sample", .value_flags = &.{"repository"}, .handler = .{ .bitbucket = repositories.runGet } },
    .{ .name = "create-branch", .summary = "create a branch from a commit or branch", .help = branches.create_help, .example = "bbr api create-branch --repository sample --name feature/example --target main", .value_flags = &.{ "repository", "name", "target" }, .handler = .{ .bitbucket = branches.runCreate } },
    .{ .name = "list-branches", .summary = "list branches in a repository", .help = branches.list_help, .example = "bbr api list-branches --repository sample --sort name --limit 10", .value_flags = &.{ "repository", "pagelen", "page", "query", "sort", "concurrency", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = branches.runList } },
    .{ .name = "get-branch", .summary = "get a branch and its target commit", .help = branches.get_help, .example = "bbr api get-branch --repository sample --name feature/example", .value_flags = &.{ "repository", "name" }, .handler = .{ .bitbucket = branches.runGet } },
    .{ .name = "list-pull-requests", .summary = "list pull requests in a repository", .help = pullrequests.list_help, .example = "bbr api list-pull-requests --repository sample --state OPEN --pagelen 10 --page 2 --no-follow", .value_flags = &.{ "repository", "state", "source-branch", "pagelen", "page", "query", "sort", "concurrency", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = pullrequests.runList } },
    .{ .name = "list-workspace-pull-requests", .summary = "list Workspace pull requests by author or reviewer", .help = pullrequests.workspace_list_help, .example = "bbr api list-workspace-pull-requests --reviewer '{reviewer}' --repository sample --repository other --state OPEN --state MERGED --limit 20", .value_flags = &.{ "author", "reviewer", "repository", "state", "query", "concurrency", "limit" }, .handler = .{ .bitbucket = pullrequests.runListWorkspace } },
    .{ .name = "get-pull-request", .summary = "get one pull request", .help = pullrequests.get_help, .example = "bbr api get-pull-request --repository sample --pull-request-id 42", .value_flags = &.{ "repository", "pull-request-id" }, .handler = .{ .bitbucket = pullrequests.runGet } },
    .{ .name = "get-pull-request-snapshot", .summary = "read Threads, Tasks, and Verdicts of PullRequests", .help = snapshots.help, .example = "bbr api get-pull-request-snapshot --pull-request sample/42 --pull-request other/7 --json", .value_flags = &.{ "pull-request", "out", "since" }, .handler = .{ .adjacent = snapshots.run } },
    .{ .name = "list-default-reviewers", .summary = "list a repository's default reviewers", .help = repositories.default_reviewers_help, .example = "bbr api list-default-reviewers --repository sample --effective", .value_flags = &.{ "repository", "pagelen", "page", "concurrency", "limit" }, .switch_flags = &.{ "effective", "no-follow" }, .handler = .{ .bitbucket = repositories.runListDefaultReviewers } },
    .{ .name = "create-pull-request", .summary = "create a ready or draft pull request", .help = pullrequests.create_help, .example = "bbr api create-pull-request --repository sample --title 'Example change' --source-branch feature/example --draft true", .value_flags = &.{ "repository", "title", "source-branch", "source-repository", "destination-branch", "description", "description-file", "reviewer", "draft", "close-source-branch" }, .switch_flags = &.{ "clear-reviewers", "default-reviewers", "effective" }, .handler = .{ .bitbucket = pullrequests.runCreate } },
    .{ .name = "update-pull-request", .summary = "update an open pull request", .help = pullrequests.update_help, .example = "bbr api update-pull-request --repository sample --pull-request-id 42 --draft false", .value_flags = &.{ "repository", "pull-request-id", "title", "source-branch", "destination-branch", "description", "description-file", "reviewer", "draft", "close-source-branch" }, .switch_flags = &.{ "clear-reviewers", "default-reviewers", "effective" }, .handler = .{ .bitbucket = pullrequests.runUpdate } },
    .{ .name = "decline-pull-request", .summary = "close a pull request without merging", .help = pullrequests.decline_help, .example = "bbr api decline-pull-request --repository sample --pull-request-id 42", .value_flags = &.{ "repository", "pull-request-id" }, .handler = .{ .bitbucket = pullrequests.runDecline } },
    .{ .name = "list-commit-pull-requests", .summary = "list pull requests for a commit", .help = pullrequests.commit_list_help, .example = "bbr api list-commit-pull-requests --repository sample --commit abc123 --limit 10", .value_flags = &.{ "repository", "commit", "pagelen", "page", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = pullrequests.runListCommit } },
    .{ .name = "list-commits", .summary = "list commits (PR, revision, or from..to range)", .help = commits.help, .example = "bbr api list-commits --repository sample --revision main --limit 10", .value_flags = &.{ "repository", "pull-request-id", "revision", "from", "to", "pagelen", "page", "query", "sort", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = commits.run } },
    .{ .name = "get-diff", .summary = "raw diff of a pull request", .help = files.diff_help, .example = "bbr api get-diff --repository sample --pull-request-id 42 --out review.diff", .value_flags = &.{ "repository", "pull-request-id", "out" }, .handler = .{ .bitbucket = files.runDiff } },
    .{ .name = "get-compare-diff", .summary = "raw diff between two commits", .help = files.compare_help, .example = "bbr api get-compare-diff --repository sample --from abc123 --to def456 --patch", .value_flags = &.{ "repository", "from", "to", "out" }, .switch_flags = &.{"patch"}, .handler = .{ .bitbucket = files.runCompare } },
    .{ .name = "get-blob", .summary = "file bytes at a commit", .help = files.blob_help, .example = "bbr api get-blob --repository sample --commit abc123 --path src/main.zig --out main.zig", .value_flags = &.{ "repository", "commit", "path", "out" }, .handler = .{ .bitbucket = files.runBlob } },
    .{ .name = "check-blob", .summary = "verify file metadata at a commit", .help = files.check_help, .example = "bbr api check-blob --repository sample --commit abc123 --path src/main.zig --attributes -", .value_flags = &.{ "repository", "commit", "path", "attributes" }, .handler = .{ .bitbucket = files.runCheck } },
    .{ .name = "list-comments", .summary = "list comments on a pull request", .help = comments.list_help, .example = "bbr api list-comments --repository sample --pull-request-id 42 --no-head --limit 10", .value_flags = &.{ "repository", "pull-request-id", "source-commit", "destination-commit", "pagelen", "page", "query", "sort", "limit", "state-filter" }, .switch_flags = &.{ "no-head", "no-follow" }, .handler = .{ .adjacent = comments.runList } },
    .{ .name = "get-comment", .summary = "get one comment", .help = comments.get_help, .example = "bbr api get-comment --repository sample --pull-request-id 42 --comment-id 7", .value_flags = &.{ "repository", "pull-request-id", "comment-id" }, .handler = .{ .adjacent = comments.runGet } },
    .{ .name = "create-comment", .summary = "create a comment or reply", .help = comments.create_help, .example = "bbr api create-comment --repository sample --pull-request-id 42 --body 'Please add a test.'", .value_flags = &.{ "repository", "pull-request-id", "body", "body-file", "parent-id", "path", "to", "from", "start-to", "start-from", "file-path", "source-commit" }, .handler = .{ .adjacent = comments.runCreate } },
    .{ .name = "update-comment", .summary = "edit a comment body", .help = comments.update_help, .example = "bbr api update-comment --repository sample --pull-request-id 42 --comment-id 7 --body 'Please test this case.'", .value_flags = &.{ "repository", "pull-request-id", "comment-id", "body", "body-file" }, .handler = .{ .adjacent = comments.runUpdate } },
    .{ .name = "delete-comment", .summary = "delete a comment", .help = comments.delete_help, .example = "bbr api delete-comment --repository sample --pull-request-id 42 --comment-id 7", .value_flags = &.{ "repository", "pull-request-id", "comment-id" }, .handler = .{ .bitbucket = comments.runDelete } },
    .{ .name = "resolve-comment", .summary = "resolve a comment thread", .help = comments.resolve_help, .example = "bbr api resolve-comment --repository sample --pull-request-id 42 --comment-id 7", .value_flags = &.{ "repository", "pull-request-id", "comment-id" }, .handler = .{ .adjacent = comments.runResolve } },
    .{ .name = "reopen-comment", .summary = "reopen a comment thread", .help = comments.reopen_help, .example = "bbr api reopen-comment --repository sample --pull-request-id 42 --comment-id 7", .value_flags = &.{ "repository", "pull-request-id", "comment-id" }, .handler = .{ .adjacent = comments.runReopen } },
    .{ .name = "list-tasks", .summary = "list tasks on a pull request", .help = tasks.list_help, .example = "bbr api list-tasks --repository sample --pull-request-id 42 --state-filter UNRESOLVED --limit 10", .value_flags = &.{ "repository", "pull-request-id", "state-filter", "pagelen", "page", "query", "sort", "limit" }, .switch_flags = &.{"no-follow"}, .handler = .{ .bitbucket = tasks.runList } },
    .{ .name = "get-task", .summary = "get one task", .help = tasks.get_help, .example = "bbr api get-task --repository sample --pull-request-id 42 --task-id 3", .value_flags = &.{ "repository", "pull-request-id", "task-id" }, .handler = .{ .bitbucket = tasks.runGet } },
    .{ .name = "create-task", .summary = "create a task", .help = tasks.create_help, .example = "bbr api create-task --repository sample --pull-request-id 42 --content 'Add a test.'", .value_flags = &.{ "repository", "pull-request-id", "content", "content-file", "comment-id" }, .handler = .{ .bitbucket = tasks.runCreate } },
    .{ .name = "update-task", .summary = "update a task (content and/or state)", .help = tasks.update_help, .example = "bbr api update-task --repository sample --pull-request-id 42 --task-id 3 --state RESOLVED", .value_flags = &.{ "repository", "pull-request-id", "task-id", "content", "content-file", "state" }, .handler = .{ .bitbucket = tasks.runUpdate } },
    .{ .name = "delete-task", .summary = "delete a task", .help = tasks.delete_help, .example = "bbr api delete-task --repository sample --pull-request-id 42 --task-id 3", .value_flags = &.{ "repository", "pull-request-id", "task-id" }, .handler = .{ .bitbucket = tasks.runDelete } },
    .{ .name = "resolve-task", .summary = "resolve a task", .help = tasks.resolve_help, .example = "bbr api resolve-task --repository sample --pull-request-id 42 --task-id 3", .value_flags = &.{ "repository", "pull-request-id", "task-id" }, .handler = .{ .bitbucket = tasks.runResolve } },
    .{ .name = "reopen-task", .summary = "reopen a task", .help = tasks.reopen_help, .example = "bbr api reopen-task --repository sample --pull-request-id 42 --task-id 3", .value_flags = &.{ "repository", "pull-request-id", "task-id" }, .handler = .{ .bitbucket = tasks.runReopen } },
    .{ .name = "whoami", .summary = "authenticated account UUID", .help = pullrequests.whoami_help, .example = "bbr api whoami --json", .handler = .{ .bitbucket = pullrequests.runWhoami } },
    .{ .name = "get-user", .summary = "get an account by account ID or UUID", .help = users.get_help, .example = "bbr api get-user --user-id ACCOUNT_ID --json", .value_flags = &.{"user-id"}, .handler = .{ .bitbucket = users.runGet } },
    .{ .name = "get-verdict", .summary = "reviewer verdict for an account", .help = pullrequests.get_verdict_help, .example = "bbr api get-verdict --repository sample --pull-request-id 42 --uuid '{reviewer}'", .value_flags = &.{ "repository", "pull-request-id", "uuid" }, .handler = .{ .bitbucket = pullrequests.runGetVerdict } },
    .{ .name = "set-verdict", .summary = "set the reviewer verdict", .help = pullrequests.set_verdict_help, .example = "bbr api set-verdict --repository sample --pull-request-id 42 --verdict approved --expected-source-commit abc123", .value_flags = &.{ "repository", "pull-request-id", "verdict", "expected-source-commit" }, .handler = .{ .bitbucket = pullrequests.runSetVerdict } },
};

pub const help = blk: {
    var text: []const u8 =
        \\usage: bbr api [--profile NAME] [--workspace SLUG] [--json] VERB [options]
        \\
        \\Talk to the Bitbucket Cloud REST API (api.bitbucket.org/2.0) without the TUI.
        \\Global flags can go before or after the verb.
        \\--profile selects a saved Profile. --workspace overrides its Workspace and BITBUCKET_WORKSPACE.
        \\--json prints machine-readable JSON. --help prints this reference.
        \\`bbr api VERB --help` prints the verb's options. All flags are long
        \\`--kebab-case`; there are no short aliases.
        \\
        \\Verbs:
        \\
    ;
    var name_width: usize = 0;
    for (verbs) |verb| name_width = @max(name_width, verb.name.len);
    for (verbs) |verb| text = text ++ "  " ++ verb.name ++ (" " ** (name_width - verb.name.len + 2)) ++ verb.summary ++ "\n";
    break :blk text ++ "\nAuth comes from `bbr auth login` Profiles with per-field BITBUCKET_* overrides.\n" ++
        "Profile selection: --profile, BBR_PROFILE, Active Profile, default.\n" ++
        "Workspace selection: --workspace, BITBUCKET_WORKSPACE, selected Profile.\n";
};

/// Global `bbr api` flags, also completed before and after the verb.
pub const global_flags = [_][]const u8{ "profile", "workspace", "json", "help" };

const flag_sets = blk: {
    @setEvalBranchQuota(200_000);
    var values: []const []const u8 = &.{ "profile", "workspace" };
    var switches: []const []const u8 = &.{"json"};
    for (verbs) |verb| {
        for (verb.value_flags, 0..) |flag, index| {
            checkRowFlag(verb, flag, contains(verb.value_flags[0..index], flag) or contains(verb.switch_flags, flag));
            if (contains(switches, flag)) @compileError("--" ++ flag ++ " takes a value in bbr api " ++ verb.name ++ " but is a switch in another row of `verbs` in src/api/cli.zig");
            if (!contains(values, flag)) values = values ++ &[_][]const u8{flag};
        }
        for (verb.switch_flags, 0..) |flag, index| {
            checkRowFlag(verb, flag, contains(verb.switch_flags[0..index], flag));
            if (contains(values, flag)) @compileError("--" ++ flag ++ " is a switch in bbr api " ++ verb.name ++ " but takes a value in another row of `verbs` in src/api/cli.zig");
            if (!contains(switches, flag)) switches = switches ++ &[_][]const u8{flag};
        }
    }
    break :blk .{ .values = values, .switches = switches };
};

fn checkRowFlag(comptime verb: Verb, comptime flag: []const u8, comptime repeated: bool) void {
    if (contains(&global_flags, flag)) @compileError("bbr api " ++ verb.name ++ " lists global flag --" ++ flag ++ "; remove it from its row of `verbs` in src/api/cli.zig");
    if (repeated) @compileError("bbr api " ++ verb.name ++ " lists --" ++ flag ++ " twice in its row of `verbs` in src/api/cli.zig");
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

/// Every flag that takes a value (space or `=` form), globals first. The
/// `bbr completion` scripts embed it so value flags don't complete as switches.
pub const value_flags: []const []const u8 = flag_sets.values;

pub fn takesValue(name: []const u8) bool {
    return contains(value_flags, name);
}

/// Split argv (after `api`) into globals + verb + verb args.
/// Strips `--json`, `--workspace V`, and `--profile V` wherever
/// they appear as flags (never as a value-flag's value). Standalone `--help`
/// or `-h` sets help_only.
const Parsed = struct {
    verb: ?[]const u8,
    rest: []const []const u8,
    json: bool,
    workspace: ?[]const u8,
    profile: ?[]const u8,
    help_only: bool,
};

fn parseGlobal(
    gpa: std.mem.Allocator,
    argv: []const []const u8,
) !Parsed {
    var rest: std.ArrayList([]const u8) = .empty;
    errdefer rest.deinit(gpa);
    var verb: ?[]const u8 = null;
    var json = false;
    var workspace: ?[]const u8 = null;
    var profile: ?[]const u8 = null;
    var help_only = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (arg.isHelp(a)) {
            help_only = true;
            continue;
        }
        if (arg.splitFlag(a)) |f| {
            if (std.mem.eql(u8, f.name, "json") and f.value == null) {
                json = true;
                continue;
            }
            if (std.mem.eql(u8, f.name, "workspace") or std.mem.eql(u8, f.name, "profile")) {
                const v = if (f.value) |v| v else blk: {
                    i += 1;
                    if (i >= argv.len) return error.MissingValue;
                    break :blk argv[i];
                };
                if (v.len == 0) return error.MissingValue;
                if (std.mem.eql(u8, f.name, "workspace")) workspace = v else profile = v;
                continue;
            }
            // Any other flag: keep verbatim (plus its value, when it takes
            // one and uses the space form).
            try rest.append(gpa, a);
            if (f.value == null and takesValue(f.name)) {
                i += 1;
                if (i >= argv.len) return error.MissingValue;
                try rest.append(gpa, argv[i]);
            }
            continue;
        }
        // Positional: first one is the verb.
        if (verb == null) {
            verb = a;
        } else {
            try rest.append(gpa, a);
        }
    }
    return .{
        .verb = verb,
        .rest = try rest.toOwnedSlice(gpa),
        .json = json,
        .workspace = workspace,
        .profile = profile,
        .help_only = help_only,
    };
}

fn writeHelp(writer: *std.Io.Writer, name: ?[]const u8) !void {
    if (name) |n| {
        if (findVerb(n)) |verb| {
            try writer.writeAll(verb.help);
            try writer.writeAll("\nGlobal options: --profile NAME, --workspace SLUG, --json, --help.\n");
            try writer.print("\nExample:\n  {s}\n", .{verb.example});
            return;
        }
    }
    try writer.writeAll(help);
}

fn isOptionError(err: anyerror) bool {
    return switch (err) {
        error.UnknownFlag,
        error.MissingRequired,
        error.MissingValue,
        error.InvalidNumber,
        error.BadRequest,
        error.InvalidProfileName,
        => true,
        else => false,
    };
}

fn writeError(writer: *std.Io.Writer, verb: ?Verb, err: anyerror, detail: ?*const bbr.bitbucket.Client.ErrorDetail, context: ?*const adjacent.Context) !void {
    try writer.writeAll("bbr api");
    if (verb) |v| try writer.print(" {s}", .{v.name});
    const api_error = if (detail) |d| d.reason else null;
    if (api_error != null and api_error.? == err) {
        try writer.print(": Bitbucket rejected request ({s})", .{@errorName(api_error.?)});
        if (detail.?.message) |message| try writer.print(": {f}", .{out.joinLines(message)});
        try writer.writeAll("\n");
    } else if (isOptionError(err)) {
        try writer.print(": bad options ({s})\n", .{@errorName(err)});
        try writeHelp(writer, if (verb) |v| v.name else null);
    } else switch (err) {
        error.NoAdjacentPullRequest => try writer.print(
            ": No open PullRequest matches the Branch '{f}'. Use --repository and --pull-request-id to select a PullRequest.\n",
            .{out.line(if (context) |c| c.branch orelse "unknown" else "unknown")},
        ),
        error.SeveralAdjacentPullRequests => try writer.print(
            ": Several open PullRequests match the Branch '{f}'. Use --repository and --pull-request-id to select a PullRequest.\n",
            .{out.line(if (context) |c| c.branch orelse "unknown" else "unknown")},
        ),
        error.DetachedHead => try writer.writeAll(": HEAD is detached. Use --repository and --pull-request-id to select a PullRequest.\n"),
        error.NotAGitRepo => try writer.writeAll(": NotAGitRepo. bbr cannot read the current Branch. Use --repository and --pull-request-id to select a PullRequest.\n"),
        error.NoRemote, error.NotBitbucket, error.MalformedUrl => try writer.print(
            ": {s}. No Bitbucket Remote names the Repository. Use --repository and --pull-request-id to select a PullRequest.\n",
            .{@errorName(err)},
        ),
        error.WorkspaceMismatch => {
            const source: adjacent.WorkspaceSource = if (context) |c| c.found_in else .remote;
            try writer.print(
                ": {s} Workspace '{f}' differs from selected Workspace '{f}'. {s}\n",
                .{
                    if (source == .saved_snapshot) "Saved snapshot" else "Remote",
                    out.line(if (context) |c| c.found_workspace orelse "unknown" else "unknown"),
                    out.line(if (context) |c| c.selected_workspace orelse "unknown" else "unknown"),
                    if (source == .saved_snapshot)
                        "Use --workspace to select the saved snapshot Workspace, or name another --since file."
                    else
                        "Use --workspace to select the Remote Workspace, or use --repository and --pull-request-id.",
                },
            );
        },
        error.PullRequestAuthorCannotSetReviewerVerdict => try writer.writeAll(": You are the Author of this PullRequest. bbr does not set a Reviewer Verdict on it.\n"),
        error.MissingUsername, error.MissingToken, error.MissingWorkspace => try writer.print(
            ": MissingCredential ({s})\nRun `bbr auth login` or set BITBUCKET_USERNAME, BITBUCKET_TOKEN, and --workspace or BITBUCKET_WORKSPACE.\n",
            .{@errorName(err)},
        ),
        else => try writer.print(": {s}\n", .{@errorName(err)}),
    }
    if (verb) |v| {
        if (std.mem.eql(u8, v.name, "list-commit-pull-requests")) {
            switch (err) {
                error.PullRequestLinksIndexing => try writer.writeAll("Bitbucket still indexes PullRequest links. Run the command again after indexing completes.\n"),
                error.NotFound => try writer.writeAll("The Repository or commit links were not found. Links can lack an index. Select 'Go to pull request' on the commit's details page to install the Pull Request Commit Links app.\n"),
                else => {},
            }
        }
    }
}

/// Only report a registered verb in a positional slot. Never report a flag value.
fn diagnosticVerb(argv: []const []const u8) ?Verb {
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (arg.isHelp(a)) continue;
        if (arg.splitFlag(a)) |f| {
            if (f.value != null) continue;
            if (takesValue(f.name)) {
                i += 1;
                if (i >= argv.len) return null;
            } else if (!contains(flag_sets.switches, f.name)) {
                // An unknown flag can take a value. Do not guess its meaning.
                return null;
            }
            continue;
        }
        return findVerb(a);
    }
    return null;
}

fn findVerb(name: []const u8) ?Verb {
    for (verbs) |verb| if (std.mem.eql(u8, verb.name, name)) return verb;
    return null;
}

fn verbHelp(name: []const u8) []const u8 {
    return if (findVerb(name)) |verb| verb.help else help;
}

fn cliCredential(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    profile: ?[]const u8,
) !bbr.bitbucket.auth.OwnedCredential {
    if (workspace) |value| {
        var overrides = try env.clone(gpa);
        defer overrides.deinit();
        try overrides.put("BITBUCKET_WORKSPACE", value);
        return bbr.bitbucket.auth.resolve(gpa, io, &overrides, profile);
    }
    return bbr.bitbucket.auth.resolve(gpa, io, env, profile);
}

/// Entry from `main.zig`: `bbr api [...]`. Reads auth without loading TUI config.
pub fn run(init: std.process.Init, gpa: std.mem.Allocator, it: anytype, profile: ?[]const u8, diagnostic: bbr.diagnostics.Handle) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    while (it.next()) |a| argv.append(gpa, a) catch |err| {
        return bbr.cli_failure.fail(init.io, diagnostic, .prepare, .{ .zig = err }, @src(), writeError, .{ diagnosticVerb(argv.items), err, null, null });
    };
    var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = gpa, .io = init.io };
    defer detail.deinit();
    var context: adjacent.Context = .{ .allocator = gpa };
    defer context.deinit();
    runArgs(init, gpa, argv.items, profile, &detail, &context, diagnostic) catch |err|
        return reportFailure(init, diagnosticVerb(argv.items), err, &detail, &context, diagnostic);
}

/// The api boundary. It shows each failure that a verb returns and records it once.
fn reportFailure(init: std.process.Init, verb: ?Verb, err: anyerror, detail: *const bbr.bitbucket.Client.ErrorDetail, context: ?*const adjacent.Context, diagnostic: bbr.diagnostics.Handle) anyerror {
    switch (err) {
        error.StdoutClosed, error.Reported => return err,
        else => return bbr.cli_failure.fail(init.io, diagnostic, .execute, .{ .zig = err }, @src(), writeError, .{ verb, err, detail, context }),
    }
}

fn runArgs(init: std.process.Init, gpa: std.mem.Allocator, argv: []const []const u8, profile: ?[]const u8, detail: *bbr.bitbucket.Client.ErrorDetail, context: *adjacent.Context, diagnostic: bbr.diagnostics.Handle) !void {
    const parsed = try parseGlobal(gpa, argv);
    defer gpa.free(parsed.rest);

    if (parsed.verb == null and !parsed.help_only and parsed.rest.len != 0) return error.UnknownFlag;
    if (parsed.verb == null or parsed.help_only) return bbr.stdout.write(init.io, writeHelp, .{parsed.verb});
    const verb = parsed.verb.?;

    const entry = findVerb(verb) orelse return error.UnknownFlag;

    var owned = try cliCredential(gpa, init.io, init.environ_map, parsed.workspace, parsed.profile orelse profile);
    defer owned.deinit(gpa);

    var transport = bbr.http.StdHttpClient.init(gpa, init.io);
    defer transport.deinit();
    try transport.initDefaultProxies(init.arena.allocator(), init.environ_map);
    var bb = bbr.bitbucket.Client.init(transport.httpClient(), owned.credential());
    bb.diagnostic = diagnostic;
    bb.error_detail = detail;

    var shell = bbr.git.ShellGitClient.init(gpa, init.io, init.environ_map);
    shell.diagnostic = diagnostic;
    try entry.dispatch(init, bb, .{ .git = shell.gitClient(), .context = context }, parsed.rest, parsed.json);
}

test "parseGlobal extracts globals and verb" {
    const a = std.testing.allocator;
    const argv = [_][]const u8{ "--json", "--workspace", "myws", "get-pull-request", "--repository", "r" };
    const p = try parseGlobal(a, &argv);
    defer a.free(p.rest);
    try std.testing.expectEqualStrings("get-pull-request", p.verb.?);
    try std.testing.expect(p.json);
    try std.testing.expectEqualStrings("myws", p.workspace.?);
    try std.testing.expectEqual(@as(usize, 2), p.rest.len);
}

test "parseGlobal keeps flag values intact" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "--json", "--help", "-h" }) |value| {
        const p = try parseGlobal(a, &.{ "create-comment", "--body", value });
        defer a.free(p.rest);
        try std.testing.expect(!p.json);
        try std.testing.expect(!p.help_only);
        try std.testing.expectEqualStrings("create-comment", p.verb.?);
        try std.testing.expectEqual(@as(usize, 2), p.rest.len);
        try std.testing.expectEqualStrings("--body", p.rest[0]);
        try std.testing.expectEqualStrings(value, p.rest[1]);
    }
}

test "parseGlobal extracts Profiles without consuming verb flag values" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "--profile", "work", "create-comment", "--body", "--profile", "--workspace=demo" },
        &.{ "create-comment", "--body", "--profile", "--profile=work", "--workspace", "demo" },
    }) |argv| {
        const parsed = try parseGlobal(a, argv);
        defer a.free(parsed.rest);
        try std.testing.expectEqualStrings("work", parsed.profile.?);
        try std.testing.expectEqualStrings("demo", parsed.workspace.?);
        try std.testing.expectEqual(@as(usize, 2), parsed.rest.len);
        try std.testing.expectEqualStrings("--body", parsed.rest[0]);
        try std.testing.expectEqualStrings("--profile", parsed.rest[1]);
    }
    try std.testing.expectError(error.MissingValue, parseGlobal(a, &.{ "whoami", "--profile" }));
    try std.testing.expectError(error.MissingValue, parseGlobal(a, &.{ "whoami", "--profile=" }));
}

test "verb registry is unique and every entry has matching help" {
    var summary_column: ?usize = null;
    inline for (verbs, 0..) |verb, index| {
        for (verbs[index + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, verb.name, other.name));
        try std.testing.expect(std.mem.startsWith(u8, verbHelp(verb.name), "usage: bbr api " ++ verb.name));
        const row_start = std.mem.indexOf(u8, help, "  " ++ verb.name ++ "  ") orelse return error.TestUnexpectedResult;
        const column = std.mem.indexOf(u8, help[row_start..], verb.summary ++ "\n") orelse return error.TestUnexpectedResult;
        if (summary_column) |expected| try std.testing.expectEqual(expected, column) else summary_column = column;
        try std.testing.expect(std.mem.startsWith(u8, verb.example, "bbr api " ++ verb.name ++ " "));
        var buffer: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try writeHelp(&writer, verb.name);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), verb.example) != null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Global options: --profile NAME, --workspace SLUG, --json, --help.") != null);
    }
    try std.testing.expect(findVerb("frobnicate") == null);
    try std.testing.expectEqualStrings(help, verbHelp("frobnicate"));
    try std.testing.expectEqualStrings(pullrequests.list_help, verbHelp("list-pull-requests"));
    try std.testing.expectEqualStrings(pullrequests.set_verdict_help, verbHelp("set-verdict"));
}

const UsageFlag = struct { name: []const u8, takes_value: bool };

/// The next `--flag` in a help usage block. A flag takes a value when a word
/// such as `N`, `SLUG`, or `true|false` follows it.
fn nextUsageFlag(usage: []const u8, pos: *usize) ?UsageFlag {
    const start = std.mem.indexOfPos(u8, usage, pos.*, "--") orelse return null;
    var end = start + 2;
    while (end < usage.len and (std.ascii.isLower(usage[end]) or std.ascii.isDigit(usage[end]) or usage[end] == '-')) end += 1;
    pos.* = end;
    const takes_value = end + 1 < usage.len and usage[end] == ' ' and std.mem.indexOfScalar(u8, "[(|-", usage[end + 1]) == null;
    return .{ .name = usage[start + 2 .. end], .takes_value = takes_value };
}

test "every verb's help usage shows exactly the flags of its row" {
    var failed = false;
    for (verbs) |verb| {
        const usage = verb.help[0 .. std.mem.indexOf(u8, verb.help, "\n\n") orelse verb.help.len];
        var pos: usize = 0;
        while (nextUsageFlag(usage, &pos)) |flag| {
            if (contains(&global_flags, flag.name)) continue;
            if (contains(if (flag.takes_value) verb.value_flags else verb.switch_flags, flag.name)) continue;
            std.debug.print("bbr api {s}: help usage shows --{s} as a {s}, but its row of `verbs` in src/api/cli.zig does not\n", .{ verb.name, flag.name, if (flag.takes_value) "value flag" else "switch" });
            failed = true;
        }
        for ([_][]const []const u8{ verb.value_flags, verb.switch_flags }) |row_flags| {
            row: for (row_flags) |name| {
                pos = 0;
                while (nextUsageFlag(usage, &pos)) |flag| if (std.mem.eql(u8, flag.name, name)) continue :row;
                std.debug.print("bbr api {s}: its row of `verbs` in src/api/cli.zig lists --{s}, but its help usage does not\n", .{ verb.name, name });
                failed = true;
            }
        }
    }
    try std.testing.expect(!failed);
}

test "every verb with --pagelen names its maximum in the help" {
    var failed = false;
    for (verbs) |verb| {
        if (!contains(verb.value_flags, "pagelen") or std.mem.indexOf(u8, verb.help, "--pagelen accepts 1 to ") != null) continue;
        std.debug.print("bbr api {s}: its help does not include `workspaces.pagelenHelp`\n", .{verb.name});
        failed = true;
    }
    try std.testing.expect(!failed);
    try std.testing.expect(std.mem.indexOf(u8, findVerb("list-pull-requests").?.help, "--pagelen accepts 1 to 50 ") != null);
}

test "every verb with --concurrency names its default in the help" {
    var failed = false;
    for (verbs) |verb| {
        if (!contains(verb.value_flags, "concurrency") or std.mem.indexOf(u8, verb.help, "--concurrency bounds the parallel page requests of the whole command.\nIt defaults to ") != null) continue;
        std.debug.print("bbr api {s}: its help does not include `workspaces.concurrencyHelp`\n", .{verb.name});
        failed = true;
    }
    try std.testing.expect(!failed);
}

test "skills/bbr/VERBS.md lists every bbr api verb once" {
    const doc = @embedFile("bbr_verbs_md");
    var failed = false;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |line| {
        const name = bulletVerb(line) orelse continue;
        if (findVerb(name) != null) continue;
        std.debug.print("skills/bbr/VERBS.md lists `{s}`, which is not a row of `verbs` in src/api/cli.zig\n", .{name});
        failed = true;
    }
    for (verbs) |verb| {
        var count: usize = 0;
        lines.reset();
        while (lines.next()) |line| {
            if (std.mem.eql(u8, bulletVerb(line) orelse continue, verb.name)) count += 1;
        }
        if (count == 1) continue;
        std.debug.print("skills/bbr/VERBS.md must list `{s}` in one bullet; it lists it {d} times\n", .{ verb.name, count });
        failed = true;
    }
    try std.testing.expect(!failed);
}

test "every command in the bbr skill parses through its CLI handler" {
    var failed = false;
    var lookup_count: usize = 0;
    for (verbs) |verb| {
        const source = @embedFile("cli.zig");
        const start = std.mem.indexOf(u8, source, verb.name) orelse return error.TestUnexpectedResult;
        const command: DocCommand = .{
            .path = "src/api/cli.zig",
            .line = std.mem.count(u8, source[0..start], "\n") + 1,
            .text = verb.example["bbr api ".len..],
        };
        if (!try command.check()) failed = true;
    }
    for ([_]struct { path: []const u8, doc: []const u8 }{
        .{ .path = "skills/bbr/SKILL.md", .doc = @embedFile("bbr_skill_md") },
        .{ .path = "skills/bbr/VERBS.md", .doc = @embedFile("bbr_verbs_md") },
    }) |file| {
        if (!try bbrApiCommandsParse(file.path, file.doc, &lookup_count)) failed = true;
        var lines = std.mem.splitScalar(u8, file.doc, '\n');
        var line_number: usize = 0;
        while (lines.next()) |line| {
            line_number += 1;
            var spans = std.mem.splitScalar(u8, line, '`');
            var code = false;
            while (spans.next()) |span| : (code = !code) {
                if (code and !try codeSpanParses(file.path, line_number, span)) failed = true;
            }
        }
    }
    try std.testing.expect(!failed);
    try std.testing.expect(lookup_count > 0);
}

test "skills/bbr/VERBS.md recipes repeat the PullRequest Comment loop block of skills/bbr/SKILL.md" {
    const skill = @embedFile("bbr_skill_md");
    const block = commentLoopBlock(skill) orelse {
        std.debug.print("skills/bbr/SKILL.md needs a `## PullRequest Comment loop` section with one ```sh block\n", .{});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.indexOf(u8, block, "bbr api ") != null);
    if (std.mem.indexOf(u8, @embedFile("bbr_verbs_md"), block) != null) return;
    std.debug.print("skills/bbr/VERBS.md must repeat the command block of the PullRequest Comment loop in skills/bbr/SKILL.md line for line, comments included\n", .{});
    return error.TestUnexpectedResult;
}

fn commentLoopBlock(skill: []const u8) ?[]const u8 {
    const section = std.mem.indexOf(u8, skill, "\n## PullRequest Comment loop\n") orelse return null;
    const section_end = std.mem.indexOfPos(u8, skill, section + 1, "\n## ") orelse skill.len;
    const text = skill[section..section_end];
    if (std.mem.count(u8, text, "\n```sh\n") != 1) return null;
    const start = std.mem.indexOf(u8, text, "\n```sh\n").? + "\n```sh\n".len;
    const end = std.mem.indexOfPos(u8, text, start, "```\n") orelse return null;
    return text[start..end];
}

test "copied commands remove shell quote delimiters before option parsing" {
    for ([_][]const u8{
        "list-comments --repository='sample' --pull-request-id=\"42\" --no-head",
        "update-pull-request --repository sample --pull-request-id '42' \\\n --draft \"false\"",
    }) |text| {
        const command: DocCommand = .{ .path = "quoted command", .line = 1, .text = text };
        try std.testing.expect(try command.check());
    }
}

test "create-comment with a missing body file sends no HTTP" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var output: TestOutput = .{};
    var fake: bbr.http.FakeHttpClient = .{};
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    try std.testing.expectError(error.FileNotFound, comments.runCreate(
        output.init(&env, &arena),
        bb,
        test_lookup.lookup(),
        &.{ "--repository", "REPO", "--pull-request-id", "42", "--parent-id", "7", "--body-file", "reply.md" },
        false,
    ));
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
}

fn bbrApiCommandsParse(path: []const u8, text: []const u8, lookup_count: *usize) !bool {
    var ok = true;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "bbr api")) |start| {
        pos = start + "bbr api".len;
        const command: DocCommand = .{
            .path = path,
            .line = std.mem.count(u8, text[0..start], "\n") + 1,
            .text = text[pos..],
            .lookup_count = lookup_count,
        };
        if (!try command.check()) ok = false;
    }
    return ok;
}

fn codeSpanParses(path: []const u8, line_number: usize, span: []const u8) !bool {
    if (std.mem.indexOf(u8, span, "bbr api") != null) return true;
    var tokens: DocTokens = .{ .text = span };
    const first = tokens.next() orelse return true;
    var args = tokens;
    if ((findVerb(first) != null and args.next() != null) or (docVerbName(first) and hasDocFlag(tokens))) {
        const command: DocCommand = .{ .path = path, .line = line_number, .text = span };
        return command.check();
    }
    tokens = .{ .text = span };
    var ok = true;
    while (tokens.next()) |t| {
        if (!std.mem.startsWith(u8, t, "--")) continue;
        const name = flagName(t);
        if (contains(&global_flags, name) or takesValue(name) or contains(flag_sets.switches, name)) continue;
        std.debug.print("{s}:{d}: `{s}` names --{s}, which no row of `verbs` in src/api/cli.zig lists\n", .{ path, line_number, span, name });
        ok = false;
    }
    return ok;
}

fn docVerbName(word: []const u8) bool {
    if (word.len == 0) return false;
    for (word) |c| if (!(std.ascii.isLower(c) or c == '-')) return false;
    return word[0] != '-';
}

fn hasDocFlag(start: DocTokens) bool {
    var tokens = start;
    while (tokens.next()) |word| if (std.mem.startsWith(u8, word, "--")) return true;
    return false;
}

const DocCommand = struct {
    path: []const u8,
    line: usize,
    text: []const u8,
    lookup_count: ?*usize = null,

    fn check(self: DocCommand) !bool {
        const a = std.testing.allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var words: std.ArrayList([]const u8) = .empty;
        var tokens: DocTokens = .{ .text = self.text };
        while (tokens.next()) |raw| {
            var word: std.ArrayList(u8) = .empty;
            var quote: ?u8 = null;
            for (raw) |c| {
                if (quote) |q| {
                    if (c == q) {
                        quote = null;
                        continue;
                    }
                } else if (c == '\'' or c == '"') {
                    quote = c;
                    continue;
                }
                try word.append(scratch, c);
            }
            try words.append(scratch, word.items);
        }
        const command: DocCommand = .{ .path = self.path, .line = self.line, .text = self.text[0..tokens.pos] };
        const parsed = parseGlobal(scratch, words.items) catch |err| {
            return command.reject(if (diagnosticVerb(words.items)) |row| row.name else "VERB", err);
        };
        const name = parsed.verb orelse {
            if (parsed.rest.len != 0 and !parsed.help_only) return command.reject("VERB", error.UnknownFlag);
            return true;
        };
        if (name.len == 0 or !std.ascii.isLower(name[0])) return true;
        const row = findVerb(name) orelse {
            if (std.mem.indexOfScalar(u8, name, '-') == null and !hasDocFlag(.{ .text = command.text })) return true;
            return command.reject(name, error.UnknownVerb);
        };
        if (parsed.help_only) return true;
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var output: TestOutput = .{};
        var fake: bbr.http.FakeHttpClient = .{ .status = 403, .max_calls = 1 };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = parsed.workspace orelse "demo" });
        var test_lookup: TestLookup = .{
            .git = .{
                .branch = "feature/example",
                .remote_result = .{ .workspace = parsed.workspace orelse "demo", .repo_slug = "sample" },
            },
        };
        defer test_lookup.deinit();
        row.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), parsed.rest, parsed.json) catch |err| {
            if (isOptionError(err)) return command.reject(name, err);
        };
        if (test_lookup.context.branch != null) {
            if (self.lookup_count) |count| count.* += 1;
        }
        return true;
    }

    fn reject(self: DocCommand, name: []const u8, err: anyerror) bool {
        std.debug.print("{s}:{d}: `bbr api{s}{s}` fails CLI parsing ({s}); see `bbr api {s} --help`\n", .{
            self.path, self.line, if (std.mem.startsWith(u8, self.text, " ")) @as([]const u8, "") else " ", self.text, @errorName(err), name,
        });
        return false;
    }
};

fn flagName(token: []const u8) []const u8 {
    const name = token["--".len..];
    return name[0 .. std.mem.indexOfScalar(u8, name, '=') orelse name.len];
}

/// Shell words of one doc command. Quoted text stays inside its word, and a
/// backslash before a line break joins the lines. The words end at a line
/// break, a backtick, a pipe, a list operator, a redirection, a closing
/// parenthesis, or a comment.
const DocTokens = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *DocTokens) ?[]const u8 {
        while (self.pos < self.text.len) : (self.pos += 1) {
            if (std.mem.startsWith(u8, self.text[self.pos..], "\\\n")) {
                self.pos += 1;
            } else if (self.text[self.pos] != ' ' and self.text[self.pos] != '\t') break;
        }
        if (self.pos == self.text.len) return null;
        switch (self.text[self.pos]) {
            '\n', '`', '|', ';', '&', '<', '>', ')', '#' => return null,
            else => {},
        }
        const start = self.pos;
        var quote: ?u8 = null;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const c = self.text[self.pos];
            if (c == '\n') break;
            if (quote) |q| {
                if (c == q) quote = null;
            } else switch (c) {
                '\'', '"' => quote = c,
                ' ', '\t', '`', ')', ';', '|' => break,
                else => {},
            }
        }
        const word = self.text[start..self.pos];
        if (std.mem.indexOf(u8, word, ">&") != null) return null;
        return word;
    }
};

fn bulletVerb(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "- `")) return null;
    const rest = line["- `".len..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '`') orelse return null];
}

test "CLI workspace override works without an environment workspace" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("BITBUCKET_USERNAME", "test-user");
    try env.put("BITBUCKET_TOKEN", "test-token");
    const parsed = try parseGlobal(a, &.{ "list-pull-requests", "--workspace", "flag-workspace" });
    defer a.free(parsed.rest);
    var cred = try cliCredential(a, std.testing.io, &env, parsed.workspace, null);
    defer cred.deinit(a);
    try std.testing.expectEqualStrings("flag-workspace", cred.workspace);
    try std.testing.expectEqualStrings("test-user", cred.username);
    try std.testing.expectEqualStrings("test-token", cred.token);
    try env.put("BITBUCKET_WORKSPACE", "env-workspace");
    var override = try cliCredential(a, std.testing.io, &env, parsed.workspace, null);
    defer override.deinit(a);
    try std.testing.expectEqualStrings("flag-workspace", override.workspace);
    var from_env = try cliCredential(a, std.testing.io, &env, null, null);
    defer from_env.deinit(a);
    try std.testing.expectEqualStrings("env-workspace", from_env.workspace);
    try std.testing.expectEqualStrings("env-workspace", env.get("BITBUCKET_WORKSPACE").?);
}

test "CLI credentials require username token and a workspace" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.MissingUsername, cliCredential(std.testing.allocator, std.testing.io, &env, "flag-workspace", null));
    try env.put("BITBUCKET_USERNAME", "test-user");
    try std.testing.expectError(error.MissingToken, cliCredential(std.testing.allocator, std.testing.io, &env, "flag-workspace", null));
    try env.put("BITBUCKET_TOKEN", "test-token");
    try std.testing.expectError(error.MissingWorkspace, cliCredential(std.testing.allocator, std.testing.io, &env, null, null));
}

test "API credentials use saved Profiles and per-field overrides" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(base);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", base);
    const path = try bbr.bitbucket.auth.save(a, std.testing.io, &env, "personal", &.{
        .{ .name = "personal", .username = "personal-user", .token = "personal-token", .workspace = "personal-workspace" },
        .{ .name = "work", .username = "work-user", .token = "work-token", .workspace = "" },
    });
    defer a.free(path);

    var active = try cliCredential(a, std.testing.io, &env, null, null);
    defer active.deinit(a);
    try std.testing.expectEqualStrings("personal-user", active.username);
    try std.testing.expectEqualStrings("personal-token", active.token);
    try std.testing.expectEqualStrings("personal-workspace", active.workspace);

    try env.put("BBR_PROFILE", "work");
    try std.testing.expectError(error.MissingWorkspace, cliCredential(a, std.testing.io, &env, null, null));
    var work = try cliCredential(a, std.testing.io, &env, "flag-workspace", null);
    defer work.deinit(a);
    try std.testing.expectEqualStrings("work-user", work.username);
    try std.testing.expectEqualStrings("work-token", work.token);
    try std.testing.expectEqualStrings("flag-workspace", work.workspace);
    try std.testing.expect(env.get("BITBUCKET_WORKSPACE") == null);

    try env.put("BITBUCKET_USERNAME", "override-user");
    try env.put("BITBUCKET_TOKEN", "");
    try env.put("BITBUCKET_WORKSPACE", "env-workspace");
    var override = try cliCredential(a, std.testing.io, &env, "flag-workspace", "personal");
    defer override.deinit(a);
    try std.testing.expectEqualStrings("personal", override.profile);
    try std.testing.expectEqualStrings("override-user", override.username);
    try std.testing.expectEqualStrings("personal-token", override.token);
    try std.testing.expectEqualStrings("flag-workspace", override.workspace);
    try std.testing.expectEqualStrings("env-workspace", env.get("BITBUCKET_WORKSPACE").?);
}

test "global and every verb help write examples to stdout without credentials" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var output: TestOutput = .{};
    var global: arg.Cursor = .{ .args = &.{"--help"} };
    try run(output.init(&env, &arena), a, &global, null, .{});
    try std.testing.expectEqualStrings(help, output.stdoutBytes());
    try std.testing.expectEqual(@as(usize, 0), output.stderr_len);
    for (verbs) |verb| {
        output = .{};
        var args: arg.Cursor = .{ .args = &.{ verb.name, "--help" } };
        try run(output.init(&env, &arena), a, &args, null, .{});
        try std.testing.expect(std.mem.startsWith(u8, output.stdoutBytes(), verb.help));
        try std.testing.expect(std.mem.indexOf(u8, output.stdoutBytes(), verb.example) != null);
        try std.testing.expectEqual(@as(usize, 0), output.stderr_len);
    }
}

test "diagnostic verb lookup skips sensitive values and does not guess unknown flag values" {
    try std.testing.expectEqualStrings("get-pull-request", diagnosticVerb(&.{ "--workspace", "private-workspace", "get-pull-request", "--body" }).?.name);
    try std.testing.expect(diagnosticVerb(&.{ "--body", "get-pull-request", "--workspace" }) == null);
    try std.testing.expect(diagnosticVerb(&.{ "--unknown", "get-pull-request", "--workspace" }) == null);
    try std.testing.expect(diagnosticVerb(&.{ "--workspace=whoami", "--body" }) == null);
    try std.testing.expect(diagnosticVerb(&.{ "private-value", "get-pull-request" }) == null);
    for ([_][]const u8{ "--help", "-h" }) |value| {
        try std.testing.expectEqualStrings("create-comment", diagnosticVerb(&.{ "--body", value, "create-comment", "--workspace" }).?.name);
        try std.testing.expect(diagnosticVerb(&.{ "--body", value, "--repository", "create-comment" }) == null);
        try std.testing.expectEqualStrings("create-comment", diagnosticVerb(&.{ value, "create-comment" }).?.name);
    }
}

test "global parse errors use stderr and name only a safely supplied verb" {
    const cases = [_]struct { args: []const []const u8, prefix: []const u8, hidden: []const u8 }{
        .{ .args = &.{ "--json", "create-comment", "--body", "private-body", "--workspace" }, .prefix = "bbr api create-comment: bad options (MissingValue)\n", .hidden = "private-body" },
        .{ .args = &.{ "--body", "get-pull-request", "--workspace" }, .prefix = "bbr api: bad options (MissingValue)\n", .hidden = "bbr api get-pull-request:" },
        .{ .args = &.{ "--unknown", "get-pull-request", "--workspace" }, .prefix = "bbr api: bad options (MissingValue)\n", .hidden = "bbr api get-pull-request:" },
        .{ .args = &.{ "--workspace", "private-workspace", "get-pull-request", "--pull-request-id" }, .prefix = "bbr api get-pull-request: bad options (MissingValue)\n", .hidden = "private-workspace" },
        .{ .args = &.{"private-invalid-verb"}, .prefix = "bbr api: bad options (UnknownFlag)\n", .hidden = "private-invalid-verb" },
        .{ .args = &.{"--unknown=private-value"}, .prefix = "bbr api: bad options (UnknownFlag)\n", .hidden = "private-value" },
    };
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (cases) |case| {
        var output: TestOutput = .{};
        var args: arg.Cursor = .{ .args = case.args };
        try std.testing.expectError(error.Reported, run(output.init(&env, &arena), a, &args, null, .{}));
        try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
        try std.testing.expect(std.mem.startsWith(u8, output.stderrBytes(), case.prefix));
        try std.testing.expect(std.mem.indexOf(u8, output.stderrBytes(), case.hidden) == null);
    }
}

test "credential handler and proxy initialization errors stay on stderr with json" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var output: TestOutput = .{};
    var missing: arg.Cursor = .{ .args = &.{ "whoami", "--json" } };
    try std.testing.expectError(error.Reported, run(output.init(&env, &arena), a, &missing, null, .{}));
    try std.testing.expect(std.mem.startsWith(u8, output.stderrBytes(), "bbr api whoami: MissingCredential (MissingUsername)\nRun `bbr auth login`"));
    try std.testing.expectEqual(@as(usize, 0), output.stdout_len);

    try env.put("BITBUCKET_USERNAME", "private-username");
    try env.put("BITBUCKET_TOKEN", "private-token");
    try env.put("BITBUCKET_WORKSPACE", "private-workspace");
    output = .{};
    var invalid: arg.Cursor = .{ .args = &.{ "whoami", "--json", "--uuid=private-value" } };
    try std.testing.expectError(error.Reported, run(output.init(&env, &arena), a, &invalid, null, .{}));
    try std.testing.expect(std.mem.startsWith(u8, output.stderrBytes(), "bbr api whoami: bad options (UnknownFlag)\n"));
    try std.testing.expect(std.mem.indexOf(u8, output.stderrBytes(), "Example:\n  bbr api whoami --json\n") != null);
    try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
    try std.testing.expect(std.mem.indexOf(u8, output.stderrBytes(), "private-") == null);

    try env.put("https_proxy", "socks5://private-proxy.invalid");
    output = .{};
    var proxy: arg.Cursor = .{ .args = &.{ "whoami", "--json" } };
    try std.testing.expectError(error.Reported, run(output.init(&env, &arena), a, &proxy, null, .{}));
    try std.testing.expectEqualStrings("bbr api whoami: InvalidProxyConfiguration\n", output.stderrBytes());
    try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
}

test "diagnostics failed api stderr keeps the cause and write failure once across boundaries" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |argv_oom| {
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
        const handle = sink.handle(.api, .{});
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var output: TestOutput = .{ .stderr_fails = true };
        var args: arg.Cursor = .{ .args = &.{"private-invalid-verb"} };
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        const allocator = if (argv_oom) failing.allocator() else a;
        const failure = if (run(output.init(&env, &arena), allocator, &args, null, handle)) |_| error.TestUnexpectedResult else |err| err;
        try std.testing.expectEqual(error.Reported, failure);
        _ = handle.failure(.execute, .{ .zig = failure }, @src());
        try std.testing.expectEqual(@as(usize, 1), output.stderr_writes);
        try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
        _ = sink.setEnabled(false);
        var dir = try tmp.dir.openDir(std.testing.io, "bbr/diagnostics", .{ .iterate = true });
        defer dir.close(std.testing.io);
        var iterator = dir.iterate();
        const entry = (try iterator.next(std.testing.io)).?;
        const bytes = try dir.readFileAlloc(std.testing.io, entry.name, a, .limited(8192));
        defer a.free(bytes);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        _ = lines.next();
        try std.testing.expect(std.mem.endsWith(u8, lines.next().?, if (argv_oom) "error=OutOfMemory" else "error=UnknownFlag"));
        const write_failure = lines.next().?;
        try std.testing.expect(std.mem.indexOf(u8, write_failure, "phase=write ") != null);
        try std.testing.expect(std.mem.endsWith(u8, write_failure, "error=NoSpaceLeft"));
        try std.testing.expect(lines.next() == null);
    }
}

test "diagnostics the api boundary shows each failure and records it once" {
    const a = std.testing.allocator;
    const cases = [_]struct { args: []const []const u8, message: []const u8, cause: []const u8 }{
        .{ .args = &.{ "whoami", "--json" }, .message = "bbr api whoami: MissingCredential (MissingUsername)\n", .cause = "error=MissingUsername" },
        .{ .args = &.{"private-invalid-verb"}, .message = "bbr api: bad options (UnknownFlag)\n", .cause = "error=UnknownFlag" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(home);
        var sink_env = std.process.Environ.Map.init(a);
        defer sink_env.deinit();
        try sink_env.put("XDG_STATE_HOME", home);
        var sink = bbr.diagnostics.Sink.init(a, std.testing.io, &sink_env);
        defer sink.deinit();
        try std.testing.expect(sink.setEnabled(true) == .on);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var output: TestOutput = .{};
        var args: arg.Cursor = .{ .args = case.args };
        try std.testing.expectError(error.Reported, run(output.init(&env, &arena), a, &args, null, sink.handle(.api, .{})));
        try std.testing.expect(std.mem.startsWith(u8, output.stderrBytes(), case.message));
        _ = sink.setEnabled(false);
        var dir = try tmp.dir.openDir(std.testing.io, "bbr/diagnostics", .{ .iterate = true });
        defer dir.close(std.testing.io);
        var iterator = dir.iterate();
        const entry = (try iterator.next(std.testing.io)).?;
        const bytes = try dir.readFileAlloc(std.testing.io, entry.name, a, .limited(8192));
        defer a.free(bytes);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        _ = lines.next();
        const only = lines.next().?;
        try std.testing.expect(lines.next() == null);
        try std.testing.expect(std.mem.indexOf(u8, only, "operation=api ") != null);
        try std.testing.expect(std.mem.endsWith(u8, only, case.cause));
    }
}

/// Runs `whoami` against `fake` and returns the one record that the api boundary writes.
fn leafEvidenceRecord(a: std.mem.Allocator, fake: *bbr.http.FakeHttpClient, message: []const u8) ![]u8 {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(home);
    var sink_env = std.process.Environ.Map.init(a);
    defer sink_env.deinit();
    try sink_env.put("XDG_STATE_HOME", home);
    var sink = bbr.diagnostics.Sink.init(a, std.testing.io, &sink_env);
    defer sink.deinit();
    try std.testing.expect(sink.setEnabled(true) == .on);
    var leaf: ?bbr.diagnostic.Leaf = null;
    const diagnostic = sink.handle(.api, .{}).withLeaf(&leaf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var output: TestOutput = .{};
    const init = output.init(&env, &arena);
    var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
    defer detail.deinit();
    var bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "user", .token = "token", .workspace = "workspace" });
    bb.diagnostic = diagnostic;
    bb.error_detail = &detail;
    const verb = findVerb("whoami").?;
    const err = if (verb.dispatch(init, bb, test_lookup.lookup(), &.{}, true)) |_| return error.TestUnexpectedResult else |err| err;
    try std.testing.expectEqual(error.Reported, reportFailure(init, verb, err, &detail, null, diagnostic));
    try std.testing.expectEqualStrings(message, output.stderrBytes());
    _ = sink.setEnabled(false);
    var dir = try tmp.dir.openDir(std.testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(std.testing.io)).?;
    const bytes = try dir.readFileAlloc(std.testing.io, entry.name, a, .limited(8192));
    defer a.free(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    _ = lines.next();
    const only = lines.next().?;
    try std.testing.expect(lines.next() == null);
    return a.dupe(u8, only);
}

test "diagnostics the api boundary record holds the leaf evidence of a Bitbucket failure" {
    const a = std.testing.allocator;
    const cases = [_]struct { fake: bbr.http.FakeHttpClient, message: []const u8, phase: []const u8, cause: []const u8 }{
        .{ .fake = .{ .status = 503, .body = "{}" }, .message = "bbr api whoami: Bitbucket rejected request (ServerError)\n", .phase = "rejection", .cause = "cause=http status=503 classification=server" },
        .{ .fake = .{ .status = 418, .body = "{}" }, .message = "bbr api whoami: Bitbucket rejected request (UnexpectedStatus)\n", .phase = "rejection", .cause = "cause=http status=418 classification=other" },
        .{ .fake = .{ .body = "{" }, .message = "bbr api whoami: MalformedResponse\n", .phase = "decode", .cause = "cause=zig error=UnexpectedEndOfInput" },
        .{ .fake = .{ .body = "{\"uuid\":7}" }, .message = "bbr api whoami: MalformedResponse\n", .phase = "decode", .cause = "cause=zig error=UnexpectedToken" },
    };
    for (cases) |case| {
        var fake = case.fake;
        const record = try leafEvidenceRecord(a, &fake, case.message);
        defer a.free(record);
        const prefix = try std.fmt.allocPrint(a, "operation=api phase={s} source=api/cli.zig:", .{case.phase});
        defer a.free(prefix);
        try std.testing.expect(std.mem.indexOf(u8, record, prefix) != null);
        try std.testing.expect(std.mem.endsWith(u8, record, case.cause));
        if (std.mem.eql(u8, case.phase, "decode")) {
            try std.testing.expect(std.mem.indexOf(u8, record, " boundary_error=MalformedResponse ") != null);
        }
    }
}

test "error writer formats option help and runtime errors without user values" {
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeError(&writer, findVerb("get-pull-request"), error.InvalidNumber, null, null);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "bbr api get-pull-request: bad options (InvalidNumber)\nusage: bbr api get-pull-request"));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), findVerb("get-pull-request").?.example) != null);
    writer = std.Io.Writer.fixed(&buffer);
    try writeError(&writer, findVerb("set-verdict"), error.Forbidden, null, null);
    try std.testing.expectEqualStrings("bbr api set-verdict: Forbidden\n", writer.buffered());
}

test "AdjacentPullRequest errors name the branch or Workspace and show explicit selection flags" {
    const a = std.testing.allocator;
    var context: adjacent.Context = .{ .allocator = a };
    defer context.deinit();
    context.branch = try a.dupe(u8, "feature/example");
    context.found_workspace = try a.dupe(u8, "remote-team");
    context.selected_workspace = try a.dupe(u8, "selected-team");
    const cases = [_]struct { err: anyerror, message: []const u8 }{
        .{
            .err = error.NoAdjacentPullRequest,
            .message = "bbr api list-comments: No open PullRequest matches the Branch 'feature/example'. Use --repository and --pull-request-id to select a PullRequest.\n",
        },
        .{
            .err = error.SeveralAdjacentPullRequests,
            .message = "bbr api list-comments: Several open PullRequests match the Branch 'feature/example'. Use --repository and --pull-request-id to select a PullRequest.\n",
        },
        .{
            .err = error.DetachedHead,
            .message = "bbr api list-comments: HEAD is detached. Use --repository and --pull-request-id to select a PullRequest.\n",
        },
        .{
            .err = error.NotAGitRepo,
            .message = "bbr api list-comments: NotAGitRepo. bbr cannot read the current Branch. Use --repository and --pull-request-id to select a PullRequest.\n",
        },
        .{
            .err = error.NoRemote,
            .message = "bbr api list-comments: NoRemote. No Bitbucket Remote names the Repository. Use --repository and --pull-request-id to select a PullRequest.\n",
        },
        .{
            .err = error.WorkspaceMismatch,
            .message = "bbr api list-comments: Remote Workspace 'remote-team' differs from selected Workspace 'selected-team'. Use --workspace to select the Remote Workspace, or use --repository and --pull-request-id.\n",
        },
    };
    for (cases) |case| {
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try writeError(&writer, findVerb("list-comments"), case.err, null, &context);
        try std.testing.expectEqualStrings(case.message, writer.buffered());
    }
    try context.setWorkspaceMismatch(.saved_snapshot, "saved-team", "selected-team");
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeError(&writer, findVerb("get-pull-request-snapshot"), error.WorkspaceMismatch, null, &context);
    try std.testing.expectEqualStrings(
        "bbr api get-pull-request-snapshot: Saved snapshot Workspace 'saved-team' differs from selected Workspace 'selected-team'. Use --workspace to select the saved snapshot Workspace, or name another --since file.\n",
        writer.buffered(),
    );
}

test "terminal text: Bitbucket rejection messages survive response cleanup and stay on stderr" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
    defer detail.deinit();
    const cases = [_]struct { status: u16 = 400, body: []const u8, err: anyerror = error.BadRequest, expected: []const u8, username: []const u8 = "test-user", token: []const u8 = "test-token" }{
        .{
            .body = "{\"type\":\"error\",\"error\":{\"message\":\"Field \\\".resolution\\\" does not support filtering\",\"detail\":\"unused\"}}",
            .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): Field \".resolution\" does not support filtering\n",
        },
        .{
            .status = 403,
            .body = "{\"error\":{\"message\":\"Repository access denied\"}}",
            .err = error.Forbidden,
            .expected = "bbr api list-comments: Bitbucket rejected request (Forbidden): Repository access denied\n",
        },
        .{
            .status = 403,
            .body = "{\"error\":{\"message\":\"Missing privileges\",\"detail\":{\"required\":[\"read:pullrequest:bitbucket\"],\"granted\":[]}}}",
            .err = error.Forbidden,
            .expected = "bbr api list-comments: Bitbucket rejected request (Forbidden): Missing privileges Missing token scopes: read:pullrequest:bitbucket\n",
        },
        .{
            .body = "{\"error\":{\"message\":\"Unsupported\\nfilter\\u001b\"}}",
            .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): Unsupported filter\n",
        },
        .{ .body = "not JSON", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest)\n" },
        .{ .body = "{}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest)\n" },
        .{ .body = "{\"error\":{\"message\":null}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest)\n" },
        .{ .body = "{\"error\":{\"message\":42}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest)\n" },
        .{ .body = "{\"error\":{\"message\":\"\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest)\n" },
        .{ .body = "{\"error\":{\"message\":\"test-token\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"te\\u001b[2Jst-token\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"\\u001btest-token\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"\\u001b[2J\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest)\n" },
        .{ .body = "{\"error\":{\"message\":\"bad \\u001b[test-token\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): bad [[redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"bad \\u009btest-token\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): bad [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"bad \\u001b[dTp0\"}}", .username = "u", .token = "t", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): bad [[redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"a\\u001b]x test-token\\u0007b\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): ab\n" },
        .{ .body = "{\"error\":{\"message\":\"a\\u001b]x test-token\\u001b\\\\b\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): ab\n" },
        .{ .body = "{\"error\":{\"message\":\"a\\u001b]x test-token\\u009cb\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): ab\n" },
        .{ .body = "{\"error\":{\"message\":\"a\\u001bPx test-token\\u001b\\\\b\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): ab\n" },
        .{ .body = "{\"error\":{\"message\":\"a\\u009dx test-token\\u0007b\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): ab\n" },
        .{ .body = "{\"error\":{\"message\":\"a\\u009bx test-token\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): a [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"te\\u001b]x\\u0007st-token te\\u001bPx\\u001b\\\\st-token te\\u0090x\\u009cst-token\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): [redacted] [redacted] [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"test\\u001b]dTp0ZXN0LXRva2Vu\\u0007-token\"}}", .username = "u", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"a\\udb80\\udc00b\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): ab\n" },
        .{ .body = "{\"error\":{\"message\":\"x ababab y\"}}", .token = "abab", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): x [redacted] y\n" },
        .{ .body = "{\"error\":{\"message\":\"red\"}}", .token = "red", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"x a\\r\\nb y\"}}", .token = "a b", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): x [redacted] y\n" },
        .{ .body = "{\"error\":{\"message\":\"Unsupported\\n\\n\\nfilter\\n\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): Unsupported filter\n" },
        .{ .body = "{\"error\":{\"message\":\"Basic dTp0\"}}", .username = "u", .token = "t", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): Basic [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"dTp0\"}}", .username = "u", .token = "t", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): [redacted]\n" },
        .{ .body = "{\"error\":{\"message\":\"Invalid test-token, test-token. Retry.\"}}", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): Invalid [redacted], [redacted]. Retry.\n" },
        .{ .body = "{\"error\":{\"message\":\"Bad Basic dTp0, dTp0, raw t.\"}}", .username = "u", .token = "t", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): Bad Basic [redacted], [redacted], raw [redacted].\n" },
        .{ .body = "{\"error\":{\"message\":\"Basic dTpk\"}}", .username = "u", .token = "d", .expected = "bbr api list-comments: Bitbucket rejected request (BadRequest): Basic [redacted]\n" },
    };
    for (cases) |case| {
        var output: TestOutput = .{};
        var fake: bbr.http.FakeHttpClient = .{ .status = case.status, .body = case.body };
        var bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = case.username, .token = case.token, .workspace = "demo" });
        bb.error_detail = &detail;
        const init = output.init(&env, &arena);
        try std.testing.expectError(case.err, comments.runList(init, bb, test_lookup.lookup(), &.{ "--repository=sample", "--pull-request-id=42", "--query=resolution=null", "--no-head" }, true));
        try std.testing.expectEqual(error.Reported, reportFailure(init, findVerb("list-comments"), case.err, &detail, null, .{}));
        try std.testing.expectEqualStrings(case.expected, output.stderrBytes());
        try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
    }
}

test "scope rejections name only missing token scopes on stderr" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const message = "Your credentials lack one or more required privilege scopes.";
    const scope = "write:repository:bitbucket";
    const prefix = "bbr api create-branch: Bitbucket rejected request (Forbidden): ";
    const envelope = "{\"type\":\"error\",\"error\":{\"message\":\"" ++ message ++ "\",\"detail\":";
    const scope_prefix = "a" ** 127;
    const edge_scopes = scope_prefix ++ "1\",\"" ++ scope_prefix ++ "2\",\"" ++ scope_prefix ++ "3\",\"" ++
        scope_prefix ++ "4\",\"" ++ scope_prefix ++ "5\",\"" ++ scope_prefix ++ "6\",\"" ++ scope_prefix ++ "7\",\"";
    const edge_list = scope_prefix ++ "1, " ++ scope_prefix ++ "2, " ++ scope_prefix ++ "3, " ++
        scope_prefix ++ "4, " ++ scope_prefix ++ "5, " ++ scope_prefix ++ "6, " ++ scope_prefix ++ "7, ";
    comptime std.debug.assert((edge_list ++ "b" ** 114).len == 1024);
    for ([_]struct { body: []const u8, expected: []const u8 }{
        .{
            .body = envelope ++ "{\"required\":[\"" ++ scope ++ "\",\"read:user:bitbucket\",\"" ++ scope ++ "\",\"read:user:bitbucket\"],\"granted\":[]}}}",
            .expected = prefix ++ message ++ " Missing token scopes: " ++ scope ++ ", read:user:bitbucket\n",
        },
        .{
            .body = envelope ++ "{\"required\":[\"read:user:bitbucket\",\"" ++ scope ++ "\",\"read:user:bitbucket\",\"" ++ scope ++ "\"],\"granted\":[\"read:user:bitbucket\"]}}}",
            .expected = prefix ++ message ++ " Missing token scopes: " ++ scope ++ "\n",
        },
        .{
            .body = envelope ++ "{\"required\":[\"write:repository:bitbucket\",\"read:repository:bitbucket\"],\"granted\":[\"read:wiki:bitbucket\",\"read:repository:bitbucket\",\"write:pullrequest:bitbucket\"]}}}",
            .expected = prefix ++ message ++ " Missing token scopes: " ++ scope ++ "\n",
        },
        .{ .body = envelope ++ "\"other detail\"}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "null}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":42,\"granted\":[]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"" ++ scope ++ "\"],\"granted\":null}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[42],\"granted\":[]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"" ++ scope ++ "\"],\"granted\":[42]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"" ++ scope ++ "\"],\"granted\":[\"" ++ scope ++ "\"]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[],\"granted\":[]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"test-token\"],\"granted\":[]}}}", .expected = prefix ++ message ++ " Missing token scopes: [redacted]\n" },
        .{ .body = "{\"type\":\"error\",\"error\":{\"message\":\"Denied\\u001b[\",\"detail\":{\"required\":[\"" ++ scope ++ "\"],\"granted\":[]}}}", .expected = prefix ++ "Denied[ Missing token scopes: " ++ scope ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"write\\nsecret\"],\"granted\":[]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"" ++ "a" ** 1025 ++ "\"],\"granted\":[]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[" ++ "\"scope\"," ** 64 ++ "\"scope\"],\"granted\":[]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"" ++ scope ++ "\"],\"granted\":[" ++ "\"scope\"," ** 256 ++ "\"scope\"]}}}", .expected = prefix ++ message ++ "\n" },
        .{
            .body = envelope ++ "{\"required\":[\"" ++
                scope_prefix ++ "1\",\"" ++ scope_prefix ++ "2\",\"" ++ scope_prefix ++ "3\",\"" ++
                scope_prefix ++ "4\",\"" ++ scope_prefix ++ "5\",\"" ++ scope_prefix ++ "6\",\"" ++
                scope_prefix ++ "7\",\"" ++ scope_prefix ++ "8\",\"" ++ scope_prefix ++ "9\"],\"granted\":[]}}}",
            .expected = prefix ++ message ++ "\n",
        },
        .{ .body = envelope ++ "{\"required\":[\"" ++ edge_scopes ++ "b" ** 114 ++ "\"],\"granted\":[]}}}", .expected = prefix ++ message ++ " Missing token scopes: " ++ edge_list ++ "b" ** 114 ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"" ++ edge_scopes ++ "b" ** 115 ++ "\"],\"granted\":[]}}}", .expected = prefix ++ message ++ "\n" },
        .{ .body = envelope ++ "{\"required\":[\"read:user:bitbucket\",\"" ++ scope ++ "\"],\"granted\":[]}}}", .expected = prefix ++ message ++ " Missing token scopes: read:user:bitbucket, " ++ scope ++ "\n" },
        .{ .body = "{\"error\":{\"detail\":{\"required\":[\"" ++ scope ++ "\"],\"granted\":[]}}}", .expected = prefix ++ "Missing token scopes: " ++ scope ++ "\n" },
    }) |case| {
        for ([_]bool{ false, true }) |json| {
            var output: TestOutput = .{};
            var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
            defer detail.deinit();
            var fake: bbr.http.FakeHttpClient = .{ .status = 403, .body = case.body };
            var bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "test-user", .token = "test-token", .workspace = "demo" });
            bb.error_detail = &detail;
            const init = output.init(&env, &arena);
            try std.testing.expectError(error.Forbidden, branches.runCreate(init, bb, &.{ "--repository=sample", "--name=probe", "--target=main" }, json));
            try std.testing.expectEqual(error.Reported, reportFailure(init, findVerb("create-branch"), error.Forbidden, &detail, null, .{}));
            try std.testing.expectEqualStrings(case.expected, output.stderrBytes());
            try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
            try std.testing.expectEqual(@as(usize, 1), fake.call_count);
        }
    }
}

test "failed verdict changes produce no stdout success result" {
    const pr =
        \\{"id":42,"title":"Review","state":"OPEN","author":{"display_name":"Ada","uuid":"{author}"},
        \\ "source":{"branch":{"name":"feature"},"commit":{"hash":"abc123"}},
        \\ "destination":{"branch":{"name":"main"},"commit":{"hash":"def456"}},"participants":[]}
    ;
    const cases = [_]struct { account: []const u8, expected_commit: []const u8, err: anyerror }{
        .{ .account = "{\"uuid\":\"{account}\"}", .expected_commit = "old", .err = error.ReviewerVerdictChangeFailed },
        .{ .account = "{\"uuid\":\"{author}\"}", .expected_commit = "abc123", .err = error.PullRequestAuthorCannotSetReviewerVerdict },
    };
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (cases) |case| {
        const responses = [_]bbr.http.Canned{ .{ .body = case.account }, .{ .body = pr } };
        for ([_]bool{ false, true }) |json| {
            var output: TestOutput = .{};
            var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
            const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "test-user", .token = "test-token", .workspace = "demo" });
            const args = &.{ "--repository=sample", "--pull-request-id=42", "--verdict=approved", "--expected-source-commit", case.expected_commit };
            try std.testing.expectError(case.err, pullrequests.runSetVerdict(output.init(&env, &arena), bb, args, json));
            if (std.mem.eql(u8, case.account, "{\"uuid\":\"{author}\"}")) {
                var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
                defer detail.deinit();
                try std.testing.expectEqual(error.Reported, reportFailure(output.init(&env, &arena), findVerb("set-verdict"), case.err, &detail, null, .{}));
                try std.testing.expect(std.mem.indexOf(u8, output.stderrBytes(), "You are the Author of this PullRequest. bbr does not set a Reviewer Verdict on it.") != null);
            }
            try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
            try std.testing.expectEqual(@as(usize, 2), fake.call_count);
            try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(0).?);
            try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(1).?);
        }
    }
}

test "unresolved verdict changes keep the domain error and the relevant API message" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const pr =
        "{\"id\":42,\"title\":\"Review\",\"state\":\"OPEN\",\"author\":{\"display_name\":\"Ada\",\"uuid\":\"{author}\"}," ++
        "\"source\":{\"branch\":{\"name\":\"feature\"},\"commit\":{\"hash\":\"abc123\"}}," ++
        "\"destination\":{\"branch\":{\"name\":\"main\"},\"commit\":{\"hash\":\"def456\"}},\"participants\":[]}";
    const limited: bbr.http.Canned = .{ .status = 429, .body = "{\"error\":{\"message\":\"Slow down\"}}" };
    const forbidden: bbr.http.Canned = .{ .status = 403, .body = "{\"error\":{\"message\":\"Read denied\"}}" };
    for ([_]struct { mutation: bbr.http.Canned, after: bbr.http.Canned, expected: []const u8 }{
        .{ .mutation = limited, .after = .{ .body = pr }, .expected = "bbr api set-verdict: ReviewerVerdictChangeFailed: Bitbucket rejected request (RateLimited): Slow down\n" },
        .{ .mutation = limited, .after = forbidden, .expected = "bbr api set-verdict: ReviewerVerdictChangeFailed: Bitbucket rejected request (Forbidden): Read denied\n" },
        .{ .mutation = .{}, .after = forbidden, .expected = "bbr api set-verdict: ReviewerVerdictChangeFailed: Bitbucket rejected request (Forbidden): Read denied\n" },
    }) |case| {
        for ([_]bool{ false, true }) |json| {
            const responses = [_]bbr.http.Canned{ .{ .body = "{\"uuid\":\"{account}\"}" }, .{ .body = pr }, case.mutation, case.after };
            var output: TestOutput = .{};
            var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
            var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
            defer detail.deinit();
            var bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "test-user", .token = "test-token", .workspace = "demo" });
            bb.error_detail = &detail;
            const init = output.init(&env, &arena);
            try std.testing.expectError(error.Reported, pullrequests.runSetVerdict(init, bb, &.{ "--repository=sample", "--pull-request-id=42", "--verdict=approved", "--expected-source-commit=abc123" }, json));
            try std.testing.expectEqualStrings(case.expected, output.stderrBytes());
            try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
            try std.testing.expectEqual(@as(usize, 4), fake.call_count);
        }
    }
}

test "diagnostics a refused set-verdict shows its message and has one record" {
    const a = std.testing.allocator;
    const pr =
        "{\"id\":42,\"title\":\"Review\",\"state\":\"OPEN\",\"author\":{\"display_name\":\"Ada\",\"uuid\":\"{author}\"}," ++
        "\"source\":{\"branch\":{\"name\":\"feature\"},\"commit\":{\"hash\":\"abc123\"}}," ++
        "\"destination\":{\"branch\":{\"name\":\"main\"},\"commit\":{\"hash\":\"def456\"}},\"participants\":[]}";
    const account: bbr.http.Canned = .{ .body = "{\"uuid\":\"{account}\"}" };
    const cases = [_]struct { responses: []const bbr.http.Canned, expected_commit: []const u8 = "abc123", message: []const u8, phase: []const u8 = "", cause: []const u8 }{
        .{
            .responses = &.{ .{ .body = "{\"uuid\":\"{author}\"}" }, .{ .body = pr } },
            .message = "bbr api set-verdict: You are the Author of this PullRequest. bbr does not set a Reviewer Verdict on it.\n",
            .phase = "phase=validate",
            .cause = "error=PullRequestAuthorCannotSetReviewerVerdict",
        },
        .{
            .responses = &.{ account, .{ .body = pr }, .{ .send_error = error.ConnectionResetByPeer }, .{ .body = pr } },
            .message = "bbr api set-verdict: ReviewerVerdictChangeFailed: ConnectionResetByPeer\n",
            .cause = "error=ConnectionResetByPeer",
        },
        .{
            .responses = &.{ account, .{ .body = pr } },
            .expected_commit = "old",
            .message = "bbr api set-verdict: ReviewerVerdictChangeFailed\n",
            .cause = "error=ReviewerVerdictChangeFailed",
        },
        .{
            .responses = &.{ account, .{ .body = pr }, .{ .status = 403, .body = "{\"error\":{\"message\":\"Read denied\"}}" } },
            .message = "bbr api set-verdict: Bitbucket rejected request (Forbidden): Read denied\n",
            .phase = "phase=rejection",
            .cause = "cause=http status=403 classification=authorization",
        },
        .{
            .responses = &.{ account, .{ .body = pr }, .{ .status = 429, .body = "{\"error\":{\"message\":\"Slow down\"}}" }, .{ .body = pr } },
            .message = "bbr api set-verdict: ReviewerVerdictChangeFailed: Bitbucket rejected request (RateLimited): Slow down\n",
            .phase = "phase=rejection",
            .cause = "cause=http status=429 classification=rate_limit",
        },
        .{
            .responses = &.{ account, .{ .body = pr }, .{ .status = 429, .body = "{\"error\":{\"message\":\"" ++ "x" ** 9000 ++ "\"}}" }, .{ .body = pr } },
            .message = "bbr api set-verdict: ReviewerVerdictChangeFailed: Bitbucket rejected request (RateLimited): " ++ "x" ** 9000 ++ "\n",
            .phase = "phase=rejection",
            .cause = "cause=http status=429 classification=rate_limit",
        },
        .{
            .responses = &.{ account, .{ .body = pr }, .{}, .{ .status = 403, .body = "{\"error\":{\"message\":\"Read denied\"}}" } },
            .message = "bbr api set-verdict: ReviewerVerdictChangeFailed: Bitbucket rejected request (Forbidden): Read denied\n",
            .phase = "phase=rejection",
            .cause = "cause=http status=403 classification=authorization",
        },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |stderr_fails| {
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
            const handle = sink.handle(.api, .{}).withLeaf(&leaf);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var output: TestOutput = .{ .stderr_fails = stderr_fails };
            const init = output.init(&env, &arena);
            var fake: bbr.http.FakeHttpClient = .{ .responses = case.responses };
            var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
            defer detail.deinit();
            var bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "test-user", .token = "test-token", .workspace = "demo" }).withDiagnostics(handle);
            bb.error_detail = &detail;
            const args = &.{ "--repository=sample", "--pull-request-id=42", "--verdict=approved", "--expected-source-commit", case.expected_commit };
            const failure = if (pullrequests.runSetVerdict(init, bb, args, false)) |_| error.TestUnexpectedResult else |err| reportFailure(init, findVerb("set-verdict"), err, &detail, null, handle);
            try std.testing.expectEqual(error.Reported, failure);
            _ = handle.failure(.execute, .{ .zig = failure }, @src());
            try std.testing.expect(leaf == null);
            _ = sink.setEnabled(false);
            var dir = try tmp.dir.openDir(std.testing.io, "bbr/diagnostics", .{ .iterate = true });
            defer dir.close(std.testing.io);
            var iterator = dir.iterate();
            const entry = (try iterator.next(std.testing.io)).?;
            const bytes = try dir.readFileAlloc(std.testing.io, entry.name, a, .limited(8192));
            defer a.free(bytes);
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
            _ = lines.next();
            var records: usize = 0;
            while (lines.next()) |line| : (records += 1) {
                try std.testing.expect(std.mem.indexOf(u8, line, "operation=api ") != null);
                if (records == 0) {
                    try std.testing.expect(std.mem.indexOf(u8, line, case.phase) != null);
                    try std.testing.expect(std.mem.endsWith(u8, line, case.cause));
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, line, "phase=write ") != null);
                    try std.testing.expect(std.mem.endsWith(u8, line, "error=NoSpaceLeft"));
                }
            }
            try std.testing.expectEqual(@as(usize, if (stderr_fails) 2 else 1), records);
            if (stderr_fails) try std.testing.expectEqual(@as(usize, 1), output.stderr_writes);
            try std.testing.expectEqualStrings(if (stderr_fails) "" else case.message, output.stderrBytes());
            try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
        }
    }
}

test "API lifecycle globals preserve every new value option and clear-reviewers is boolean" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "name", "target", "title", "source-repository", "destination-branch", "description", "description-file", "reviewer", "draft", "close-source-branch" }) |name| {
        const flag = try std.fmt.allocPrint(a, "--{s}", .{name});
        defer a.free(flag);
        for ([_][]const u8{ "--help", "--profile", "--json", "--workspace=other" }) |value| {
            const parsed = try parseGlobal(a, &.{ "--profile=work", "update-pull-request", flag, value, "--json", "--workspace=demo" });
            defer a.free(parsed.rest);
            try std.testing.expectEqualStrings(value, parsed.rest[1]);
            try std.testing.expectEqualStrings("work", parsed.profile.?);
            try std.testing.expectEqualStrings("demo", parsed.workspace.?);
            try std.testing.expect(parsed.json);
            try std.testing.expect(!parsed.help_only);
        }
    }
    for ([_][]const u8{ "clear-reviewers", "default-reviewers", "effective" }) |name| try std.testing.expect(!takesValue(name));
    try std.testing.expectEqualStrings("update-pull-request", diagnosticVerb(&.{ "--clear-reviewers", "update-pull-request" }).?.name);
}

test "API lifecycle command handlers emit domain JSON and human draft state" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const branch = "{\"name\":\"feature\",\"target\":{\"hash\":\"abc123\"}}";
    const pr = "{\"id\":42,\"title\":\"Review\",\"state\":\"OPEN\",\"draft\":true,\"source\":{\"branch\":{\"name\":\"feature\"}},\"destination\":{\"branch\":{\"name\":\"main\"}}}";
    const cases = [_]struct { verb: []const u8, args: []const []const u8, response: []const u8, method: bbr.http.client.Method, list: bool = false }{
        .{ .verb = "create-branch", .args = &.{ "--repository=sample", "--name=feature", "--target=main" }, .response = branch, .method = .POST },
        .{ .verb = "get-branch", .args = &.{ "--repository=sample", "--name=feature" }, .response = branch, .method = .GET },
        .{ .verb = "list-branches", .args = &.{"--repository=sample"}, .response = "{\"values\":[" ++ branch ++ "]}", .method = .GET, .list = true },
        .{ .verb = "create-pull-request", .args = &.{ "--repository=sample", "--title=Review", "--source-branch=feature" }, .response = pr, .method = .POST },
        .{ .verb = "update-pull-request", .args = &.{ "--repository=sample", "--pull-request-id=42", "--draft=false" }, .response = pr, .method = .PUT },
        .{ .verb = "decline-pull-request", .args = &.{ "--repository=sample", "--pull-request-id=42" }, .response = pr, .method = .POST },
        .{ .verb = "list-commit-pull-requests", .args = &.{ "--repository=sample", "--commit=abc123" }, .response = "{\"values\":[" ++ pr ++ "]}", .method = .GET, .list = true },
    };
    for (cases) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .body = case.response };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var output: TestOutput = .{};
        try findVerb(case.verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), case.args, true);
        try std.testing.expectEqual(case.method, fake.last_method.?);
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
        try std.testing.expectEqual(@as(usize, 0), output.stderr_len);
        const decoded = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
        defer decoded.deinit();
        try std.testing.expect(if (case.list) decoded.value == .array else decoded.value == .object);
        if (std.mem.indexOf(u8, case.verb, "pull-request") != null) {
            const item = if (case.list) decoded.value.array.items[0] else decoded.value;
            try std.testing.expect(item.object.get("draft").?.bool);
            var human: TestOutput = .{};
            try findVerb(case.verb).?.dispatch(human.init(&env, &arena), bb, test_lookup.lookup(), case.args, false);
            try std.testing.expect(std.mem.indexOf(u8, human.stdoutBytes(), if (case.list) "OPEN draft" else "draft: true") != null);
        }
    }
}

const reviewed_pr =
    \\{"id":42,"title":"Review","state":"OPEN","author":{"display_name":"Author","uuid":"{author}"},
    \\ "source":{"branch":{"name":"feature"},"commit":{"hash":"abc123"}},
    \\ "destination":{"branch":{"name":"main"},"commit":{"hash":"def456"}},"participants":[]}
;
const default_reviewers_page =
    \\{"values":[{"type":"user","display_name":"Author","uuid":"{author}"},{"type":"user","display_name":"Ada","uuid":"{ada}"},
    \\{"type":"user","display_name":"Bob","uuid":"{bob}"}]}
;
const effective_default_reviewers_page =
    \\{"values":[{"type":"default_reviewer","reviewer_type":"project","user":{"display_name":"Grace","uuid":"{grace}"}},
    \\{"type":"default_reviewer","reviewer_type":"repository","user":{"display_name":"Author","uuid":"{author}"}}]}
;

fn expectSentReviewers(fake: *const bbr.http.FakeHttpClient, expected: []const []const u8) !void {
    const sent = try std.json.parseFromSlice(struct { reviewers: []const struct { uuid: []const u8 } }, std.testing.allocator, fake.lastBody().?, .{ .ignore_unknown_fields = true });
    defer sent.deinit();
    try std.testing.expectEqual(expected.len, sent.value.reviewers.len);
    for (expected, sent.value.reviewers) |uuid, reviewer| try std.testing.expectEqualStrings(uuid, reviewer.uuid);
}

test "--default-reviewers reads the Author and the Default Reviewers before the PullRequest write" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const base = bbr.bitbucket.base_url ++ "/repositories/demo/sample";
    for ([_]struct { verb: []const u8, args: []const []const u8, responses: []const bbr.http.Canned, urls: [3][]const u8, method: bbr.http.client.Method, reviewers: []const []const u8 }{
        .{
            .verb = "create-pull-request",
            .args = &.{ "--repository=sample", "--title=Review", "--source-branch=feature", "--default-reviewers", "--reviewer={carol}", "--reviewer={ada}" },
            .responses = &.{ .{ .body = "{\"uuid\":\"{author}\"}" }, .{ .body = default_reviewers_page }, .{ .body = reviewed_pr } },
            .urls = .{ bbr.bitbucket.base_url ++ "/user", base ++ "/default-reviewers?pagelen=100", base ++ "/pullrequests" },
            .method = .POST,
            .reviewers = &.{ "{ada}", "{bob}", "{carol}" },
        },
        .{
            .verb = "update-pull-request",
            .args = &.{ "--repository=sample", "--pull-request-id=42", "--default-reviewers", "--effective" },
            .responses = &.{ .{ .body = reviewed_pr }, .{ .body = effective_default_reviewers_page }, .{ .body = reviewed_pr } },
            .urls = .{ base ++ "/pullrequests/42", base ++ "/effective-default-reviewers?pagelen=100", base ++ "/pullrequests/42" },
            .method = .PUT,
            .reviewers = &.{"{grace}"},
        },
    }) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .responses = case.responses };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var output: TestOutput = .{};
        try findVerb(case.verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), case.args, true);
        try std.testing.expectEqual(@as(usize, 3), fake.call_count);
        for (case.urls, [_]bbr.http.client.Method{ .GET, .GET, case.method }, 0..) |url, method, index| {
            try std.testing.expectEqualStrings(url, fake.urlAt(index).?);
            try std.testing.expectEqual(method, fake.methodAt(index).?);
        }
        try expectSentReviewers(&fake, case.reviewers);
        try std.testing.expectEqual(@as(usize, 0), output.stderr_len);
        const decoded = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
        defer decoded.deinit();
        try std.testing.expectEqual(@as(i64, 42), decoded.value.object.get("id").?.integer);
        try std.testing.expect(std.mem.indexOf(u8, findVerb(case.verb).?.help, "Omitted reviewers use Bitbucket defaults") == null);
    }
}

test "--default-reviewers leaves out an explicit Author with a warning and keeps stdout for the result" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]struct { verb: []const u8, args: []const []const u8, responses: []const bbr.http.Canned, warning: []const u8 }{
        .{
            .verb = "create-pull-request",
            .args = &.{ "--repository=sample", "--title=Review", "--source-branch=feature", "--reviewer={author}", "--default-reviewers" },
            .responses = &.{ .{ .body = "{\"uuid\":\"{author}\"}" }, .{ .body = default_reviewers_page }, .{ .body = reviewed_pr } },
            .warning = "bbr api create-pull-request: warning: --reviewer {author} is the PullRequest Author. bbr leaves it out.\n",
        },
        .{
            .verb = "update-pull-request",
            .args = &.{ "--repository=sample", "--pull-request-id=42", "--default-reviewers", "--reviewer={author}" },
            .responses = &.{ .{ .body = reviewed_pr }, .{ .body = default_reviewers_page }, .{ .body = reviewed_pr } },
            .warning = "bbr api update-pull-request: warning: --reviewer {author} is the PullRequest Author. bbr leaves it out.\n",
        },
    }) |case| {
        for ([_]bool{ false, true }) |json| {
            var fake: bbr.http.FakeHttpClient = .{ .responses = case.responses };
            const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
            var output: TestOutput = .{};
            try findVerb(case.verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), case.args, json);
            try std.testing.expectEqualStrings(case.warning, output.stderrBytes());
            try std.testing.expectEqual(@as(usize, 3), fake.call_count);
            try expectSentReviewers(&fake, &.{ "{ada}", "{bob}" });
            if (json) {
                const decoded = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
                defer decoded.deinit();
            } else try std.testing.expect(std.mem.startsWith(u8, output.stdoutBytes(), "#42 [OPEN] Review\n"));
        }
    }
}

test "a failed Author or Default Reviewer read sends no PullRequest write" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const forbidden: bbr.http.Canned = .{ .status = 403 };
    for ([_]struct { verb: []const u8, args: []const []const u8, author: bbr.http.Canned }{
        .{ .verb = "create-pull-request", .args = &.{ "--repository=sample", "--title=Review", "--source-branch=feature", "--default-reviewers" }, .author = .{ .body = "{\"uuid\":\"{author}\"}" } },
        .{ .verb = "update-pull-request", .args = &.{ "--repository=sample", "--pull-request-id=42", "--default-reviewers", "--effective" }, .author = .{ .body = reviewed_pr } },
    }) |case| {
        for ([_][]const bbr.http.Canned{ &.{forbidden}, &.{ case.author, forbidden } }) |responses| {
            var fake: bbr.http.FakeHttpClient = .{ .responses = responses, .max_calls = responses.len };
            const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
            var output: TestOutput = .{};
            try std.testing.expectError(error.Forbidden, findVerb(case.verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), case.args, true));
            try std.testing.expectEqual(responses.len, fake.call_count);
            for (0..responses.len) |index| try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(index).?);
            try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
        }
    }
}

test "--default-reviewers refuses an unknown Author before the PullRequest write" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const authorless_pr =
        \\{"id":42,"title":"Review","state":"OPEN","source":{"branch":{"name":"feature"}},"destination":{"branch":{"name":"main"}}}
    ;
    for ([_]struct { verb: []const u8, args: []const []const u8, author: bbr.http.Canned }{
        .{ .verb = "create-pull-request", .args = &.{ "--repository=sample", "--title=Review", "--source-branch=feature", "--default-reviewers" }, .author = .{ .body = "{\"uuid\":\"\"}" } },
        .{ .verb = "update-pull-request", .args = &.{ "--repository=sample", "--pull-request-id=42", "--default-reviewers" }, .author = .{ .body = authorless_pr } },
    }) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .responses = &.{case.author}, .max_calls = 1 };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var output: TestOutput = .{};
        try std.testing.expectError(error.MalformedResponse, findVerb(case.verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), case.args, true));
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
        try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
    }
}

test "--default-reviewers reads every Default Reviewer page before the PullRequest write" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const first_page = "{\"values\":[{\"uuid\":\"{ada}\",\"display_name\":\"Ada\"}],\"next\":\"" ++ bbr.bitbucket.base_url ++ "/repositories/demo/sample/default-reviewers?pagelen=100&cursor=two\"}";
    const later_page = "{\"values\":[{\"uuid\":\"{bob}\",\"display_name\":\"Bob\"}]}";
    for ([_]struct { verb: []const u8, args: []const []const u8, author: bbr.http.Canned, method: bbr.http.client.Method }{
        .{ .verb = "create-pull-request", .args = &.{ "--repository=sample", "--title=Review", "--source-branch=feature", "--default-reviewers" }, .author = .{ .body = "{\"uuid\":\"{author}\"}" }, .method = .POST },
        .{ .verb = "update-pull-request", .args = &.{ "--repository=sample", "--pull-request-id=42", "--default-reviewers" }, .author = .{ .body = reviewed_pr }, .method = .PUT },
    }) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .responses = &.{ case.author, .{ .body = first_page }, .{ .body = later_page }, .{ .body = reviewed_pr } } };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var output: TestOutput = .{};
        try findVerb(case.verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), case.args, true);
        try std.testing.expectEqual(@as(usize, 4), fake.call_count);
        try std.testing.expectEqual(case.method, fake.methodAt(3).?);
        try expectSentReviewers(&fake, &.{ "{ada}", "{bob}" });

        var failing: bbr.http.FakeHttpClient = .{ .responses = &.{ case.author, .{ .body = first_page }, .{ .status = 500 } }, .max_calls = 3 };
        const failing_bb = bbr.bitbucket.Client.init(failing.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var failed: TestOutput = .{};
        try std.testing.expectError(error.ServerError, findVerb(case.verb).?.dispatch(failed.init(&env, &arena), failing_bb, test_lookup.lookup(), case.args, true));
        try std.testing.expectEqual(@as(usize, 3), failing.call_count);
        for (0..3) |index| try std.testing.expectEqual(bbr.http.client.Method.GET, failing.methodAt(index).?);
        try std.testing.expectEqual(@as(usize, 0), failed.stdout_len);
    }
}

test "get-user prints public identity as JSON and human text" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var fake: bbr.http.FakeHttpClient = .{ .body = "{\"uuid\":\"{user}\",\"account_id\":\"id\",\"display_name\":\"Ada\",\"nickname\":\"ada\"}" };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    for ([_]bool{ true, false }) |json| {
        var output: TestOutput = .{};
        try findVerb("get-user").?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), &.{"--user-id=id"}, json);
        try std.testing.expectEqual(@as(usize, 0), output.stderr_len);
        if (json) {
            const decoded = try std.json.parseFromSlice(bbr.bitbucket.User, a, output.stdoutBytes(), .{});
            defer decoded.deinit();
            try std.testing.expectEqualStrings("id", decoded.value.account_id);
            try std.testing.expectEqualStrings("Ada", decoded.value.display_name);
        } else {
            try std.testing.expectEqualStrings("{user} Ada\naccount_id: id\nnickname: ada\n", output.stdoutBytes());
        }
    }
}

test "API lifecycle pending commit lookup has no success output and has an actionable hint" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]u16{ 202, 404 }, [_]anyerror{ error.PullRequestLinksIndexing, error.NotFound }) |status, expected| {
        var output: TestOutput = .{};
        var fake: bbr.http.FakeHttpClient = .{ .status = status, .body = "{\"values\":[]}" };
        var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
        defer detail.deinit();
        var bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        bb.error_detail = &detail;
        try std.testing.expectError(expected, pullrequests.runListCommit(output.init(&env, &arena), bb, &.{ "--repository=sample", "--commit=abc123" }, true));
        try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
        var buf: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try writeError(&writer, findVerb("list-commit-pull-requests"), expected, &detail, null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), if (status == 202) "still indexes" else "Go to pull request") != null);
        try std.testing.expectEqual(@as(usize, 1), fake.call_count);
    }
}

const member_page_one =
    \\{"page":1,"pagelen":2,"size":3,"values":[{"user":{"uuid":"{partial}","display_name":"Adaline Lovelace"}}],
    \\"next":"https://api.bitbucket.org/2.0/workspaces/demo/members?page=2"}
;
const member_page_two =
    \\{"values":[{"user":{"uuid":"{exact}","display_name":"Ada","nickname":"a"}},
    \\{"user":{"uuid":"{nickname}","display_name":"Nadia","nickname":"Ada"}}]}
;

test "Workspace Member search scans later pages and reports all exact matches before limiting output" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const responses = [_]bbr.http.Canned{ .{ .body = member_page_one }, .{ .body = member_page_two } };
    for ([_][]const u8{ "1", "0" }, [_]i64{ 1, 0 }) |limit, count| {
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var output: TestOutput = .{};
        try workspaces.runSearchMembers(output.init(&env, &arena), bb, &.{ "--name=Ada", "--pagelen=2", "--limit", limit }, true);
        try std.testing.expectEqual(@as(usize, 2), fake.call_count);
        try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/workspaces/demo/members?pagelen=2", fake.urlAt(0).?);
        try std.testing.expectEqual(bbr.http.client.Method.GET, fake.methodAt(1).?);
        try std.testing.expectEqual(@as(usize, 0), output.stderr_len);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
        const group = parsed.value.array.items[0].object;
        try std.testing.expectEqualStrings("Ada", group.get("name").?.string);
        try std.testing.expectEqual(@as(usize, 2), group.count());
        const matches = group.get("matches").?.array.items;
        try std.testing.expectEqual(@as(usize, @intCast(count)), matches.len);
        if (count != 0) {
            try std.testing.expectEqual(@as(usize, 3), matches[0].object.count());
            try std.testing.expectEqualStrings("{exact}", matches[0].object.get("uuid").?.string);
            try std.testing.expectEqualStrings("Ada", matches[0].object.get("display_name").?.string);
            try std.testing.expectEqualStrings("a", matches[0].object.get("nickname").?.string);
        }
    }
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    var human: TestOutput = .{};
    try workspaces.runSearchMembers(human.init(&env, &arena), bb, &.{ "--name=Ada", "--limit=1" }, false);
    try std.testing.expectEqualStrings("https://api.bitbucket.org/2.0/workspaces/demo/members?pagelen=100", fake.urlAt(0).?);
    try std.testing.expectEqualStrings("name: Ada\n{exact} Ada nickname: a\nok: 1 shown\n", human.stdoutBytes());
    var listed: TestOutput = .{};
    fake.responses = null;
    fake.body = member_page_two;
    try workspaces.runListMembers(listed.init(&env, &arena), bb, &.{}, true);
    const list = try std.json.parseFromSlice(std.json.Value, a, listed.stdoutBytes(), .{});
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 2), list.value.array.items.len);
    var human_list: TestOutput = .{};
    try workspaces.runListMembers(human_list.init(&env, &arena), bb, &.{}, false);
    try std.testing.expect(std.mem.indexOf(u8, human_list.stdoutBytes(), "{nickname} Nadia nickname: Ada") != null);
    try std.testing.expect(std.mem.indexOf(u8, human_list.stdoutBytes(), "ok: 2 Workspace Member(s)") != null);
}

test "Workspace Member searches group repeated names and acquire each page once" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const responses = [_]bbr.http.Canned{ .{ .body = member_page_one }, .{ .body = member_page_two } };
    const names = [_][]const u8{ "Nadia", "Ada", "UnmatchedXYZ", "Ada" };
    for ([_][]const u8{ "1", "0" }) |limit| {
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var output: TestOutput = .{};
        try workspaces.runSearchMembers(output.init(&env, &arena), bb, &.{ "--name", names[0], "--name=Ada", "--name", names[2], "--name=Ada", "--limit", limit, "--concurrency=1", "--pagelen=2" }, true);
        try std.testing.expectEqual(@as(usize, 2), fake.call_count);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
        defer parsed.deinit();
        const groups = parsed.value.array.items;
        try std.testing.expectEqual(@as(usize, 4), groups.len);
        for (groups, names, [_]bool{ true, true, false, true }) |group, name, has_matches| {
            try std.testing.expectEqualStrings(name, group.object.get("name").?.string);
            try std.testing.expectEqual(@as(usize, 2), group.object.count());
            try std.testing.expectEqual(@as(usize, if (has_matches and limit[0] == '1') 1 else 0), group.object.get("matches").?.array.items.len);
        }
    }
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    var output: TestOutput = .{};
    try workspaces.runSearchMembers(output.init(&env, &arena), bb, &.{ "--name=Nadia", "--name=Ada", "--concurrency=1" }, true);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
    defer parsed.deinit();
    const groups = parsed.value.array.items;
    try std.testing.expectEqualStrings("{nickname}", groups[0].object.get("matches").?.array.items[0].object.get("uuid").?.string);
    try std.testing.expectEqualStrings("{nickname}", groups[1].object.get("matches").?.array.items[1].object.get("uuid").?.string);
    fake.call_count = 0;
    var human: TestOutput = .{};
    try workspaces.runSearchMembers(human.init(&env, &arena), bb, &.{ "--name=Nadia", "--name=Ada", "--limit=1", "--concurrency=1" }, false);
    try std.testing.expectEqual(@as(usize, 2), fake.call_count);
    try std.testing.expectEqualStrings(
        "name: Nadia\n{nickname} Nadia nickname: Ada\nok: 1 shown\n" ++
            "name: Ada\n{exact} Ada nickname: a\nok: 1 shown\n",
        human.stdoutBytes(),
    );
}

test "Workspace Member commands reject invalid options before HTTP and preserve name flag values" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var fake: bbr.http.FakeHttpClient = .{ .body = "{\"values\":[]}" };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    var output: TestOutput = .{};
    const init = output.init(&env, &arena);
    for ([_]struct { args: []const []const u8, err: anyerror }{
        .{ .args = &.{}, .err = error.MissingRequired },
        .{ .args = &.{"--name= "}, .err = error.BadRequest },
        .{ .args = &.{"--name=\xff"}, .err = error.BadRequest },
        .{ .args = &.{ "--name=Ada", "--name= " }, .err = error.BadRequest },
        .{ .args = &.{ "--name=Ada", "--name=\xff" }, .err = error.BadRequest },
        .{ .args = &.{ "--name=Ada", "--name=Bob\n" }, .err = error.BadRequest },
        .{ .args = &.{ "--name=Ada", "--name" }, .err = error.MissingValue },
        .{ .args = &.{ "--name=Ada", "--page=2" }, .err = error.UnknownFlag },
        .{ .args = &.{ "--name=Ada", "--no-follow" }, .err = error.UnknownFlag },
        .{ .args = &.{ "--name=Ada", "--pagelen=0" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--name=Ada", "--concurrency=0" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--name=Ada", "--concurrency=-1" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--name=Ada", "--concurrency" }, .err = error.MissingValue },
    }) |case| try std.testing.expectError(case.err, workspaces.runSearchMembers(init, bb, case.args, true));
    try std.testing.expectError(error.UnknownFlag, workspaces.runListMembers(init, bb, &.{"--query=Ada"}, true));
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
    try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
    for ([_][]const u8{ "--help", "--profile", "--json", "--workspace=other" }) |value| {
        const parsed = try parseGlobal(a, &.{ "--profile=work", "search-workspace-members", "--name", value, "--name=Ada", "--json", "--workspace=demo" });
        defer a.free(parsed.rest);
        try std.testing.expect(!parsed.help_only);
        try std.testing.expectEqualStrings(value, parsed.rest[1]);
        try std.testing.expectEqualStrings("demo", parsed.workspace.?);
        try std.testing.expectEqualStrings("work", parsed.profile.?);
        var empty: TestOutput = .{};
        try workspaces.runSearchMembers(empty.init(&env, &arena), bb, parsed.rest, parsed.json);
        const groups = try std.json.parseFromSlice(std.json.Value, a, empty.stdoutBytes(), .{});
        defer groups.deinit();
        try std.testing.expectEqual(@as(usize, 2), groups.value.array.items.len);
        for (groups.value.array.items, [_][]const u8{ value, "Ada" }) |group, name| {
            try std.testing.expectEqualStrings(name, group.object.get("name").?.string);
            try std.testing.expectEqual(@as(usize, 0), group.object.get("matches").?.array.items.len);
            try std.testing.expectEqual(@as(usize, 2), group.object.count());
        }
        const concurrency = try parseGlobal(a, &.{ "search-workspace-members", "--name=Ada", "--concurrency", value, "--profile=work", "--workspace=demo", "--json" });
        defer a.free(concurrency.rest);
        try std.testing.expect(!concurrency.help_only);
        try std.testing.expectEqualStrings(value, concurrency.rest[2]);
        try std.testing.expectEqualStrings("demo", concurrency.workspace.?);
        try std.testing.expectError(error.InvalidNumber, workspaces.runSearchMembers(init, bb, concurrency.rest, concurrency.json));
    }
}

test "Workspace Member search failure on any page produces no partial success output" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]bbr.http.Canned{
        .{ .status = 401 }, .{ .status = 403 }, .{ .status = 429 }, .{ .body = "invalid" }, .{ .send_error = error.ConnectionReset },
    }, [_]anyerror{ error.Unauthorized, error.Forbidden, error.RateLimited, error.MalformedResponse, error.ConnectionReset }) |failure, expected| {
        for ([_]bool{ false, true }) |json| {
            for ([_]bool{ false, true }) |later| {
                const responses = [_]bbr.http.Canned{ .{ .body = member_page_one }, failure };
                var fake: bbr.http.FakeHttpClient = .{ .responses = if (later) &responses else responses[1..] };
                const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
                var output: TestOutput = .{};
                try std.testing.expectError(expected, workspaces.runSearchMembers(output.init(&env, &arena), bb, &.{ "--name=Ada", "--name=Nadia", "--concurrency=1" }, json));
                try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
                try std.testing.expectEqual(@as(usize, if (later) 2 else 1), fake.call_count);
            }
        }
    }
}

test "a failed later page of a Repository, branch, PullRequest, or Default Reviewer list produces no stdout" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_][]const u8{ "list-repositories", "list-branches", "list-pull-requests", "list-default-reviewers" }, [_][]const u8{
        "{\"slug\":\"r\"}",
        "{\"name\":\"b\",\"target\":{\"hash\":\"h\"}}",
        "{\"id\":1,\"title\":\"t\",\"state\":\"OPEN\",\"source\":{\"branch\":{\"name\":\"s\"}},\"destination\":{\"branch\":{\"name\":\"d\"}}}",
        "{\"uuid\":\"{u}\",\"display_name\":\"d\"}",
    }, [_][]const u8{ "/repositories/demo", "/repositories/demo/sample/refs/branches", "/repositories/demo/sample/pullrequests", "/repositories/demo/sample/default-reviewers" }) |verb, value, path| {
        const first = try std.fmt.allocPrint(arena.allocator(), "{{\"values\":[{s}],\"page\":1,\"pagelen\":1,\"size\":3,\"next\":\"{s}{s}?pagelen=1&page=2\"}}", .{ value, bbr.bitbucket.base_url, path });
        const responses = [_]bbr.http.Canned{ .{ .body = first }, .{ .request_key = "&page=2", .status = 500 } };
        for ([_]bool{ false, true }) |json| {
            var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
            const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
            var output: TestOutput = .{};
            const args = [_][]const u8{ "--pagelen=1", "--repository=sample" };
            const verb_args = if (std.mem.eql(u8, verb, "list-repositories")) args[0..1] else &args;
            try std.testing.expectError(error.ServerError, findVerb(verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), verb_args, json));
            try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
            try std.testing.expectEqual(@as(usize, 2), fake.call_count);
        }
    }
}

test "Repository, branch, PullRequest, and Default Reviewer lists reject an invalid --concurrency before HTTP" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_][]const u8{ "list-repositories", "list-branches", "list-pull-requests", "list-default-reviewers" }) |verb| {
        for ([_][]const []const u8{
            &.{ "--repository=sample", "--concurrency=0" },
            &.{ "--repository=sample", "--concurrency=x" },
            &.{ "--repository=sample", "--concurrency=1", "--concurrency=2" },
        }, [_]anyerror{ error.InvalidNumber, error.InvalidNumber, error.BadRequest }) |args, expected| {
            var fake: bbr.http.FakeHttpClient = .{};
            const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
            var output: TestOutput = .{};
            const verb_args = if (std.mem.eql(u8, verb, "list-repositories")) args[1..] else args;
            try std.testing.expectError(expected, findVerb(verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), verb_args, true));
            try std.testing.expectEqual(@as(usize, 0), fake.call_count);
        }
    }
}

test "list-default-reviewers prints each Default Reviewer with its reviewer type as text and JSON" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ada: bbr.bitbucket.DefaultReviewer = .{ .uuid = "{ada}", .display_name = "Ada", .reviewer_type = .repository };
    const grace: bbr.bitbucket.DefaultReviewer = .{ .uuid = "{grace}", .display_name = "Grace", .reviewer_type = .project };
    for ([_]struct { args: []const []const u8, body: []const u8, url: []const u8, text: []const u8, expected: []const bbr.bitbucket.DefaultReviewer }{
        .{
            .args = &.{"--repository=sample"},
            .body = "{\"values\":[{\"type\":\"user\",\"display_name\":\"Ada\",\"uuid\":\"{ada}\"}]}",
            .url = bbr.bitbucket.base_url ++ "/repositories/demo/sample/default-reviewers?pagelen=100",
            .text = "{ada} Ada (repository)\nok: 1 Default Reviewer(s)\n",
            .expected = &.{ada},
        },
        .{
            .args = &.{ "--effective", "--repository", "sample" },
            .body = "{\"values\":[{\"type\":\"default_reviewer\",\"reviewer_type\":\"project\",\"user\":{\"display_name\":\"Grace\",\"uuid\":\"{grace}\"}}," ++
                "{\"type\":\"default_reviewer\",\"reviewer_type\":\"repository\",\"user\":{\"display_name\":\"Ada\",\"uuid\":\"{ada}\"}}]}",
            .url = bbr.bitbucket.base_url ++ "/repositories/demo/sample/effective-default-reviewers?pagelen=100",
            .text = "{grace} Grace (project)\n{ada} Ada (repository)\nok: 2 Default Reviewer(s)\n",
            .expected = &.{ grace, ada },
        },
    }) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .body = case.body };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
        var human: TestOutput = .{};
        try findVerb("list-default-reviewers").?.dispatch(human.init(&env, &arena), bb, test_lookup.lookup(), case.args, false);
        try std.testing.expectEqualStrings(case.text, human.stdoutBytes());
        try std.testing.expectEqualStrings(case.url, fake.lastUrl().?);
        var json: TestOutput = .{};
        try findVerb("list-default-reviewers").?.dispatch(json.init(&env, &arena), bb, test_lookup.lookup(), case.args, true);
        try std.testing.expectEqual(@as(usize, 0), json.stderr_len);
        const decoded = try std.json.parseFromSlice([]const bbr.bitbucket.DefaultReviewer, a, json.stdoutBytes(), .{});
        defer decoded.deinit();
        try std.testing.expectEqual(case.expected.len, decoded.value.len);
        for (case.expected, decoded.value) |expected, reviewer| {
            try std.testing.expectEqualStrings(expected.uuid, reviewer.uuid);
            try std.testing.expectEqualStrings(expected.display_name, reviewer.display_name);
            try std.testing.expectEqual(expected.reviewer_type, reviewer.reviewer_type);
        }
    }
}

test "list-default-reviewers rejects invalid options before HTTP" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var fake: bbr.http.FakeHttpClient = .{};
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    var output: TestOutput = .{};
    for ([_]struct { args: []const []const u8, err: anyerror }{
        .{ .args = &.{"--effective"}, .err = error.MissingRequired },
        .{ .args = &.{"--repository="}, .err = error.BadRequest },
        .{ .args = &.{ "--repository=sample", "--repository=other" }, .err = error.BadRequest },
        .{ .args = &.{ "--repository=sample", "--effective=true" }, .err = error.UnknownFlag },
        .{ .args = &.{ "--repository=sample", "--query=uuid" }, .err = error.UnknownFlag },
        .{ .args = &.{ "--repository=sample", "--sort=uuid" }, .err = error.UnknownFlag },
        .{ .args = &.{ "--repository=sample", "--pagelen=101" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--repository=sample", "--page=0" }, .err = error.InvalidNumber },
    }) |case| try std.testing.expectError(case.err, findVerb("list-default-reviewers").?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), case.args, true));
    try std.testing.expectEqual(@as(usize, 0), fake.call_count);
    try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
}

test "list-workspace-pull-requests prints the named Repositories once in the given order and no stdout on a failed Repository" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const beta = "{\"id\":7,\"title\":\"Review\",\"state\":\"OPEN\",\"draft\":true,\"source\":{\"branch\":{\"name\":\"feature\"}}," ++
        "\"destination\":{\"branch\":{\"name\":\"main\"},\"repository\":{\"full_name\":\"demo/beta\"}}}";
    const alpha = "{\"id\":8,\"title\":\"Fix\",\"state\":\"OPEN\",\"source\":{\"branch\":{\"name\":\"fix\"}}," ++
        "\"destination\":{\"branch\":{\"name\":\"main\"},\"repository\":{\"full_name\":\"demo/alpha\"}}}";
    for ([_]bbr.http.Canned{ .{ .body = "{\"values\":[" ++ alpha ++ "]}" }, .{ .status = 403 } }) |alpha_response| {
        var responses = [_]bbr.http.Canned{ .{ .request_key = "/beta/pullrequests", .body = "{\"values\":[" ++ beta ++ "]}" }, alpha_response };
        responses[1].request_key = "/alpha/pullrequests";
        for ([_]bool{ false, true }) |json| {
            var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
            const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
            var output: TestOutput = .{};
            const args = [_][]const u8{ "--reviewer={reviewer}", "--repository=beta", "--repository=alpha", "--repository=beta" };
            const result = findVerb("list-workspace-pull-requests").?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), &args, json);
            try std.testing.expectEqual(@as(usize, 2), fake.call_count);
            if (alpha_response.status != 200) {
                try std.testing.expectError(error.Forbidden, result);
                try std.testing.expectEqual(@as(usize, 0), output.stdout_len);
            } else if (json) {
                try result;
                const decoded = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
                defer decoded.deinit();
                try std.testing.expectEqual(@as(usize, 2), decoded.value.array.items.len);
                try std.testing.expectEqualStrings("demo/beta", decoded.value.array.items[0].object.get("destination_repository").?.string);
            } else {
                try result;
                try std.testing.expectEqualStrings(
                    "demo/beta#7 [OPEN draft] Review (feature -> main)\ndemo/alpha#8 [OPEN] Fix (fix -> main)\nok: 2 pull request(s)\n",
                    output.stdoutBytes(),
                );
            }
        }
    }
}

test "list-tasks text output joins Task content lines with one space" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var output: TestOutput = .{};
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"values":[
        \\{"id":1,"content":{"raw":"a\nb"},"state":"UNRESOLVED"},
        \\{"id":2,"content":{"raw":"a\r\nb"},"state":"UNRESOLVED"},
        \\{"id":3,"content":{"raw":"a\rb"},"state":"UNRESOLVED"},
        \\{"id":4,"content":{"raw":"a\n\n\nb"},"state":"UNRESOLVED"},
        \\{"id":5,"content":{"raw":"\nx\n"},"state":"UNRESOLVED"},
        \\{"id":6,"content":{"raw":"a  b\nc"},"state":"UNRESOLVED"},
        \\{"id":7,"content":{"raw":"single line"},"state":"UNRESOLVED"}
        \\]}
    };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    try tasks.runList(output.init(&env, &arena), bb, &.{ "--repository=sample", "--pull-request-id=42" }, false);
    try std.testing.expectEqualStrings(
        "#1 [unresolved] a b\n" ++
            "#2 [unresolved] a b\n" ++
            "#3 [unresolved] ab\n" ++
            "#4 [unresolved] a b\n" ++
            "#5 [unresolved] x\n" ++
            "#6 [unresolved] a  b c\n" ++
            "#7 [unresolved] single line\n" ++
            "ok: 7 task(s)\n",
        output.stdoutBytes(),
    );
}

test "list-tasks text output deletes control sequences and control bytes" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var output: TestOutput = .{};
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"values":[
        \\{"id":1,"content":{"raw":"normal\n\u001b[2Jhidden"},"state":"UNRESOLVED"},
        \\{"id":2,"content":{"raw":"tab\there\u0000nul\u007fdel\u0007bell"},"state":"UNRESOLVED"},
        \\{"id":3,"content":{"raw":"caf\u00e9 \\x1b"},"state":"UNRESOLVED"},
        \\{"id":4,"content":{"raw":"x\u009b2Jy\u0080a\u0085#9 [resolved] fake"},"state":"UNRESOLVED"},
        \\{"id":5,"content":{"raw":"nbsp\u00a0euro\u20ac"},"state":"UNRESOLVED"}
        \\]}
    };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    try tasks.runList(output.init(&env, &arena), bb, &.{ "--repository=sample", "--pull-request-id=42" }, false);
    try std.testing.expectEqualStrings(
        "#1 [unresolved] normal hidden\n" ++
            "#2 [unresolved] tab\therenuldelbell\n" ++
            "#3 [unresolved] caf\u{e9} \\x1b\n" ++
            "#4 [unresolved] xya#9 [resolved] fake\n" ++
            "#5 [unresolved] nbsp\u{a0}euro\u{20ac}\n" ++
            "ok: 5 task(s)\n",
        output.stdoutBytes(),
    );
}

test "list-tasks JSON output keeps raw Task content line breaks" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var output: TestOutput = .{};
    var fake: bbr.http.FakeHttpClient = .{ .body =
        \\{"values":[{"id":1,"content":{"raw":"a\nb"},"state":"UNRESOLVED"}]}
    };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "demo" });
    try tasks.runList(output.init(&env, &arena), bb, &.{ "--repository=sample", "--pull-request-id=42" }, true);
    try std.testing.expect(std.mem.indexOf(u8, output.stdoutBytes(), "\"content\":\"a\\nb\"") != null);
}

fn expectTextOutput(verb: []const u8, args: []const []const u8, responses: []const bbr.http.Canned, expected: []const u8) !void {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var fake: bbr.http.FakeHttpClient = .{ .responses = responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "user", .token = "token", .workspace = "demo" });
    var output: TestOutput = .{};
    try findVerb(verb).?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), args, false);
    try std.testing.expectEqualStrings(expected, output.stdoutBytes());
    try std.testing.expectEqualStrings("", output.stderrBytes());
}

test "get-task text output deletes control sequences" {
    try expectTextOutput("get-task", &.{ "--repository=sample", "--pull-request-id=42", "--task-id=3" }, &.{.{ .body =
        \\{"id":3,"state":"UNRESOLVED","creator":{"uuid":"creator\u001b[2J\u202e\n"},"content":{"raw":"body\u001b[2J\rlone\nnext"}}
    }}, "#3 [unresolved]\ncreator uuid: creator\ncontent:\nbodylone\nnext\n");
}

test "update-task text output deletes control sequences" {
    try expectTextOutput("update-task", &.{ "--repository=sample", "--pull-request-id=42", "--task-id=3", "--state=RESOLVED" }, &.{.{ .body =
        \\{"id":3,"state":"RESOLVED","content":{"raw":"body\u001b[2J\rlone\nnext"}}
    }}, "#3 [resolved] bodylone\nnext\n");
}

test "list-comments text output deletes control sequences" {
    try expectTextOutput("list-comments", &.{ "--repository=sample", "--pull-request-id=42", "--no-head" }, &.{.{ .body =
        \\{"values":[{"id":7,"user":{"display_name":"author\u001b[2J\u202e\n"},"inline":{"path":"path\u001b[2J\u202e\n","to":8},"content":{"raw":"body\u001b[2J\rlone\nnext"}},{"id":8,"user":{"display_name":"author\u001b[2J\u202e\n"},"inline":{"path":"file\u001b[2J\u202e\n"},"content":{"raw":"file body\u001b[2J\rlone\nnext"}}]}
    }}, "#7 author [path:new:8 current]\n  bodylone\n  next\n" ++
        "#8 author [file current]\n  file bodylone\n  next\nok: 2 comment(s)\n");
}

test "get-comment text output deletes control sequences" {
    try expectTextOutput("get-comment", &.{ "--repository=sample", "--pull-request-id=42", "--comment-id=7" }, &.{.{ .body =
        \\{"id":7,"user":{"display_name":"author\u001b[2J\u202e\n","uuid":"uuid\u001b[2J\u202e\n"},"inline":{"path":"path\u001b[2J\u202e\n","to":8},"content":{"raw":"body\u001b[2J\rlone\nnext"}}
    }}, "#7 author\nauthor uuid: uuid\nscope: inline\npath: path\nto: 8\nstate: current\nresolved: false\ndeleted: false\nbody:\nbodylone\nnext\n");
}

const escaped_summary_json =
    \\{"id":42,"title":"title\u001b[2J\u202e\n","state":"OPEN\u001b[2J\u202e\n","source":{"branch":{"name":"source\u001b[2J\u202e\n"}},"destination":{"branch":{"name":"destination\u001b[2J\u202e\n"},"repository":{"full_name":"demo/sample\u001b[2J\u202e\n"}}}
;
const escaped_summary_text = "#42 [OPEN] title (source -> destination)\nok: 1 pull request(s)\n";

test "list-pull-requests text output deletes control sequences" {
    try expectTextOutput("list-pull-requests", &.{"--repository=sample"}, &.{.{ .body = "{\"values\":[" ++ escaped_summary_json ++ "]}" }}, escaped_summary_text);
}

test "list-workspace-pull-requests text output deletes control sequences" {
    try expectTextOutput("list-workspace-pull-requests", &.{ "--reviewer={reviewer}", "--repository=sample" }, &.{.{ .body = "{\"values\":[" ++ escaped_summary_json ++ "]}" }}, "demo/sample" ++ escaped_summary_text);
}

test "list-commit-pull-requests text output deletes control sequences" {
    try expectTextOutput("list-commit-pull-requests", &.{ "--repository=sample", "--commit=abc123" }, &.{.{ .body = "{\"values\":[" ++ escaped_summary_json ++ "]}" }}, escaped_summary_text);
}

const escaped_pull_request_json =
    \\{"id":42,"title":"title\u001b[2J\u202e\n","state":"OPEN\u001b[2J\u202e\n","description":"body\u001b[2J\rlone\nnext","author":{"display_name":"author\u001b[2J\u202e\n","uuid":"author-id\u001b[2J\u202e\n"},
    \\"source":{"branch":{"name":"source\u001b[2J\u202e\n"},"commit":{"hash":"source-hash\u001b[2J\u202e\n"},"repository":{"full_name":"source-repo\u001b[2J\u202e\n"}},
    \\"destination":{"branch":{"name":"destination\u001b[2J\u202e\n"},"commit":{"hash":"destination-hash\u001b[2J\u202e\n"},"repository":{"full_name":"destination-repo\u001b[2J\u202e\n"}},
    \\"links":{"html":{"href":"url\u001b[2J\u202e\n"}},"reviewers":[{"uuid":"reviewer-id\u001b[2J\u202e\n","display_name":"reviewer\u001b[2J\u202e\n"}],
    \\"participants":[{"user":{"uuid":"participant\u001b[2J\u202e\n"},"approved":true}]}
;

test "get-pull-request text output deletes control sequences" {
    try expectTextOutput("get-pull-request", &.{ "--repository=sample", "--pull-request-id=42" }, &.{.{ .body = escaped_pull_request_json }}, "#42 [OPEN] title\n" ++
        "draft: false\nurl: url\n" ++
        "author: author\nauthor uuid: author-id\n" ++
        "source -> destination\n" ++
        "source: source-hash destination: destination-hash\n" ++
        "source repository: source-repo\ndestination repository: destination-repo\n" ++
        "close source branch: false\ndescription: bodylone\nnext\n" ++
        "reviewers: 1\n  reviewer-id: reviewer\n" ++
        "reviewer verdicts: 1\n  participant: approved\n");
}

test "get-pull-request JSON output keeps raw control characters" {
    var test_lookup: TestLookup = .{};
    defer test_lookup.deinit();
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var fake: bbr.http.FakeHttpClient = .{ .body = escaped_pull_request_json };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "user", .token = "token", .workspace = "demo" });
    var output: TestOutput = .{};
    try findVerb("get-pull-request").?.dispatch(output.init(&env, &arena), bb, test_lookup.lookup(), &.{ "--repository=sample", "--pull-request-id=42" }, true);
    const decoded = try std.json.parseFromSlice(std.json.Value, a, output.stdoutBytes(), .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings("title\x1b[2J\u{202e}\n", decoded.value.object.get("title").?.string);
    try std.testing.expect(std.mem.indexOf(u8, output.stdoutBytes(), "\\u001b") != null);
}

const escaped_branch_json =
    \\{"name":"branch\u001b[2J\u202e\n","target":{"hash":"hash\u001b[2J\u202e\n","author":{"raw":"author\u001b[2J\u202e\n"},"date":"date\u001b[2J\u202e\n","message":"body\u001b[2J\rlone\nnext"},"links":{"html":{"href":"url\u001b[2J\u202e\n"}},"default_merge_strategy":"default\u001b[2J\u202e\n","merge_strategies":["strategy\u001b[2J\u202e\n"]}
;

test "get-branch text output deletes control sequences" {
    try expectTextOutput("get-branch", &.{ "--repository=sample", "--name=feature" }, &.{.{ .body = escaped_branch_json }}, "branch hash\nurl: url\n" ++
        "author: author\ndate: date\nmessage: bodylone\nnext\n" ++
        "default merge strategy: default\nmerge strategy: strategy\n");
}

test "list-branches text output deletes control sequences" {
    try expectTextOutput("list-branches", &.{"--repository=sample"}, &.{.{ .body = "{\"values\":[" ++ escaped_branch_json ++ "]}" }}, "branch hash\nok: 1 branch(es)\n");
}

const escaped_repository_json =
    \\{"slug":"slug\u001b[2J\u202e\n","full_name":"full\u001b[2J\u202e\n","name":"name\u001b[2J\u202e\n","uuid":"uuid\u001b[2J\u202e\n"}
;

test "list-repositories text output deletes control sequences" {
    try expectTextOutput("list-repositories", &.{}, &.{.{ .body = "{\"values\":[" ++ escaped_repository_json ++ "]}" }}, "slug (full)\nok: 1 repositor(ies)\n");
}

test "get-repository text output deletes control sequences" {
    try expectTextOutput("get-repository", &.{"--repository=sample"}, &.{.{ .body = escaped_repository_json }}, "slug (full) private=false\nname: name\nuuid: uuid\n");
}

const escaped_workspace_json =
    \\{"slug":"slug\u001b[2J\u202e\n","name":"name\u001b[2J\u202e\n","uuid":"uuid\u001b[2J\u202e\n"}
;

test "get-workspace text output deletes control sequences" {
    try expectTextOutput("get-workspace", &.{}, &.{.{ .body = escaped_workspace_json }}, "slug (name)\nuuid: uuid\n");
}

test "list-workspaces text output deletes control sequences" {
    try expectTextOutput("list-workspaces", &.{}, &.{.{ .body = "{\"values\":[{\"workspace\":" ++ escaped_workspace_json ++ "}]}" }}, "slug\nok: 1 workspace(s)\n");
}

test "check-blob text output deletes control sequences" {
    try expectTextOutput("check-blob", &.{ "--repository=sample", "--commit=abc123", "--path=path\x1b[2J\u{202e}\n" }, &.{
        .{ .body =
        \\{"type":"commit_file","path":"path\u001b[2J\u202e\n","commit":{"hash":"abc123"},"size":3}
        },
        .{ .body = "raw" },
    }, "ok: path size=3\n");
}

test "terminal text: list-comments text output deletes a sequence that crosses a line break" {
    try expectTextOutput("list-comments", &.{ "--repository=sample", "--pull-request-id=42", "--no-head" }, &.{.{ .body =
        \\{"values":[{"id":7,"user":{"display_name":"Ada"},"content":{"raw":"before\u001b]52;c;payload\nafter\u0007visible\nnext"}}]}
    }}, "#7 Ada [review current]\n  beforevisible\n  next\nok: 1 comment(s)\n");
}

test "terminal text: list-commits text output deletes a sequence that crosses a line break" {
    try expectTextOutput("list-commits", &.{ "--repository=sample", "--revision=main" }, &.{.{ .body =
        \\{"values":[{"hash":"abc123","author":{"raw":"Ada"},"message":"before\u001b]title\nhidden\u0007after\nsecond"}]}
    }}, "abc123 Ada beforeafter\nok: 1 commit(s)\n");
}

test "list-commits text output deletes control sequences" {
    try expectTextOutput("list-commits", &.{ "--repository=sample", "--revision=main" }, &.{.{ .body =
        \\{"values":[{"hash":"hash\u001b[2J\u202e\n","author":{"raw":"author\u001b[2J\u202e\nignored"},"message":"message\u001b[2J\u202e\r\nignored"}]}
    }}, "hash author message\nok: 1 commit(s)\n");
}

test "get-user text output deletes control sequences" {
    try expectTextOutput("get-user", &.{"--user-id=sample"}, &.{.{ .body =
        \\{"uuid":"uuid\u001b[2J\u202e\n","account_id":"account\u001b[2J\u202e\n","display_name":"display\u001b[2J\u202e\n","nickname":"nickname\u001b[2J\u202e\n"}
    }}, "uuid display\naccount_id: account\nnickname: nickname\n");
}

const escaped_member_page =
    \\{"values":[{"user":{"uuid":"uuid\u001b[2J\u202e\n","display_name":"sample\u001b[2J\u202e\n","nickname":"nickname\u001b[2J\u202e\n"}}]}
;

test "list-workspace-members text output deletes control sequences" {
    try expectTextOutput("list-workspace-members", &.{}, &.{.{ .body = escaped_member_page }}, "uuid sample nickname: nickname\nok: 1 Workspace Member(s)\n");
}

test "search-workspace-members text output deletes control sequences" {
    try expectTextOutput("search-workspace-members", &.{"--name=sample"}, &.{.{ .body = escaped_member_page }}, "name: sample\nuuid sample nickname: nickname\nok: 1 shown\n");
}

test "list-default-reviewers text output deletes control sequences" {
    try expectTextOutput("list-default-reviewers", &.{"--repository=sample"}, &.{.{ .body =
        \\{"values":[{"uuid":"uuid\u001b[2J\u202e\n","display_name":"display\u001b[2J\u202e\n"}]}
    }}, "uuid display (repository)\nok: 1 Default Reviewer(s)\n");
}

test "writeError text output deletes Bitbucket control sequences" {
    const a = std.testing.allocator;
    var detail: bbr.bitbucket.Client.ErrorDetail = .{ .allocator = a, .io = std.testing.io };
    defer detail.deinit();
    var fake: bbr.http.FakeHttpClient = .{ .status = 403, .body =
        \\{"error":{"message":"denied\u001b[2J\u009b2J\u202e\nend"}}
    };
    var bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "user", .token = "token", .workspace = "demo" });
    bb.error_detail = &detail;
    try std.testing.expectError(error.Forbidden, bb.getUser(a, "sample"));
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeError(&writer, findVerb("get-user"), error.Forbidden, &detail, null);
    try std.testing.expectEqualStrings("bbr api get-user: Bitbucket rejected request (Forbidden): denied end\n", writer.buffered());
}

const TestLookup = struct {
    git: bbr.git.FakeGitClient = .{},
    context: adjacent.Context = .{ .allocator = std.testing.allocator },

    fn lookup(self: *TestLookup) adjacent.Lookup {
        return .{ .git = self.git.gitClient(), .context = &self.context };
    }

    fn deinit(self: *TestLookup) void {
        self.context.deinit();
    }
};

const TestOutput = struct {
    stdout_buffer: [8192]u8 = undefined,
    stderr_buffer: [16384]u8 = undefined,
    stdout_len: usize = 0,
    stderr_len: usize = 0,
    stderr_fails: bool = false,
    stderr_writes: usize = 0,

    const vtable: std.Io.VTable = blk: {
        var table = std.Io.failing.vtable.*;
        table.operate = operate;
        break :blk table;
    };

    fn init(self: *TestOutput, env: *std.process.Environ.Map, arena: *std.heap.ArenaAllocator) std.process.Init {
        return .{
            .minimal = undefined,
            .arena = arena,
            .gpa = std.testing.allocator,
            .io = .{ .userdata = self, .vtable = &vtable },
            .environ_map = env,
            .preopens = undefined,
        };
    }

    fn stdoutBytes(self: *const TestOutput) []const u8 {
        return self.stdout_buffer[0..self.stdout_len];
    }

    fn stderrBytes(self: *const TestOutput) []const u8 {
        return self.stderr_buffer[0..self.stderr_len];
    }

    fn capture(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize) error{NoSpaceLeft}!usize {
        const self: *TestOutput = @ptrCast(@alignCast(userdata.?));
        if (file.handle == std.Io.File.stderr().handle) {
            self.stderr_writes += 1;
            if (self.stderr_fails) return error.NoSpaceLeft;
        }
        const buffer: []u8 = if (file.handle == std.Io.File.stdout().handle) &self.stdout_buffer else &self.stderr_buffer;
        const len: *usize = if (file.handle == std.Io.File.stdout().handle) &self.stdout_len else &self.stderr_len;
        var writer = std.Io.Writer.fixed(buffer[len.*..]);
        writer.writeAll(header) catch |err| switch (err) {
            error.WriteFailed => return error.NoSpaceLeft,
        };
        for (data, 0..) |part, index| {
            const repetitions = if (index + 1 == data.len) splat else 1;
            for (0..repetitions) |_| writer.writeAll(part) catch |err| switch (err) {
                error.WriteFailed => return error.NoSpaceLeft,
            };
        }
        const written = writer.buffered().len;
        len.* += written;
        return written;
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const write = switch (operation) {
            .file_write_streaming => |write| write,
            else => unreachable,
        };
        return .{ .file_write_streaming = capture(userdata, write.file, write.header, write.data, write.splat) };
    }
};
