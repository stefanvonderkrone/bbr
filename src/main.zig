//! bbr entry point. Zig 0.16 hands `main` an `Init` carrying `gpa`, `arena`,
//! `io` (a `std.Io.Threaded`-backed runtime), `environ_map`, and args — so we do
//! not construct any of that ourselves.
//!
//! Startup chooses what to open (design §startup): a pasted PR URL, an explicit
//! `<repo> <id>`, or Startup Detection. The local step of Startup Detection
//! reads Git before the TUI starts. The TUI then shows the Detecting Frame,
//! one review Session, or the Browser.

const std = @import("std");
const bbr = @import("bbr");
const build_options = @import("build_options");
const app = @import("tui/app.zig");
const session = @import("tui/session.zig");
const persist = @import("persist/sqlite_store.zig");
const config = @import("tui/config.zig");
const TreeSitterHighlighter = @import("highlight/tree_sitter_highlighter.zig").TreeSitterHighlighter;
const grammar_cli = @import("highlight/grammar_cli.zig");
const api_cli = @import("api/cli.zig");
const completion_cli = @import("completion.zig");
const presentation = @import("tui/presentation.zig");
const buffer_mod = @import("tui/buffer.zig");
const grammar_delivery = @import("grammar_delivery").delivery;
const grammar_library_delivery = @import("highlight/grammar_library_delivery.zig");

/// Single-pass view over already-collected argv, after the global `--profile`
/// flag is filtered out. Subcommands read their arguments with `next()`.
const ArgSlice = struct {
    args: []const []const u8,
    idx: usize = 0,

    pub fn next(self: *@This()) ?[]const u8 {
        if (self.idx >= self.args.len) return null;
        defer self.idx += 1;
        return self.args[self.idx];
    }
};

pub fn main(init: std.process.Init) !void {
    var snapshot = bbr.config_source.Snapshot.load(init.gpa, init.io, init.environ_map);
    defer snapshot.deinit(init.gpa);
    var sink = bbr.diagnostics.Sink.init(init.gpa, init.io, init.environ_map);
    defer sink.deinit();
    switch (sink.setEnabled(bbr.logging_config.enabled(snapshot))) {
        .unavailable => |failure| std.debug.print("bbr: diagnostic logging unavailable: {s}\n", .{switch (failure.cause) {
            .zig => |err| @errorName(err),
            else => @tagName(failure.cause),
        }}),
        .off, .on => {},
    }
    // The CLI runs one command at a time, so its boundaries share one evidence slot.
    // The TUI gives each worker its own.
    var leaf: ?bbr.diagnostic.Leaf = null;
    const diagnostic = sink.handle(.startup, .{}).withLeaf(&leaf);
    runMain(init, snapshot, diagnostic) catch |err| switch (err) {
        error.StdoutClosed => {},
        error.Reported => exitFailure(diagnostic, err, @src()),
        else => {
            // The Zig start code printed this line and the trace when main returned the error.
            std.debug.print("error: {s}\n", .{@errorName(err)});
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            exitFailure(diagnostic, err, @src());
        },
    };
}

fn runMain(init: std.process.Init, snapshot: bbr.config_source.Snapshot, diagnostic: bbr.diagnostics.Handle) !void {
    const gpa = init.gpa;
    const auth = bbr.bitbucket.auth;

    // Collect argv so each subcommand can parse its flags and their values.
    var it = init.minimal.args.iterate();
    _ = it.next(); // executable name
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    while (it.next()) |arg| try argv.append(gpa, arg);

    var flag_profile: ?[]const u8 = null;
    var filtered: std.ArrayList([]const u8) = .empty;
    defer filtered.deinit(gpa);
    var arg_idx: usize = 0;
    while (arg_idx < argv.items.len) : (arg_idx += 1) {
        const a = argv.items[arg_idx];
        if (filtered.items.len == 0 and std.mem.eql(u8, a, "api")) {
            var api_args = ArgSlice{ .args = argv.items[arg_idx + 1 ..] };
            return api_cli.run(init, gpa, &api_args, flag_profile, diagnostic.forContext(.api, .{}));
        } else if (std.mem.eql(u8, a, "--profile")) {
            arg_idx += 1;
            if (arg_idx >= argv.items.len) {
                std.debug.print("bbr: --profile needs a value\n", .{});
                exitFailure(diagnostic.forContext(.arguments, .{}), error.MissingValue, @src());
            }
            flag_profile = argv.items[arg_idx];
        } else if (std.mem.startsWith(u8, a, "--profile=")) {
            flag_profile = a["--profile=".len..];
            if (flag_profile.?.len == 0) {
                std.debug.print("bbr: --profile needs a value\n", .{});
                exitFailure(diagnostic.forContext(.arguments, .{}), error.MissingValue, @src());
            }
        } else {
            try filtered.append(gpa, a);
        }
    }
    if (flag_profile) |p| {
        if (!auth.isValidProfileName(p)) {
            std.debug.print("bbr: invalid profile name '{s}'\n", .{p});
            exitFailure(diagnostic.forContext(.arguments, .{}), error.InvalidProfileName, @src());
        }
    }

    const first: ?[]const u8 = if (filtered.items.len > 0) filtered.items[0] else null;
    const rest_args: []const []const u8 = if (filtered.items.len > 1) filtered.items[1..] else &[_][]const u8{};
    var rest = ArgSlice{ .args = rest_args };

    if (first) |argument| {
        if (std.mem.eql(u8, argument, "--version")) return bbr.stdout.print(init.io, "bbr {s}\n", .{build_options.version});
    }

    // `demo` needs no credentials: it feeds synthetic data through the real
    // buffer/renderer so the comment UI can be exercised entirely offline.
    if (first) |f| {
        if (std.mem.eql(u8, f, "grammar")) return grammarRun(init, gpa, &rest, diagnostic.forContext(.grammar, .{}));
        if (std.mem.eql(u8, f, "demo")) {
            var loaded = config.loadSnapshot(gpa, snapshot) catch |err| return configLoadFailed(init.io, diagnostic, err, @src());
            defer loaded.deinit(gpa);
            return switch (loaded) {
                .ok => |*configuration| demoRun(init.io, gpa, init.environ_map, configuration, diagnostic),
                .invalid => |failure| reportConfigFailure(diagnostic, failure),
            };
        }
        if (std.mem.eql(u8, f, "local")) return localRun(init, gpa, &rest, snapshot, diagnostic.forContext(.session_load, .{}));
        if (std.mem.eql(u8, f, "external-edit-smoke")) {
            try requireGate(init, diagnostic, "BBR_ALLOW_PTY_SMOKE", "PTY smoke", @src());
            try app.externalEditSmoke(init.io, gpa, init.environ_map);
            std.debug.print("ok: External Edit PTY handoff, redraw, and recreated input verified\n", .{});
            return;
        }
        if (std.mem.eql(u8, f, "auth")) return authRun(init, gpa, &rest, flag_profile, diagnostic.forContext(.auth, .{}));
        if (std.mem.eql(u8, f, "login")) {
            std.debug.print("bbr: use `bbr auth login` (login lives under the auth group)\n", .{});
            exitFailure(diagnostic.forContext(.arguments, .{}), error.UnknownCommand, @src());
        }
        if (std.mem.eql(u8, f, "logout")) {
            std.debug.print("bbr: use `bbr auth logout` (logout lives under the auth group)\n", .{});
            exitFailure(diagnostic.forContext(.arguments, .{}), error.UnknownCommand, @src());
        }
        if (std.mem.eql(u8, f, "completion")) return completion_cli.run(init, gpa, &rest, diagnostic.forContext(.completion, .{}));
        // A live check refuses before it resolves a Credential, so a missing switch fails the same way with or without one.
        if (std.mem.eql(u8, f, "check-acquisition")) try requireGate(init, diagnostic, "BBR_ALLOW_LIVE_ACQUISITION_GATE", "live acquisition gate", @src());
        if (std.mem.eql(u8, f, "check-mutation") or std.mem.eql(u8, f, "check-verdict")) try requireGate(init, diagnostic, "BBR_ALLOW_LIVE_MUTATION", "destructive check", @src());
    }

    // Bad usage wins over a missing Credential, so a command parses its arguments first.
    const command = try parseRemoteCommand(init.io, init.arena.allocator(), first, &rest, diagnostic);
    var owned = auth.resolve(gpa, init.io, init.environ_map, flag_profile) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return credentialFailed(init.io, diagnostic, err, @src()),
    };
    defer owned.deinit(gpa);
    const cred = owned.credential();

    switch (command) {
        .raw_comments => |pull_request| return rawComments(init, gpa, cred, pull_request, diagnostic),
        .raw_comment => |arguments| return rawComment(init, gpa, cred, arguments, diagnostic),
        .check => |pull_request| return checkRun(init, gpa, cred, pull_request, diagnostic),
        .check_acquisition => |arguments| return checkAcquisitionRun(init, gpa, cred, arguments, diagnostic),
        .check_mutation => |pull_request| return checkMutationRun(init, gpa, cred, pull_request, diagnostic),
        .check_verdict => |pull_request| return checkVerdictRun(init, gpa, cred, pull_request, diagnostic),
        .check_blobs => |arguments| return checkBlobsRun(init, gpa, cred, arguments, diagnostic),
        .check_browser => |repo| return checkBrowserRun(init, gpa, cred, repo, diagnostic),
        .detect => |input| return detectRun(init, gpa, cred, input, diagnostic),
        .open => |input| {
            var loaded = config.loadSnapshot(gpa, snapshot) catch |err| return configLoadFailed(init.io, diagnostic, err, @src());
            defer loaded.deinit(gpa);
            switch (loaded) {
                .ok => |*configuration| try openTui(init, gpa, cred, input, configuration, diagnostic),
                .invalid => |failure| reportConfigFailure(diagnostic, failure),
            }
        },
    }
}

const PullRequestArguments = struct { repo: []const u8, id: u64 };

const BlobFixtureClass = enum { text, empty, binary, @"path-special", executable, link };

const BlobFixture = struct {
    class: BlobFixtureClass,
    side: enum { old, new },
    path: []const u8,
    attributes: []const []const u8,
    /// The attribute list as the user wrote it, or `-` for none.
    expected_attributes: []const u8,
};

/// A command that reads the Credential, with arguments that are already valid.
const RemoteCommand = union(enum) {
    /// Debug aids: dump raw comment JSON (no parsing).
    raw_comments: PullRequestArguments,
    raw_comment: struct { pull_request: PullRequestArguments, comment_id: u64 },
    /// Live smoke test: fetch + print, no TUI (scriptable, exits non-zero on failure).
    check: PullRequestArguments,
    check_acquisition: struct { repo: []const u8, ids: []const u64 },
    check_mutation: PullRequestArguments,
    check_verdict: PullRequestArguments,
    check_blobs: struct { pull_request: PullRequestArguments, fixtures: []const BlobFixture },
    /// Live Browser list shape check, optionally on one Repository.
    check_browser: ?[]const u8,
    /// Print the Startup Detection outcome without the TUI.
    detect: bbr.startup.Input,
    /// A URL, an explicit `<repo> <id>`, a bare `<repo>` (detect within it), or nothing (detect, else the Browser).
    open: bbr.startup.Input,
};

/// Parses the arguments of a command that reads the Credential. Bad usage, also an argument
/// after the known ones, prints the usage text and fails the command.
fn parseRemoteCommand(io: std.Io, arena: std.mem.Allocator, first: ?[]const u8, it: *ArgSlice, diagnostic: bbr.diagnostics.Handle) error{ Reported, OutOfMemory }!RemoteCommand {
    const command = try parseRemoteArguments(io, arena, first, it, diagnostic);
    if (it.next() != null) return invalidUsage(io, diagnostic, error.UnexpectedArgument, @src());
    return command;
}

fn parseRemoteArguments(io: std.Io, arena: std.mem.Allocator, first: ?[]const u8, it: *ArgSlice, diagnostic: bbr.diagnostics.Handle) error{ Reported, OutOfMemory }!RemoteCommand {
    const Name = enum { @"raw-comments", @"raw-comment", check, @"check-acquisition", @"check-mutation", @"check-verdict", @"check-blobs", @"check-browser", detect };
    const f = first orelse return .{ .open = .{} };
    const name = std.meta.stringToEnum(Name, f) orelse {
        if (looksLikeUrl(f)) return .{ .open = .{ .url = f } };
        const second = it.next() orelse return .{ .open = .{ .repo_slug = f } };
        return .{ .open = .{ .repo_slug = f, .id = try parseId(io, second, diagnostic) } };
    };
    return switch (name) {
        .@"raw-comments" => .{ .raw_comments = try parsePullRequest(io, it, diagnostic) },
        .@"raw-comment" => .{ .raw_comment = .{
            .pull_request = try parsePullRequest(io, it, diagnostic),
            .comment_id = try parseId(io, try nextArgument(io, it, diagnostic), diagnostic),
        } },
        .check => .{ .check = try parsePullRequest(io, it, diagnostic) },
        .@"check-acquisition" => {
            const repo = try nextArgument(io, it, diagnostic);
            var ids: std.ArrayList(u64) = .empty;
            while (it.next()) |id| try ids.append(arena, try parseId(io, id, diagnostic));
            if (ids.items.len == 0) return invalidUsage(io, diagnostic, error.MissingRequired, @src());
            return .{ .check_acquisition = .{ .repo = repo, .ids = ids.items } };
        },
        .@"check-mutation" => .{ .check_mutation = try parsePullRequest(io, it, diagnostic) },
        .@"check-verdict" => .{ .check_verdict = try parsePullRequest(io, it, diagnostic) },
        .@"check-blobs" => .{ .check_blobs = .{
            .pull_request = try parsePullRequest(io, it, diagnostic),
            .fixtures = try parseBlobFixtures(io, arena, it, diagnostic),
        } },
        .@"check-browser" => .{ .check_browser = it.next() },
        .detect => .{ .detect = if (it.next()) |repo| .{ .repo_slug = repo } else .{} },
    };
}

fn nextArgument(io: std.Io, it: *ArgSlice, diagnostic: bbr.diagnostics.Handle) error{Reported}![]const u8 {
    return it.next() orelse invalidUsage(io, diagnostic, error.MissingRequired, @src());
}

fn parseId(io: std.Io, argument: []const u8, diagnostic: bbr.diagnostics.Handle) error{Reported}!u64 {
    return std.fmt.parseInt(u64, argument, 10) catch |err| invalidUsage(io, diagnostic, err, @src());
}

fn parsePullRequest(io: std.Io, it: *ArgSlice, diagnostic: bbr.diagnostics.Handle) error{Reported}!PullRequestArguments {
    const repo = try nextArgument(io, it, diagnostic);
    return .{ .repo = repo, .id = try parseId(io, try nextArgument(io, it, diagnostic), diagnostic) };
}

/// Parses each `<class> <old|new> <path> <attrs|->` group of `check-blobs`.
fn parseBlobFixtures(io: std.Io, arena: std.mem.Allocator, it: *ArgSlice, diagnostic: bbr.diagnostics.Handle) error{ Reported, OutOfMemory }![]const BlobFixture {
    var fixtures: std.ArrayList(BlobFixture) = .empty;
    var supplied: std.EnumSet(BlobFixtureClass) = .initEmpty();
    while (it.next()) |class_name| {
        const side_name = try nextArgument(io, it, diagnostic);
        const path = try nextArgument(io, it, diagnostic);
        const expected_attributes = try nextArgument(io, it, diagnostic);
        const class = std.meta.stringToEnum(BlobFixtureClass, class_name) orelse return invalidUsage(io, diagnostic, error.UnknownBlobFixtureClass, @src());
        if (supplied.contains(class)) return invalidUsage(io, diagnostic, error.DuplicateBlobFixtureClass, @src());
        supplied.insert(class);
        const side = std.meta.stringToEnum(@FieldType(BlobFixture, "side"), side_name) orelse return invalidUsage(io, diagnostic, error.InvalidBlobFixtureSide, @src());
        var attributes: std.ArrayList([]const u8) = .empty;
        if (!std.mem.eql(u8, expected_attributes, "-")) {
            var values = std.mem.splitScalar(u8, expected_attributes, ',');
            while (values.next()) |attribute| {
                if (attribute.len == 0) return invalidUsage(io, diagnostic, error.InvalidBlobFixtureAttributes, @src());
                try attributes.append(arena, attribute);
            }
        }
        try fixtures.append(arena, .{
            .class = class,
            .side = side,
            .path = path,
            .attributes = attributes.items,
            .expected_attributes = expected_attributes,
        });
    }
    return fixtures.items;
}

/// The boundary of `bbr grammar`: it prints and records each failure of the command once.
fn grammarRun(init: std.process.Init, gpa: std.mem.Allocator, it: anytype, diagnostic: bbr.diagnostics.Handle) !void {
    grammarCommand(init, gpa, it, diagnostic) catch |err| switch (err) {
        error.StdoutClosed, error.Reported => return err,
        else => return bbr.cli_failure.fail(init.io, diagnostic, .execute, .{ .zig = err }, @src(), std.Io.Writer.print, .{ "bbr grammar: {s}\n", .{@errorName(err)} }),
    };
}

fn grammarCommand(init: std.process.Init, gpa: std.mem.Allocator, it: anytype, diagnostic: bbr.diagnostics.Handle) !void {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    while (it.next()) |arg| try args.append(gpa, arg);

    const needs_confirmation = args.items.len > 0 and
        (std.mem.eql(u8, args.items[0], "install") or std.mem.eql(u8, args.items[0], "update")) and
        !containsTrustArgument(args.items);
    var interactive_digest: ?[32]u8 = null;
    if (needs_confirmation) {
        const path_index: usize = if (std.mem.eql(u8, args.items[0], "update")) 2 else 1;
        if (args.items.len <= path_index) return invalidUsage(init.io, diagnostic, error.MissingRequired, @src());
        var previewed_digest: [32]u8 = undefined;
        try bbr.stdout.write(init.io, writeTrustQuestion, .{ gpa, init.io, args.items[path_index], &previewed_digest, diagnostic });
        var buffer: [16]u8 = undefined;
        var stdin = std.Io.File.stdin().reader(init.io, &buffer);
        const answer = (try stdin.interface.takeDelimiter('\n')) orelse "";
        const approved = std.ascii.eqlIgnoreCase(std.mem.trim(u8, answer, " \t\r"), "y") or
            std.ascii.eqlIgnoreCase(std.mem.trim(u8, answer, " \t\r"), "yes");
        if (approved) interactive_digest = previewed_digest;
    }
    try bbr.stdout.write(init.io, runGrammar, .{ gpa, init.io, init.environ_map, args.items, interactive_digest, diagnostic });
}

fn writeTrustQuestion(writer: *std.Io.Writer, gpa: std.mem.Allocator, io: std.Io, path: []const u8, digest: *[32]u8, diagnostic: bbr.diagnostics.Handle) !void {
    digest.* = try grammar_cli.writeCandidateReport(gpa, io, path, writer, diagnostic);
    try writer.writeAll("Trust this exact bundle? [y/N] ");
}

fn runGrammar(writer: *std.Io.Writer, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8, interactive_digest: ?[32]u8, diagnostic: bbr.diagnostics.Handle) !void {
    return grammar_cli.run(gpa, io, env, args, interactive_digest, writer, diagnostic);
}

fn containsTrustArgument(args: []const []const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg, "--trust-sha256")) return true;
    return false;
}

/// Run the local step of Startup Detection and hand off to the TUI. One
/// StdHttpClient serves every remote worker so its connection pool lives for
/// the TUI.
fn openTui(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, input: bbr.startup.Input, configuration: *const config.Configuration, diagnostic: bbr.diagnostics.Handle) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var git = bbr.git.ShellGitClient.init(gpa, init.io, init.environ_map);
    git.diagnostic = diagnostic;

    var client = bbr.http.StdHttpClient.init(std.heap.page_allocator, init.io);
    defer client.deinit();
    try client.initDefaultProxies(a, init.environ_map);
    const bb = bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic);

    // The arena outlives `app.run`, so the Start strings stay valid.
    const start = bbr.startup.start(a, git.gitClient(), cred.workspace, input, diagnostic) catch |err| {
        _ = diagnostic.failure(.execute, .{ .zig = err }, @src());
        std.debug.print("bbr: could not resolve a PR to open: {s}\n", .{@errorName(err)});
        return;
    };

    // Global-tier pending-review store (design §11): opened once, lives until exit.
    var store = openStore(gpa, init.io, init.environ_map, diagnostic);
    defer store.deinit();
    var lock_dir = try openSubmissionLockDir(gpa, init.io, init.environ_map);
    defer lock_dir.close(init.io);
    var os_locks = bbr.review.OsSubmissionLocks.init(gpa, init.io, lock_dir);
    defer os_locks.deinit();
    var grammar_store: ?grammar_cli.Store = grammar_cli.Store.open(gpa, init.io, init.environ_map) catch |err| switch (err) {
        error.NoDataHome => null,
        else => return err,
    };
    defer if (grammar_store) |*grammar_data_store| grammar_data_store.deinit();
    if (grammar_store) |*grammar_data_store| grammar_data_store.diagnostic_handle = diagnostic.forContext(.grammar, .{});
    var grammar_registry: ?@import("highlight/user_grammar.zig").Registry = null;
    defer if (grammar_registry) |*registry| registry.deinit();
    if (grammar_store) |*grammar_data_store| {
        const grammar_entries = try grammar_data_store.registryEntries(a);
        const grammar_overrides = try grammar_cli.loadOverrides(a, init.io, init.environ_map);
        try grammar_data_store.validateOverrideNames(grammar_overrides);
        grammar_registry = try @import("highlight/user_grammar.zig").Registry.init(gpa, init.io, grammar_entries, grammar_overrides, grammar_cli.bbr_identity, diagnostic.forContext(.grammar, .{}));
    }
    var libraries = if (grammar_delivery == .embedded) try grammar_library_delivery.init(gpa, a, init.io, init.environ_map, diagnostic) else {};
    defer if (grammar_delivery == .embedded) libraries.deinit();
    var tree_sitter_highlighter = TreeSitterHighlighter.init(gpa, init.io, if (grammar_registry) |*registry| registry else null, if (grammar_delivery == .embedded) &libraries else null, diagnostic.forContext(.highlighting, .{}));
    defer tree_sitter_highlighter.deinit();
    const summary_cache_path = try summaryCachePath(gpa, init.environ_map);
    defer if (summary_cache_path) |path| gpa.free(path);

    try app.run(.{
        .diagnostic = diagnostic,
        .io = init.io,
        .gpa = gpa,
        .env_map = init.environ_map,
        .bitbucket = bb,
        .start = .{ .remote = start },
        .store = store.store(),
        .file_reads = store.fileReadStore(),
        .theme = configuration.theme,
        .keymap = configuration.keymap.keymap(),
        .highlighter = tree_sitter_highlighter.highlighter(),
        .highlight_max_file_bytes = configuration.highlight_max_file_bytes,
        .file_cache_enabled = configuration.file_cache_enabled,
        .inactive_file_cache_max_bytes = configuration.inactive_file_cache_max_bytes,
        .comments_collapsed_rows = configuration.comments_collapsed_rows,
        .mouse_enabled = configuration.mouse_enabled,
        .mouse_vertical_scroll_rows = configuration.mouse_vertical_scroll_rows,
        .external_edit_max_bytes = configuration.external_edit_max_bytes,
        .submission_locks = os_locks.locks(),
        .summary_cache_path = summary_cache_path,
        .grammar_libraries = if (grammar_delivery == .embedded) &libraries else null,
    }, null);
}

fn localRun(init: std.process.Init, gpa: std.mem.Allocator, it: anytype, snapshot: bbr.config_source.Snapshot, diagnostic: bbr.diagnostics.Handle) anyerror!void {
    const base_input = it.next();
    const source_input = it.next();
    if (it.next() != null) return invalidUsage(init.io, diagnostic, error.UnexpectedArgument, @src());

    var loaded = config.loadSnapshot(gpa, snapshot) catch |err| return configLoadFailed(init.io, diagnostic, err, @src());
    defer loaded.deinit(gpa);
    const configuration = switch (loaded) {
        .ok => |*value| value,
        .invalid => |failure| return reportConfigFailure(diagnostic, failure),
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var git = bbr.git.ShellGitClient.init(gpa, init.io, init.environ_map);
    git.diagnostic = diagnostic;
    const client = git.gitClient();
    const source_name = if (source_input) |value| value else client.currentBranch(a) catch |err| {
        _ = diagnostic.failure(.execute, .{ .zig = err }, @src());
        std.debug.print("bbr local: cannot determine SourceRef: {s}\n", .{@errorName(err)});
        return;
    };
    const source = client.resolveRef(a, source_name) catch |err| {
        _ = diagnostic.failure(.execute, .{ .zig = err }, @src());
        std.debug.print("bbr local: cannot resolve SourceRef '{s}': {s}\n", .{ source_name, @errorName(err) });
        return;
    };
    const base_name = if (base_input) |value| value else client.defaultBaseRef(a, source.canonical) catch |err| {
        _ = diagnostic.failure(.execute, .{ .zig = err }, @src());
        std.debug.print("bbr local: no default BaseRef ({s}); pass one explicitly\n", .{@errorName(err)});
        return;
    };
    const base = client.resolveRef(a, base_name) catch |err| {
        _ = diagnostic.failure(.execute, .{ .zig = err }, @src());
        std.debug.print("bbr local: cannot resolve BaseRef '{s}': {s}\n", .{ base_name, @errorName(err) });
        return;
    };
    const common_dir = client.commonDir(a) catch |err| {
        _ = diagnostic.failure(.execute, .{ .zig = err }, @src());
        std.debug.print("bbr local: cannot identify repository: {s}\n", .{@errorName(err)});
        return;
    };

    var store = openStore(gpa, init.io, init.environ_map, diagnostic);
    defer store.deinit();
    const common_alias = try std.fmt.allocPrint(a, "common:{s}", .{common_dir});
    var aliases: [2][]const u8 = undefined;
    var alias_count: usize = 0;
    if (client.repositoryRemote(a, source.canonical)) |remote| {
        aliases[alias_count] = try std.fmt.allocPrint(a, "remote:{s}", .{remote});
        alias_count += 1;
    } else |err| switch (err) {
        error.NoRemote => {},
        else => _ = diagnostic.forContext(.git, .{}).failure(.read, .{ .zig = err }, @src()),
    }
    aliases[alias_count] = common_alias;
    alias_count += 1;
    const repository_id = store.store().resolveRepository(aliases[0..alias_count]) catch |err| switch (err) {
        error.Reported => {
            std.debug.print("bbr local: cannot resolve repository identity\n", .{});
            return;
        },
        else => {
            _ = diagnostic.failure(.execute, .{ .zig = err }, @src());
            std.debug.print("bbr local: cannot resolve repository identity: {s}\n", .{@errorName(err)});
            return;
        },
    };
    const key = presentation.OwnedReviewIdentity.initLocal(repository_id, base.canonical, source.canonical) catch |err| {
        _ = diagnostic.failure(.prepare, .{ .zig = err }, @src());
        std.debug.print("bbr local: Ref name is too long\n", .{});
        return;
    };

    var grammar_store: ?grammar_cli.Store = grammar_cli.Store.open(gpa, init.io, init.environ_map) catch |err| switch (err) {
        error.NoDataHome => null,
        else => return @as(anyerror!void, err),
    };
    defer if (grammar_store) |*grammar_data_store| grammar_data_store.deinit();
    if (grammar_store) |*grammar_data_store| grammar_data_store.diagnostic_handle = diagnostic.forContext(.grammar, .{});
    var grammar_registry: ?@import("highlight/user_grammar.zig").Registry = null;
    defer if (grammar_registry) |*registry| registry.deinit();
    if (grammar_store) |*grammar_data_store| {
        const grammar_entries = try grammar_data_store.registryEntries(a);
        const grammar_overrides = try grammar_cli.loadOverrides(a, init.io, init.environ_map);
        try grammar_data_store.validateOverrideNames(grammar_overrides);
        grammar_registry = try @import("highlight/user_grammar.zig").Registry.init(gpa, init.io, grammar_entries, grammar_overrides, grammar_cli.bbr_identity, diagnostic.forContext(.grammar, .{}));
    }
    var libraries = if (grammar_delivery == .embedded) try grammar_library_delivery.init(gpa, a, init.io, init.environ_map, diagnostic) else {};
    defer if (grammar_delivery == .embedded) libraries.deinit();
    var tree_sitter_highlighter = TreeSitterHighlighter.init(gpa, init.io, if (grammar_registry) |*registry| registry else null, if (grammar_delivery == .embedded) &libraries else null, diagnostic.forContext(.highlighting, .{}));
    defer tree_sitter_highlighter.deinit();
    try app.run(.{
        .diagnostic = diagnostic,
        .io = init.io,
        .gpa = gpa,
        .env_map = init.environ_map,
        .start = .{ .review = key },
        .store = store.store(),
        .file_reads = store.fileReadStore(),
        .theme = configuration.theme,
        .keymap = configuration.keymap.keymap(),
        .highlighter = tree_sitter_highlighter.highlighter(),
        .highlight_max_file_bytes = configuration.highlight_max_file_bytes,
        .file_cache_enabled = configuration.file_cache_enabled,
        .inactive_file_cache_max_bytes = configuration.inactive_file_cache_max_bytes,
        .comments_collapsed_rows = configuration.comments_collapsed_rows,
        .mouse_enabled = configuration.mouse_enabled,
        .mouse_vertical_scroll_rows = configuration.mouse_vertical_scroll_rows,
        .external_edit_max_bytes = configuration.external_edit_max_bytes,
        .online = false,
        .grammar_libraries = if (grammar_delivery == .embedded) &libraries else null,
    }, null);
}

/// Open the pending-review store at `<state home>/bbr/pending.db`, creating the
/// directory. Falls back to an in-memory (non-durable) store when no state home
/// resolves or the file can't be prepared, so the reviewer can still author this session.
fn openStore(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, diagnostic: bbr.diagnostics.Handle) persist.SqliteStore {
    if (statePath(gpa, io, env_map)) |path| {
        defer gpa.free(path);
        if (persist.SqliteStore.openDiagnostic(path, diagnostic.forContext(.persistence, .{}))) |s| {
            return s;
        } else |err| switch (err) {
            // The SQLite seam recorded the result code. The error name says nothing more.
            error.Reported => std.debug.print("bbr: could not open {s}; " ++ not_persisted ++ "\n", .{path}),
            else => {
                _ = diagnostic.forContext(.persistence, .{}).failure(.open, .{ .zig = err }, @src());
                std.debug.print("bbr: could not open {s} ({s}); " ++ not_persisted ++ "\n", .{ path, @errorName(err) });
            },
        }
    } else |err| switch (err) {
        error.NoStateHome => std.debug.print("bbr: no state home resolves; " ++ not_persisted ++ "\n", .{}),
        else => {
            _ = diagnostic.forContext(.persistence, .{}).failure(.prepare, .{ .zig = err }, @src());
            std.debug.print("bbr: could not prepare the state directory ({s}); " ++ not_persisted ++ "\n", .{@errorName(err)});
        },
    }
    return memoryStore(diagnostic);
}

const not_persisted = "drafts and File read state won't persist this session";

fn memoryStore(diagnostic: bbr.diagnostics.Handle) persist.SqliteStore {
    return persist.SqliteStore.openDiagnostic(":memory:", diagnostic.forContext(.persistence, .{})) catch |err| {
        _ = diagnostic.forContext(.persistence, .{}).failure(.open, .{ .zig = err }, @src());
        @panic("sqlite :memory: open failed");
    };
}

/// Build the state DB path, creating `<state home>/bbr`. Caller frees.
fn statePath(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) ![:0]u8 {
    const base = (try bbr.xdg.stateHome(gpa, env_map)) orelse return error.NoStateHome;
    defer gpa.free(base);
    const dir = try std.fmt.allocPrint(gpa, "{s}/bbr", .{base});
    defer gpa.free(dir);
    var d = try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{});
    d.close(io);
    return std.fmt.allocPrintSentinel(gpa, "{s}/pending.db", .{dir}, 0);
}

/// `<state home>/bbr/browser-cache.json`, or null without a state home. The
/// save worker creates the directory. Caller frees.
fn summaryCachePath(gpa: std.mem.Allocator, env_map: *std.process.Environ.Map) !?[]u8 {
    const base = (try bbr.xdg.stateHome(gpa, env_map)) orelse return null;
    defer gpa.free(base);
    return try std.fmt.allocPrint(gpa, "{s}/bbr/browser-cache.json", .{base});
}

fn openSubmissionLockDir(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) !std.Io.Dir {
    const base = (try bbr.xdg.stateHome(gpa, env_map)) orelse return error.NoStateHome;
    defer gpa.free(base);
    const path = try std.fmt.allocPrint(gpa, "{s}/bbr/submission-locks", .{base});
    defer gpa.free(path);
    return std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
}

fn looksLikeUrl(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "http://") or
        std.mem.startsWith(u8, s, "https://") or
        std.mem.indexOf(u8, s, "bitbucket.org") != null;
}

fn rawComments(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, pull_request: PullRequestArguments, diagnostic: bbr.diagnostics.Handle) !void {
    var client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);
    const bb = bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic);

    const raw = try bb.getCommentsRaw(gpa, pull_request.repo, pull_request.id);
    defer gpa.free(raw);
    std.debug.print("{s}\n", .{raw});
}

fn rawComment(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, arguments: @FieldType(RemoteCommand, "raw_comment"), diagnostic: bbr.diagnostics.Handle) !void {
    var client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);
    const bb = bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic);

    const raw = try bb.getCommentRaw(gpa, arguments.pull_request.repo, arguments.pull_request.id, arguments.comment_id);
    defer gpa.free(raw);
    std.debug.print("{s}\n", .{raw});
}

fn checkRun(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, pull_request: PullRequestArguments, diagnostic: bbr.diagnostics.Handle) !void {
    const repo = pull_request.repo;
    const id = pull_request.id;

    var client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);
    const bb = bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic);

    const pr = try bb.getPullRequest(gpa, repo, id);
    defer bbr.bitbucket.deinitPullRequest(gpa, pr);

    std.debug.print(
        "ok: fetched PR from Bitbucket\n#{d} [{s}] {s}\n  author: {s}\n  {s} -> {s}\n",
        .{ pr.id, pr.state, pr.title, pr.author_display_name, pr.source_branch, pr.destination_branch },
    );

    // Also fetch comments and summarize, so a real run confirms the live JSON
    // shape parses (esp. the inline/outdated fields we couldn't verify offline).
    var carena = std.heap.ArenaAllocator.init(gpa);
    defer carena.deinit();
    const comments = try bb.getComments(carena.allocator(), repo, id, .{
        .source = pr.source_commit,
        .destination = pr.destination_commit,
    });
    const threads = try bbr.review.buildThreads(carena.allocator(), comments);

    var inline_n: usize = 0;
    var resolved_n: usize = 0;
    var outdated_n: usize = 0;
    for (threads) |t| {
        if (t.isInline()) inline_n += 1;
        if (t.resolved) resolved_n += 1;
        if (t.root.state == .outdated) outdated_n += 1;
    }
    std.debug.print(
        "  comments: {d} in {d} threads ({d} inline, {d} resolved, {d} outdated)\n",
        .{ comments.len, threads.len, inline_n, resolved_n, outdated_n },
    );
    if (threads.len > 0) {
        const t = threads[0];
        const anc: []const u8 = if (t.root.anchor) |x| x.path else "(PR-level)";
        std.debug.print("  first thread: {s} on {s} — \"{s}\" (+{d} replies)\n", .{
            t.root.author, anc, firstLine(t.root.body), t.replies.len,
        });
    }
}

fn checkAcquisitionRun(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, arguments: @FieldType(RemoteCommand, "check_acquisition"), diagnostic: bbr.diagnostics.Handle) !void {
    const repo = arguments.repo;
    for (arguments.ids) |id| {
        var sequential: [10]u64 = undefined;
        var bounded: [10]u64 = undefined;
        var failures: usize = 0;
        var rate_limited: usize = 0;
        var max_connections: usize = 0;
        for (0..10) |sample_index| {
            sequential[sample_index] = acquisitionSample(init, gpa, cred, repo, id, false, &failures, &rate_limited, &max_connections, diagnostic);
            bounded[sample_index] = acquisitionSample(init, gpa, cred, repo, id, true, &failures, &rate_limited, &max_connections, diagnostic);
        }
        std.mem.sort(u64, &sequential, {}, std.sort.asc(u64));
        std.mem.sort(u64, &bounded, {}, std.sort.asc(u64));
        const sequential_median = (sequential[4] + sequential[5]) / 2;
        const bounded_median = (bounded[4] + bounded[5]) / 2;
        const reduction = if (sequential_median == 0) 0 else (sequential_median -| bounded_median) * 100 / sequential_median;
        std.debug.print("PullRequest {d}: sequential={d}ms bounded={d}ms reduction={d}% connections={d} failures={d} rate-limited={d}\n", .{
            id, sequential_median, bounded_median, reduction, max_connections, failures, rate_limited,
        });
        if (reduction < 30 or max_connections > 2 or failures != 0 or rate_limited != 0) return error.AcquisitionGateFailed;
    }
}

fn acquisitionSample(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, repo: []const u8, id: u64, bounded: bool, failures: *usize, rate_limited: *usize, max_connections: *usize, diagnostic: bbr.diagnostics.Handle) u64 {
    return runAcquisitionSample(init, gpa, cred, repo, id, bounded, failures, rate_limited, max_connections, diagnostic) catch |err| {
        _ = diagnostic.forContext(.session_load, .{}).failure(.execute, .{ .zig = err }, @src());
        return 0;
    };
}

fn runAcquisitionSample(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, repo: []const u8, id: u64, bounded: bool, failures: *usize, rate_limited: *usize, max_connections: *usize, diagnostic: bbr.diagnostics.Handle) !u64 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var transport = bbr.http.StdHttpClient.init(std.heap.page_allocator, init.io);
    defer transport.deinit();
    transport.enableConnectionCountTracking();
    try transport.initDefaultProxies(arena.allocator(), init.environ_map);
    const bb = bbr.bitbucket.Client.init(transport.httpClient(), cred).withDiagnostics(diagnostic);
    const start = std.Io.Clock.awake.now(init.io);
    const loaded = if (bounded)
        session.loadWith(init.io, std.heap.page_allocator, bb, repo, id)
    else
        session.loadSequentialWith(std.heap.page_allocator, bb, repo, id);
    const candidate = loaded catch |err| {
        failures.* += 1;
        switch (err) {
            error.RateLimited => rate_limited.* += 1,
            else => {},
        }
        return @as(anyerror!u64, err);
    };
    defer candidate.destroy();
    max_connections.* = @max(max_connections.*, transport.maxConnectionCount());
    return @intCast(@divFloor(start.untilNow(init.io, .awake).toNanoseconds(), std.time.ns_per_ms));
}

fn checkBrowserRun(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, repo: ?[]const u8, diagnostic: bbr.diagnostics.Handle) !void {
    var client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);
    const bb = bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic);
    const shape = try bb.checkBrowserShape(gpa, repo);
    defer shape.deinit(gpa);
    try bbr.stdout.write(init.io, printBrowserShape, .{shape});
    if (shape.missing != null) return error.MissingBrowserField;
}

/// Print the `bbr check-browser` report. `checkBrowserRun` fails after the
/// report when a required field is missing.
fn printBrowserShape(writer: *std.Io.Writer, shape: bbr.bitbucket.BrowserShape) !void {
    if (shape.missing) |missing| return writer.print("missing: {s} {s}\n", .{ @tagName(missing.list), missing.field });
    try writer.print("ok: {d} Repositories\n{s}: {d} open PullRequests\n", .{ shape.repositories, shape.repository, shape.pull_requests });
    try writer.print("participants: {d} seen with approved and state, {d} approvals, {d} changes requested\n", .{
        shape.participants, shape.approvals, shape.changes_requested,
    });
    if (shape.participants == 0) try writer.writeAll("note: no participant seen, so the participant fields are unproven\n");
}

fn checkMutationRun(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, pull_request: PullRequestArguments, diagnostic: bbr.diagnostics.Handle) !void {
    const repo = pull_request.repo;
    const pull_request_id = pull_request.id;

    var client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);
    const bb = bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic);
    const author_uuid = try bb.getAuthenticatedAccountUuid(gpa);
    defer gpa.free(author_uuid);

    var nonce_bytes: [8]u8 = undefined;
    try init.io.randomSecure(&nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .native);
    const created_body = try std.fmt.allocPrint(gpa, "bbr-m16-live-check-{x}-created", .{nonce});
    defer gpa.free(created_body);
    const updated_body = try std.fmt.allocPrint(gpa, "bbr-m16-live-check-{x}-updated", .{nonce});
    defer gpa.free(updated_body);

    const comment_id = try bb.createComment(gpa, repo, pull_request_id, .{ .body = created_body, .scope = .review });
    var cleanup_needed = true;
    defer if (cleanup_needed) bb.deleteComment(gpa, repo, pull_request_id, comment_id) catch |err| {
        _ = diagnostic.forContext(.mutation, .{}).failure(.cleanup, .{ .zig = err }, @src());
    };

    try verifyLiveComment(gpa, bb, repo, pull_request_id, comment_id, author_uuid, created_body);
    try bb.updateComment(gpa, repo, pull_request_id, comment_id, updated_body);
    try verifyLiveComment(gpa, bb, repo, pull_request_id, comment_id, author_uuid, updated_body);
    try bb.deleteComment(gpa, repo, pull_request_id, comment_id);
    cleanup_needed = false;
    try verifyLiveCommentDeleted(gpa, bb, repo, pull_request_id, comment_id, author_uuid);
    std.debug.print("ok: created, fetched, body-updated, and deleted disposable Comment #{d}\n", .{comment_id});
}

fn checkVerdictRun(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, pull_request: PullRequestArguments, diagnostic: bbr.diagnostics.Handle) !void {
    var transport = bbr.http.StdHttpClient.init(gpa, init.io);
    defer transport.deinit();
    try transport.initDefaultProxies(init.arena.allocator(), init.environ_map);
    try checkVerdict(init.io, gpa, bbr.bitbucket.Client.init(transport.httpClient(), cred).withDiagnostics(diagnostic), pull_request.repo, pull_request.id, diagnostic);
}

fn checkVerdict(io: std.Io, gpa: std.mem.Allocator, bb: bbr.bitbucket.Client, repo: []const u8, pull_request_id: u64, diagnostic: bbr.diagnostics.Handle) !void {
    const account_uuid = try bb.getAuthenticatedAccountUuid(gpa);
    defer gpa.free(account_uuid);
    const initial_pull_request = try bb.getPullRequest(gpa, repo, pull_request_id);
    defer bbr.bitbucket.deinitPullRequest(gpa, initial_pull_request);
    if (std.mem.eql(u8, account_uuid, initial_pull_request.author_uuid)) return verdictChangeFailed(io, diagnostic, .pull_request_author, error.ReviewerVerdictChangeFailed, @src());

    const initial = initial_pull_request.reviewerVerdict(account_uuid);
    const target: bbr.bitbucket.ReviewerVerdict = if (initial == .approved) .changes_requested else .approved;
    var restored = false;
    defer if (!restored) {
        if (restoreReviewerVerdict(gpa, bb, repo, pull_request_id, account_uuid, initial)) |result| {
            if (!verdictChangeSucceeded(result)) _ = diagnostic.forContext(.verdict, .{}).failure(.cleanup, .{ .zig = verdictChangeCause(result, error.ReviewerVerdictRestoreFailed) }, @src());
        } else |err| {
            _ = diagnostic.forContext(.verdict, .{}).failure(.cleanup, .{ .zig = err }, @src());
        }
    };

    const changed = try bb.changeReviewerVerdict(gpa, repo, pull_request_id, initial_pull_request.source_commit, account_uuid, target);
    if (!verdictChangeSucceeded(changed)) return verdictChangeFailed(io, diagnostic, changed, error.ReviewerVerdictChangeFailed, @src());
    const restore_result = try restoreReviewerVerdict(gpa, bb, repo, pull_request_id, account_uuid, initial);
    if (!verdictChangeSucceeded(restore_result)) return verdictChangeFailed(io, diagnostic, restore_result, error.ReviewerVerdictRestoreFailed, @src());
    restored = true;
    std.debug.print("ok: changed Reviewer Verdict from {s} to {s} and restored it\n", .{ @tagName(initial), @tagName(target) });
}

fn restoreReviewerVerdict(
    gpa: std.mem.Allocator,
    bb: bbr.bitbucket.Client,
    repo: []const u8,
    pull_request_id: u64,
    account_uuid: []const u8,
    target: bbr.bitbucket.ReviewerVerdict,
) !bbr.bitbucket.ReviewerVerdictChangeResult {
    const current = try bb.getPullRequest(gpa, repo, pull_request_id);
    defer bbr.bitbucket.deinitPullRequest(gpa, current);
    return bb.changeReviewerVerdict(gpa, repo, pull_request_id, current.source_commit, account_uuid, target);
}

/// The cause that a failed change result names, else `failure`.
fn verdictChangeCause(result: bbr.bitbucket.ReviewerVerdictChangeResult, failure: anyerror) anyerror {
    return switch (result) {
        .pull_request_author => error.PullRequestAuthorCannotSetReviewerVerdict,
        .api_error => |err| err,
        .unresolved => |err| err orelse failure,
        .success, .reconciled_success, .stale_source_commit => failure,
    };
}

/// Shows a failed change with the cause that its result names, and records that cause once.
fn verdictChangeFailed(io: std.Io, diagnostic: bbr.diagnostics.Handle, result: bbr.bitbucket.ReviewerVerdictChangeResult, failure: anyerror, comptime source: std.builtin.SourceLocation) error{Reported} {
    const cause = verdictChangeCause(result, failure);
    return bbr.cli_failure.fail(io, diagnostic.forContext(.verdict, .{}), if (result == .pull_request_author) .validate else .execute, .{ .zig = cause }, source, std.Io.Writer.print, .{ "bbr: {s} ({s})\n", .{ @errorName(failure), @errorName(cause) } });
}

fn verdictChangeSucceeded(result: bbr.bitbucket.ReviewerVerdictChangeResult) bool {
    return switch (result) {
        .success, .reconciled_success => true,
        else => false,
    };
}

fn checkBlobsRun(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, arguments: @FieldType(RemoteCommand, "check_blobs"), diagnostic: bbr.diagnostics.Handle) !void {
    const repo = arguments.pull_request.repo;
    var client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);
    const bb = bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic);
    const pull_request = try bb.getPullRequest(gpa, repo, arguments.pull_request.id);
    defer bbr.bitbucket.deinitPullRequest(gpa, pull_request);

    var supplied: std.EnumSet(BlobFixtureClass) = .initEmpty();
    for (arguments.fixtures) |fixture| {
        supplied.insert(fixture.class);
        const commit = switch (fixture.side) {
            .old => pull_request.destination_commit,
            .new => pull_request.source_commit,
        };
        const raw_len = try bb.checkFileBlob(gpa, repo, commit, fixture.path, fixture.attributes);
        if (fixture.class == .empty and raw_len != 0) return error.BlobExpectedEmpty;
        std.debug.print("ok: {s} {s} {s} commit={s} type=commit_file size={d} attributes={s} raw={d}\n", .{
            @tagName(fixture.class), @tagName(fixture.side), fixture.path, commit, raw_len, fixture.expected_attributes, raw_len,
        });
    }

    for (std.enums.values(BlobFixtureClass)) |class| {
        if (!supplied.contains(class)) std.debug.print("skipped: blob fixture class {s} was not supplied\n", .{@tagName(class)});
    }
}

fn verifyLiveComment(
    gpa: std.mem.Allocator,
    client: bbr.bitbucket.Client,
    repo: []const u8,
    pull_request_id: u64,
    comment_id: bbr.review.CommentId,
    author_uuid: []const u8,
    expected_body: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const comments = try client.getComments(arena.allocator(), repo, pull_request_id, .{});
    for (comments) |comment| {
        if (comment.id != comment_id) continue;
        if (comment.deleted or !std.mem.eql(u8, comment.body, expected_body)) return error.LiveMutationBodyMismatch;
        if (comment.author_uuid == null or !std.mem.eql(u8, comment.author_uuid.?, author_uuid)) return error.LiveMutationAuthorMismatch;
        if (comment.parent_id != null or comment.scope == null or comment.scope.? != .review) return error.LiveMutationScopeMismatch;
        return;
    }
    return error.LiveMutationCommentMissing;
}

fn verifyLiveCommentDeleted(
    gpa: std.mem.Allocator,
    client: bbr.bitbucket.Client,
    repo: []const u8,
    pull_request_id: u64,
    comment_id: bbr.review.CommentId,
    author_uuid: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const comments = try client.getComments(arena.allocator(), repo, pull_request_id, .{});
    for (comments) |comment| {
        if (comment.id != comment_id) continue;
        if (!comment.deleted) return error.LiveMutationDeleteFailed;
        if (comment.author_uuid == null or !std.mem.eql(u8, comment.author_uuid.?, author_uuid)) return error.LiveMutationAuthorMismatch;
        if (comment.parent_id != null or comment.scope == null or comment.scope.? != .review) return error.LiveMutationScopeMismatch;
    }
}

/// `detect [<repo>]`: run Startup Detection and print the outcome, no TUI. A
/// scriptable way to verify the GitClient and list pipeline against live data.
/// It exits 0 for every outcome and never touches the Summary Cache.
fn detectRun(init: std.process.Init, gpa: std.mem.Allocator, cred: bbr.bitbucket.Credential, input: bbr.startup.Input, diagnostic: bbr.diagnostics.Handle) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var git = bbr.git.ShellGitClient.init(gpa, init.io, init.environ_map);
    git.diagnostic = diagnostic;

    // Report what the GitClient sees, so a failed detect is diagnosable.
    if (git.gitClient().currentBranch(a)) |b| {
        std.debug.print("branch: {s}\n", .{b});
    } else |err| std.debug.print("branch: <{s}>\n", .{@errorName(err)});
    if (git.gitClient().remote(a)) |r| {
        std.debug.print("remote: {s}/{s}\n", .{ r.workspace, r.repo_slug });
    } else |err| std.debug.print("remote: <{s}>\n", .{@errorName(err)});

    const outcome: bbr.startup.Outcome = switch (bbr.startup.inspect(a, git.gitClient(), cred.workspace, input, diagnostic)) {
        .browse => |browse| .{ .browse = browse },
        .detect => |detection| blk: {
            var client = bbr.http.StdHttpClient.init(gpa, init.io);
            defer client.deinit();
            try client.initDefaultProxies(a, init.environ_map);
            break :blk bbr.startup.detect(a, bbr.bitbucket.Client.init(client.httpClient(), cred).withDiagnostics(diagnostic), detection);
        },
    };
    switch (outcome) {
        .failed => |failed| _ = diagnostic.failure(.execute, .{ .zig = failed.reason }, @src()),
        .open, .browse => {},
    }
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    try bbr.startup.describe(outcome, &stderr.interface);
    try stderr.interface.flush();
}

/// Read one interactive line: print the prompt, read through newline, trim
/// whitespace. Returns an owned copy; `error.LoginAborted` on EOF, and
/// `error.EmptyInput` when the line is blank (the caller re-prompts).
/// `stdin` is one reader held for the whole login so piped input is not lost
/// between prompts (each reader buffers its fill).
fn promptInput(gpa: std.mem.Allocator, io: std.Io, stdin: *std.Io.Reader, prompt: []const u8, hide_input: bool, diagnostic: bbr.diagnostics.Handle) ![]u8 {
    const fd = std.Io.File.stdin().handle;
    const original: ?std.posix.termios = if (hide_input) std.posix.tcgetattr(fd) catch |err| switch (err) {
        error.NotATerminal => null,
        else => return err,
    } else null;
    if (original) |term| {
        var hidden = term;
        hidden.lflag.ECHO = false;
        hidden.lflag.ECHONL = false;
        try std.posix.tcsetattr(fd, .NOW, hidden);
    }
    defer if (original) |term| std.posix.tcsetattr(fd, .NOW, term) catch |err| {
        _ = diagnostic.failure(.cleanup, .{ .zig = err }, @src());
    };

    try bbr.stdout.writeAll(io, prompt);
    defer if (original != null) bbr.stdout.writeAll(io, "\n") catch |err| {
        _ = diagnostic.failure(.write, .{ .zig = err }, @src());
    };
    const line = (try stdin.takeDelimiter('\n')) orelse return error.LoginAborted;
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return error.EmptyInput;
    if (trimmed.len > 1024) return error.InputTooLong;
    return gpa.dupe(u8, trimmed);
}

/// Prompt up to three times for a non-empty value.
fn promptField(gpa: std.mem.Allocator, io: std.Io, stdin: *std.Io.Reader, prompt: []const u8, hide_input: bool, diagnostic: bbr.diagnostics.Handle) ![]u8 {
    var attempts: usize = 0;
    while (attempts < 3) : (attempts += 1) {
        return promptInput(gpa, io, stdin, prompt, hide_input, diagnostic) catch |err| switch (err) {
            error.EmptyInput => continue,
            else => return err,
        };
    }
    return error.LoginAborted;
}

/// Read one token line and reject nonempty trailing input before validation.
fn readStdinToken(gpa: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    const line = (try reader.takeDelimiter('\n')) orelse return error.InvalidToken;
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed.len > 1024) return error.InvalidToken;
    const token = try gpa.dupe(u8, trimmed);
    errdefer gpa.free(token);
    while (try reader.takeDelimiter('\n')) |trailing| {
        if (std.mem.trim(u8, trailing, " \t\r").len != 0) return error.InvalidToken;
    }
    return token;
}

fn warnEnvOverride(env_map: *std.process.Environ.Map) void {
    const auth = bbr.bitbucket.auth;
    if (auth.credentialEnvValue(env_map, "BITBUCKET_USERNAME") != null or
        auth.credentialEnvValue(env_map, "BITBUCKET_TOKEN") != null or
        auth.credentialEnvValue(env_map, "BITBUCKET_WORKSPACE") != null)
    {
        std.debug.print("note: BITBUCKET_* environment variables override the file\n", .{});
    }
}

/// `bbr auth login [profile] [--email E] [--workspace W] [--stdin]`.
/// Prompts for each missing field in Email, Token, Workspace order, proves
/// the Credential live, then saves it as the Active Profile.
/// Exit 0 only when the Credential validates and saves, else exit 1.
fn loginRun(init: std.process.Init, gpa: std.mem.Allocator, rest: *ArgSlice, flag_profile: ?[]const u8, diagnostic: bbr.diagnostics.Handle) !void {
    const auth = bbr.bitbucket.auth;
    var positional: ?[]const u8 = null;
    var flag_email: ?[]const u8 = null;
    var flag_workspace: ?[]const u8 = null;
    var want_stdin = false;
    while (rest.next()) |a| {
        if (std.mem.eql(u8, a, "--stdin")) {
            want_stdin = true;
        } else if (std.mem.eql(u8, a, "--email")) {
            flag_email = rest.next() orelse {
                std.debug.print("bbr: --email needs a value; the token never rides as a CLI argument\n", .{});
                exitFailure(diagnostic, error.MissingValue, @src());
            };
        } else if (std.mem.startsWith(u8, a, "--email=")) {
            flag_email = a["--email=".len..];
        } else if (std.mem.eql(u8, a, "--workspace")) {
            flag_workspace = rest.next() orelse {
                std.debug.print("bbr: --workspace needs a value; the token never rides as a CLI argument\n", .{});
                exitFailure(diagnostic, error.MissingValue, @src());
            };
        } else if (std.mem.startsWith(u8, a, "--workspace=")) {
            flag_workspace = a["--workspace=".len..];
        } else if (std.mem.startsWith(u8, a, "-")) {
            std.debug.print("bbr: unknown login option '{s}'; the token never rides as a CLI argument (use the hidden prompt or --stdin)\n", .{a});
            exitFailure(diagnostic, error.UnknownFlag, @src());
        } else if (positional == null) {
            positional = a;
        } else {
            std.debug.print("bbr: unexpected argument '{s}'; the token never rides as a CLI argument\n", .{a});
            exitFailure(diagnostic, error.UnexpectedArgument, @src());
        }
    }
    if (positional) |p| {
        if (!auth.isValidProfileName(p)) {
            std.debug.print("bbr: invalid profile name '{s}'\n", .{p});
            exitFailure(diagnostic, error.InvalidProfileName, @src());
        }
    }
    if (positional != null and flag_profile != null and !std.mem.eql(u8, positional.?, flag_profile.?)) {
        std.debug.print("bbr: profile given twice (`{s}` vs `--profile {s}`); use one\n", .{ positional.?, flag_profile.? });
        exitFailure(diagnostic, error.DuplicateProfile, @src());
    }
    const profile_name = auth.selectedProfileName(gpa, init.environ_map, null, positional orelse flag_profile) catch |err| {
        std.debug.print("bbr: could not select profile: {s}\n", .{@errorName(err)});
        exitFailure(diagnostic, err, @src());
    };
    defer gpa.free(profile_name);

    const auth_path = (try auth.authFilePath(gpa, init.environ_map)) orelse {
        std.debug.print("bbr: cannot save credentials: set HOME or an absolute XDG_DATA_HOME\n", .{});
        exitFailure(diagnostic, error.NoDataHome, @src());
    };
    defer gpa.free(auth_path);

    const email_arg = if (flag_email) |e| (if (e.len > 0) e else null) else null;
    const workspace_arg = if (flag_workspace) |w| (if (w.len > 0) w else null) else null;

    var stdin_buffer: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(init.io, &stdin_buffer);

    if (want_stdin) {
        const email = email_arg orelse {
            std.debug.print("bbr: --stdin needs --email and --workspace; missing email; nothing saved\n", .{});
            exitFailure(diagnostic, error.MissingUsername, @src());
        };
        const workspace = workspace_arg orelse {
            std.debug.print("bbr: --stdin needs --email and --workspace; missing workspace; nothing saved\n", .{});
            exitFailure(diagnostic, error.MissingWorkspace, @src());
        };
        const token = readStdinToken(gpa, &stdin.interface) catch |err| {
            switch (err) {
                error.OutOfMemory => std.debug.print("bbr: login failed: OutOfMemory; nothing saved\n", .{}),
                else => std.debug.print("bbr: invalid token from --stdin; nothing saved\n", .{}),
            }
            exitFailure(diagnostic, err, @src());
        };
        defer gpa.free(token);
        return loginValidateAndSave(init, gpa, profile_name, email, token, workspace, diagnostic);
    }

    const stdin_is_tty = std.Io.File.stdin().isTty(init.io) catch |err| blk: {
        _ = diagnostic.failure(.read, .{ .zig = err }, @src());
        break :blk false;
    };
    if (!stdin_is_tty) {
        std.debug.print("bbr: piped input needs --stdin with --email and --workspace, or run in a terminal\n", .{});
        exitFailure(diagnostic, error.StdinRequiresFlag, @src());
    }
    var email_owned: ?[]u8 = null;
    defer if (email_owned) |e| gpa.free(e);
    var workspace_owned: ?[]u8 = null;
    defer if (workspace_owned) |w| gpa.free(w);
    if (email_arg) |e| {
        email_owned = gpa.dupe(u8, e) catch |err| {
            std.debug.print("bbr: login failed: OutOfMemory; nothing saved\n", .{});
            exitFailure(diagnostic, err, @src());
        };
    } else {
        email_owned = promptField(gpa, init.io, &stdin.interface, "Email: ", false, diagnostic) catch |err| {
            std.debug.print("bbr: login aborted ({s})\n", .{@errorName(err)});
            exitFailure(diagnostic, err, @src());
        };
    }
    const token = promptField(gpa, init.io, &stdin.interface, "Token: ", true, diagnostic) catch |err| {
        std.debug.print("bbr: login aborted ({s})\n", .{@errorName(err)});
        exitFailure(diagnostic, err, @src());
    };
    defer gpa.free(token);
    if (workspace_arg) |w| {
        workspace_owned = gpa.dupe(u8, w) catch |err| {
            std.debug.print("bbr: login failed: OutOfMemory; nothing saved\n", .{});
            exitFailure(diagnostic, err, @src());
        };
    } else {
        workspace_owned = promptField(gpa, init.io, &stdin.interface, "Workspace: ", false, diagnostic) catch |err| {
            std.debug.print("bbr: login aborted ({s})\n", .{@errorName(err)});
            exitFailure(diagnostic, err, @src());
        };
    }
    return loginValidateAndSave(init, gpa, profile_name, email_owned.?, token, workspace_owned.?, diagnostic);
}

/// Prove the candidate live (account + Workspace probes) before any save.
/// Preserves the prior stored Credential on any failure. Exit 1 on failure.
fn loginValidateAndSave(init: std.process.Init, gpa: std.mem.Allocator, profile_name: []const u8, email: []const u8, token: []const u8, workspace: []const u8, diagnostic: bbr.diagnostics.Handle) !void {
    const auth = bbr.bitbucket.auth;
    const candidate: bbr.bitbucket.Credential = .{ .username = email, .token = token, .workspace = workspace };
    var http_client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer http_client.deinit();
    http_client.initDefaultProxies(init.arena.allocator(), init.environ_map) catch |err| {
        std.debug.print("bbr: login failed: {s}; nothing saved\n", .{@errorName(err)});
        exitFailure(diagnostic, err, @src());
    };
    const bb = bbr.bitbucket.Client.init(http_client.httpClient(), candidate).withDiagnostics(diagnostic);

    const uuid = bb.getAuthenticatedAccountUuid(gpa) catch |err| {
        switch (err) {
            error.Unauthorized => std.debug.print("bbr: login failed: bad email/token (401); nothing saved\n", .{}),
            else => std.debug.print("bbr: login failed: {s}; nothing saved\n", .{@errorName(err)}),
        }
        exitFailure(diagnostic, err, @src());
    };
    defer gpa.free(uuid);
    bb.checkWorkspace(gpa, workspace) catch |err| {
        switch (err) {
            error.NotFound, error.Forbidden => std.debug.print("bbr: login failed: workspace not found or not visible; nothing saved\n", .{}),
            else => std.debug.print("bbr: login failed: {s}; nothing saved\n", .{@errorName(err)}),
        }
        exitFailure(diagnostic, err, @src());
    };

    const path = auth.upsertProfile(gpa, init.io, init.environ_map, profile_name, candidate) catch |err| switch (err) {
        error.UnsafeAuthTarget, error.InvalidAuthFile, error.NoDataHome, error.InvalidProfileName, error.MissingUsername, error.MissingToken, error.MissingWorkspace => {
            std.debug.print("bbr: could not save credentials: {s}; nothing saved\n", .{@errorName(err)});
            exitFailure(diagnostic, err, @src());
        },
        else => return err,
    };
    defer gpa.free(path);
    std.debug.print("Logged in as '{s}'. Saved to {s}.\n", .{ profile_name, path });
    warnEnvOverride(init.environ_map);
}

/// `bbr auth logout [profile|--all]` removes one Profile or the whole file.
/// Idempotent: absent files succeed. States that logout neither revokes the
/// API token nor removes environment overrides.
fn logoutRun(init: std.process.Init, gpa: std.mem.Allocator, rest: *ArgSlice, flag_profile: ?[]const u8, diagnostic: bbr.diagnostics.Handle) !void {
    const auth = bbr.bitbucket.auth;
    var positional: ?[]const u8 = null;
    var want_all = false;
    while (rest.next()) |a| {
        if (std.mem.eql(u8, a, "--all")) {
            want_all = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            std.debug.print("bbr: unknown logout option '{s}'\n", .{a});
            exitFailure(diagnostic, error.UnknownFlag, @src());
        } else if (positional == null) {
            positional = a;
        } else {
            std.debug.print("bbr: unexpected argument '{s}'\n", .{a});
            exitFailure(diagnostic, error.UnexpectedArgument, @src());
        }
    }
    if (positional) |p| {
        if (!auth.isValidProfileName(p)) {
            std.debug.print("bbr: invalid profile name '{s}'\n", .{p});
            exitFailure(diagnostic, error.InvalidProfileName, @src());
        }
    }
    if (!want_all and positional != null and flag_profile != null and !std.mem.eql(u8, positional.?, flag_profile.?)) {
        std.debug.print("bbr: profile given twice (`{s}` vs `--profile {s}`); use one\n", .{ positional.?, flag_profile.? });
        exitFailure(diagnostic, error.DuplicateProfile, @src());
    }

    if (want_all) {
        const removed = auth.deleteAuthFile(gpa, init.io, init.environ_map) catch |err| switch (err) {
            error.UnsafeAuthTarget, error.NoDataHome => {
                std.debug.print("bbr: logout failed: {s}\n", .{@errorName(err)});
                exitFailure(diagnostic, err, @src());
            },
            else => return err,
        };
        if (removed) {
            std.debug.print("Logged out (all profiles removed).\n", .{});
        } else {
            std.debug.print("Already logged out.\n", .{});
        }
        std.debug.print("Note: logout does not revoke the API token and cannot remove environment overrides.\n", .{});
        warnEnvOverride(init.environ_map);
        return;
    }

    var loaded = auth.load(gpa, init.io, init.environ_map) catch |err| switch (err) {
        error.InvalidAuthFile, error.UnsafeAuthTarget => {
            std.debug.print("bbr: logout failed: {s}\n", .{@errorName(err)});
            exitFailure(diagnostic, err, @src());
        },
        else => return err,
    };
    defer if (loaded) |*l| l.deinit(gpa);
    const file_active: ?[]const u8 = if (loaded) |*l| l.file.active_profile else null;
    const name = auth.selectedProfileName(gpa, init.environ_map, file_active, positional orelse flag_profile) catch |err| {
        std.debug.print("bbr: could not select profile: {s}\n", .{@errorName(err)});
        exitFailure(diagnostic, err, @src());
    };
    defer gpa.free(name);
    const removed = auth.removeProfile(gpa, init.io, init.environ_map, name) catch |err| switch (err) {
        error.InvalidAuthFile, error.UnsafeAuthTarget, error.NoDataHome => {
            std.debug.print("bbr: logout failed: {s}\n", .{@errorName(err)});
            exitFailure(diagnostic, err, @src());
        },
        else => return err,
    };
    if (removed) {
        std.debug.print("Logged out '{s}'.\n", .{name});
    } else {
        std.debug.print("Already logged out (no credentials for '{s}').\n", .{name});
    }
    std.debug.print("Note: logout does not revoke the API token and cannot remove environment overrides.\n", .{});
    warnEnvOverride(init.environ_map);
}

fn statusFailureMessage(err: anyerror, workspace_probe: bool) []const u8 {
    return switch (err) {
        error.Unauthorized => "invalid credential (401); run `bbr auth login`",
        error.Forbidden => if (workspace_probe) "workspace not found or not visible" else "credential lacks account access (403)",
        error.NotFound => if (workspace_probe) "workspace not found or not visible" else "account not found (404)",
        error.BadRequest, error.Conflict, error.UnexpectedStatus => "request rejected",
        error.MalformedResponse => "invalid response",
        error.OutOfMemory => "out of memory",
        else => "transport",
    };
}

/// `bbr auth status [profile]`: always validates live with both probes and
/// reports per-field source, the proven account UUID, and distinct failures.
/// Never writes storage. Exit 0 only when both probes pass.
fn statusRun(init: std.process.Init, gpa: std.mem.Allocator, rest: *ArgSlice, flag_profile: ?[]const u8, diagnostic: bbr.diagnostics.Handle) !void {
    const auth = bbr.bitbucket.auth;
    const positional = rest.next();
    if (rest.next() != null) {
        std.debug.print("bbr: `auth status` takes at most one profile\n", .{});
        exitFailure(diagnostic, error.UnexpectedArgument, @src());
    }
    if (positional) |p| {
        if (std.mem.startsWith(u8, p, "-")) {
            std.debug.print("bbr: unknown status option '{s}'\n", .{p});
            exitFailure(diagnostic, error.UnknownFlag, @src());
        }
        if (!auth.isValidProfileName(p)) {
            std.debug.print("bbr: invalid profile name '{s}'\n", .{p});
            exitFailure(diagnostic, error.InvalidProfileName, @src());
        }
    }
    if (positional != null and flag_profile != null and !std.mem.eql(u8, positional.?, flag_profile.?)) {
        std.debug.print("bbr: profile given twice (`{s}` vs `--profile {s}`); use one\n", .{ positional.?, flag_profile.? });
        exitFailure(diagnostic, error.DuplicateProfile, @src());
    }

    var owned = auth.resolve(gpa, init.io, init.environ_map, positional orelse flag_profile) catch |err| switch (err) {
        error.MissingUsername, error.MissingToken, error.MissingWorkspace => {
            std.debug.print("bbr: no credential for profile; run `bbr auth login` ({s})\n", .{@errorName(err)});
            exitFailure(diagnostic, err, @src());
        },
        error.InvalidAuthFile, error.UnsafeAuthTarget, error.InvalidProfileName => {
            std.debug.print("bbr: stored credential is unusable ({s}); run `bbr auth login`\n", .{@errorName(err)});
            exitFailure(diagnostic, err, @src());
        },
        else => return err,
    };
    defer owned.deinit(gpa);

    var http_client = bbr.http.StdHttpClient.init(gpa, init.io);
    defer http_client.deinit();
    http_client.initDefaultProxies(init.arena.allocator(), init.environ_map) catch |err| {
        std.debug.print("bbr: status failed: transport ({s})\n", .{@errorName(err)});
        exitFailure(diagnostic, err, @src());
    };
    const bb = bbr.bitbucket.Client.init(http_client.httpClient(), owned.credential()).withDiagnostics(diagnostic);

    const uuid = bb.getAuthenticatedAccountUuid(gpa) catch |err| {
        std.debug.print("bbr: status failed: {s} ({s})\n", .{ statusFailureMessage(err, false), @errorName(err) });
        exitFailure(diagnostic, err, @src());
    };
    defer gpa.free(uuid);
    bb.checkWorkspace(gpa, owned.workspace) catch |err| {
        switch (err) {
            error.NotFound, error.Forbidden => std.debug.print("bbr: status failed: workspace '{s}' not found or not visible\n", .{owned.workspace}),
            else => std.debug.print("bbr: status failed: {s} ({s})\n", .{ statusFailureMessage(err, true), @errorName(err) }),
        }
        exitFailure(diagnostic, err, @src());
    };

    const email_src: []const u8 = if (auth.credentialEnvValue(init.environ_map, "BITBUCKET_USERNAME") != null) "env" else "file";
    const token_src: []const u8 = if (auth.credentialEnvValue(init.environ_map, "BITBUCKET_TOKEN") != null) "env" else "file";
    const workspace_src: []const u8 = if (auth.credentialEnvValue(init.environ_map, "BITBUCKET_WORKSPACE") != null) "env" else "file";
    bbr.stdout.print(init.io, "profile: {s}\nemail: {s} ({s})\ntoken: set ({s})\nworkspace: {s} ({s})\naccount: {s}\naccount-check: ok\nworkspace-check: ok\n", .{
        owned.profile, owned.username, email_src, token_src, owned.workspace, workspace_src, uuid,
    }) catch |err| switch (err) {
        error.StdoutClosed => return err,
        else => {
            std.debug.print("bbr: status failed: output error\n", .{});
            exitFailure(diagnostic, err, @src());
        },
    };
}

/// `bbr auth login|status|logout` dispatcher. Credential management lives
/// outside the TUI under this one group; there are no top-level aliases.
fn authRun(init: std.process.Init, gpa: std.mem.Allocator, rest: *ArgSlice, flag_profile: ?[]const u8, diagnostic: bbr.diagnostics.Handle) !void {
    const sub = rest.next() orelse {
        std.debug.print("usage: bbr auth (login|status|logout) [...]\n", .{});
        exitFailure(diagnostic, error.MissingRequired, @src());
    };
    if (std.mem.eql(u8, sub, "login")) return loginRun(init, gpa, rest, flag_profile, diagnostic);
    if (std.mem.eql(u8, sub, "status")) return statusRun(init, gpa, rest, flag_profile, diagnostic);
    if (std.mem.eql(u8, sub, "logout")) return logoutRun(init, gpa, rest, flag_profile, diagnostic);
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        std.debug.print("usage:\n  bbr auth login [profile] [--email E] [--workspace W] [--stdin]\n  bbr auth status [profile]\n  bbr auth logout [profile|--all]\n", .{});
        return;
    }
    std.debug.print("bbr: unknown auth command '{s}' (login, status, logout)\n", .{sub});
    exitFailure(diagnostic, error.UnknownCommand, @src());
}

fn exitFailure(diagnostic: bbr.diagnostics.Handle, cause: anyerror, comptime source: std.builtin.SourceLocation) noreturn {
    switch (cause) {
        error.Reported, error.LoginAborted => {},
        else => _ = diagnostic.failure(.execute, .{ .zig = cause }, source),
    }
    std.process.exit(1);
}

/// Records the bad argument once, prints the usage text, and fails the command, so it exits with status 1.
fn invalidUsage(io: std.Io, diagnostic: bbr.diagnostics.Handle, cause: anyerror, comptime source: std.builtin.SourceLocation) error{Reported} {
    return bbr.cli_failure.fail(io, diagnostic.forContext(.arguments, .{}), .decode, .{ .zig = cause }, source, std.Io.Writer.writeAll, .{usage_text});
}

/// Refuses a live or interactive check whose `BBR_ALLOW_*` switch is not 1. It records the
/// refusal once and fails the command, so a script that forgot the switch sees status 1.
fn requireGate(init: std.process.Init, diagnostic: bbr.diagnostics.Handle, comptime variable: []const u8, comptime what: []const u8, comptime source: std.builtin.SourceLocation) error{Reported}!void {
    if (std.mem.eql(u8, init.environ_map.get(variable) orelse "", "1")) return;
    return bbr.cli_failure.fail(init.io, diagnostic.forContext(.arguments, .{}), .validate, .{ .zig = error.LiveGateClosed }, source, std.Io.Writer.print, .{ "bbr: refusing " ++ what ++ " without " ++ variable ++ "=1\n", .{} });
}

/// Fails a command whose Credential did not resolve, so it exits with status 1.
/// `auth.load` already printed where an invalid auth file is wrong.
fn credentialFailed(io: std.Io, diagnostic: bbr.diagnostics.Handle, cause: anyerror, comptime source: std.builtin.SourceLocation) error{Reported} {
    const auth_diagnostic = diagnostic.forContext(.auth, .{});
    return switch (cause) {
        error.MissingUsername, error.MissingToken, error.MissingWorkspace => bbr.cli_failure.fail(io, auth_diagnostic, .read, .{ .zig = cause }, source, std.Io.Writer.print, .{
            "bbr: missing credential: {s}\nRun `bbr auth login` to save credentials, or set BITBUCKET_USERNAME, BITBUCKET_TOKEN, BITBUCKET_WORKSPACE.\n",
            .{@errorName(cause)},
        }),
        error.InvalidAuthFile => bbr.cli_failure.fail(io, auth_diagnostic, .read, .{ .zig = cause }, source, std.Io.Writer.writeAll, .{""}),
        else => bbr.cli_failure.fail(io, auth_diagnostic, .read, .{ .zig = cause }, source, std.Io.Writer.print, .{ "bbr: cannot read the credential: {s}\n", .{@errorName(cause)} }),
    };
}

fn configLoadFailed(io: std.Io, diagnostic: bbr.diagnostics.Handle, cause: anyerror, comptime source: std.builtin.SourceLocation) error{Reported} {
    return bbr.cli_failure.fail(io, diagnostic.forContext(.configuration, .{}), .read, .{ .zig = cause }, source, std.Io.Writer.print, .{ "bbr: could not load configuration: {s}\n", .{@errorName(cause)} });
}

fn reportConfigFailure(diagnostic: bbr.diagnostics.Handle, failure: config.Failure) void {
    _ = diagnostic.forContext(.configuration, .{}).failure(.read, .{ .zig = failure.read_error orelse error.ConfigInvalid }, @src());
    failure.report();
}

const usage_text =
    \\usage:
    \\  bbr                              open the current branch's PR, else the Browser
    \\  bbr [--profile <name>] <pr-url>  open a pasted Bitbucket PR URL
    \\  bbr [--profile <name>] <repo-slug>  detect the current branch's PR in <repo>, else the Browser
    \\  bbr [--profile <name>] <repo-slug> <pr-id>  open a specific PR in the TUI
    \\  bbr auth login [profile] [--email E] [--workspace W] [--stdin]
    \\  bbr auth status [profile]       prove the Credential live (never prints the token)
    \\  bbr auth logout [profile|--all] remove saved credentials (idempotent)
    \\  bbr local [base-ref] [source-ref] review committed local Git changes
    \\  bbr check <repo-slug> <pr-id>    live smoke check (fetch + print, no TUI)
    \\  bbr check-blobs <repo> <pr-id> [<class> <old|new> <path> <attrs|->]...
    \\  bbr check-acquisition <repo> <pr-id>... opt-in Candidate Session acquisition gate
    \\  bbr check-mutation <repo> <pr-id> destructive live Comment lifecycle check
    \\  bbr check-verdict <repo> <pr-id>  destructive live Reviewer Verdict check
    \\  bbr check-browser [<repo-slug>]   live Browser list shape check
    \\  bbr detect [<repo-slug>]         print the Startup Detection outcome (no TUI)
    \\  bbr external-edit-smoke          interactive PTY External Edit check
    \\  bbr demo                         open the TUI with synthetic data (no network)
    \\  bbr grammar <command> ...        manage trusted local UserGrammars
    \\  bbr grammar status               inspect BuiltInGrammar GrammarLibraries
    \\  bbr api [--workspace SLUG] [--json] VERB [options]
    \\  bbr api --help                   list all verbs (no credentials needed)
    \\  bbr api VERB --help              options for one verb
    \\  bbr completion (bash|zsh|fish)   print a shell completion script (no credentials needed)
    \\  bbr completion --list-profiles   saved Profile names, one per line (for completion scripts)
    \\
    \\Credentials come from `$XDG_DATA_HOME/bbr/auth.toml` (see `bbr auth login`).
    \\Pending reviews persist in `$XDG_STATE_HOME/bbr/pending.db`.
    \\The Browser Summary Cache is `$XDG_STATE_HOME/bbr/browser-cache.json`.
    \\In a review, b opens the Browser. In the Browser, b or Escape goes back, Enter opens, s sorts, R refreshes.
    \\Each XDG base falls back under $HOME when unset, empty, or relative.
    \\`--profile <name>` (or BBR_PROFILE) selects a saved profile.
    \\BITBUCKET_USERNAME, BITBUCKET_TOKEN, BITBUCKET_WORKSPACE override the file per field.
    \\
;

/// First line of a string (up to the first newline). Borrows the input.
fn firstLine(s: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s[0..nl] else s;
}

/// A synthetic diff exercising every comment render path — no credentials, no
/// network. Line numbering matters: comments anchor to new lines that exist.
const demo_diff =
    \\diff --git a/src/server.zig b/src/server.zig
    \\--- a/src/server.zig
    \\+++ b/src/server.zig
    \\@@ -10,4 +10,4 @@ pub fn listen() !void {
    \\     const port = 8080;
    \\-    const timeout = 30;
    \\+    const timeout = 60;
    \\     try bind(port);
    \\     log("listening");
    \\diff --git a/README.md b/README.md
    \\--- a/README.md
    \\+++ b/README.md
    \\@@ -1,2 +1,2 @@
    \\-# demo
    \\+# sample
    \\ A small demo service.
    \\
;

/// Run the TUI against `demo_diff` and a hand-built set of threads covering:
/// a PR-level comment, an inline root + reply, a suggestion, a resolved thread
/// (hidden until `R`), and an outdated thread (in the per-file section). The
/// Picker is disabled (`online = false`): there is no repo to list.
fn demoRun(io: std.Io, gpa: std.mem.Allocator, env_map: *std.process.Environ.Map, configuration: *const config.Configuration, diagnostic: bbr.diagnostics.Handle) !void {
    // Build the session on the page allocator so app.run can destroy it uniformly.
    const s = try session.create(std.heap.page_allocator);
    const a = s.arena.allocator();

    s.diff = try bbr.diff.parse(a, demo_diff);
    try s.initializeEnrichment();

    const path = "src/server.zig";
    const comments = try a.dupe(bbr.review.Comment, &.{
        .{ .id = 1, .author = "Reviewer", .body = "Thanks — one question and a nit below." },
        .{ .id = 2, .author = "Reviewer", .body = "Why 60 specifically? A named const would read better.", .anchor = .{ .path = path, .to = 11 } },
        .{ .id = 3, .parent_id = 2, .author = "Author", .body = "Fair — see suggestion." },
        .{ .id = 4, .parent_id = 2, .author = "Author", .body = "```suggestion\n    const timeout_s = 60;\n```" },
        .{ .id = 5, .author = "Reviewer", .body = "spacing here is off", .resolved = true, .anchor = .{ .path = path, .to = 13 } },
        .{ .id = 6, .parent_id = 5, .author = "Author", .body = "fixed, thanks" },
        .{ .id = 7, .author = "Reviewer", .body = "this note pointed at code that no longer exists", .state = .outdated, .anchor = .{ .path = path, .from = 99 } },
    });
    s.threads = try bbr.review.buildThreads(a, comments);

    const pr: bbr.bitbucket.PullRequest = .{
        .id = 1799,
        .title = "Demo: raise handler timeout",
        .state = "OPEN",
        .author_display_name = "Author",
        .source_branch = "feature/timeout",
        .destination_branch = "main",
        .source_commit = "democ0ffee",
        .destination_commit = "demodeadbeef",
    };
    s.source = .{ .remote = pr };
    s.header = .{
        .title = pr.title,
        .source_ref = pr.source_branch,
        .base_ref = pr.destination_branch,
        .source_commit = pr.source_commit,
        .base_commit = pr.destination_commit,
        .author = pr.author_display_name,
        .locator = "demo",
        .source_label = "Demo",
        .pull_request_id = pr.id,
    };

    // Ephemeral in-memory store: the demo authors drafts but persists nothing.
    var store = memoryStore(diagnostic);
    defer store.deinit();
    var plain_highlighter: bbr.highlight.PlainHighlighter = .{};
    try app.run(.{
        .diagnostic = diagnostic,
        .io = io,
        .gpa = gpa,
        .env_map = env_map,
        .start = .{ .review = try presentation.OwnedReviewIdentity.init("", "", pr.id) },
        .store = store.store(),
        .file_reads = store.fileReadStore(),
        .theme = configuration.theme,
        .keymap = configuration.keymap.keymap(),
        .highlighter = plain_highlighter.highlighter(),
        .highlight_max_file_bytes = configuration.highlight_max_file_bytes,
        .file_cache_enabled = configuration.file_cache_enabled,
        .inactive_file_cache_max_bytes = configuration.inactive_file_cache_max_bytes,
        .comments_collapsed_rows = configuration.comments_collapsed_rows,
        .mouse_enabled = configuration.mouse_enabled,
        .mouse_vertical_scroll_rows = configuration.mouse_vertical_scroll_rows,
        .external_edit_max_bytes = configuration.external_edit_max_bytes,
        .online = false,
        .persist_theme = false,
    }, s);
}

// Test discovery only follows `_ = @import(...)` chains rooted in the *test
// root* file's test blocks. This block roots the exe module's TUI test tree
// (app → render → theme → nav → list_overlay → session); the core `bbr` module's
// tests run via src/root.zig.
test "bordered Reply trees keep combined build memory below the main baseline" {
    const testing = std.testing;
    var fixture = std.heap.ArenaAllocator.init(testing.allocator);
    defer fixture.deinit();
    const a = fixture.allocator();
    const depth = 4000;
    const comments = try a.alloc(bbr.review.Comment, depth * 2 + 1);
    comments[0] = .{ .id = 1, .author = "A", .body = "x" };
    for (1..depth + 1) |d| comments[d] = .{ .id = d + 1, .parent_id = d, .author = "A", .body = "x" };
    for (0..depth) |d| comments[depth + 1 + d] = .{ .id = depth + 2 + d, .parent_id = d + 1, .author = "A", .body = "x" };
    const replies = try a.alloc(*const bbr.review.Comment, comments.len - 1);
    for (replies, comments[1..]) |*reply, *comment| reply.* = comment;
    const threads = [_]bbr.review.Thread{.{ .root = &comments[0], .replies = replies, .resolved = false }};
    var memory: @import("benchmark/harness.zig").CountingAllocator = .{ .backing = testing.allocator };
    var result = std.heap.ArenaAllocator.init(memory.allocator());
    defer result.deinit();
    const buf = try buffer_mod.buildWithComments(result.allocator(), .{ .files = &.{} }, .unified, &threads, .{
        .card_width = 100,
        .scratch_allocator = memory.allocator(),
    });
    try testing.expectEqual(@as(usize, 24_004), buf.rows.len);
    // Both result and scratch allocations pass through the same counter.
    try testing.expect(memory.peak_bytes < 80_000_000);
}

test {
    _ = @import("completion.zig");
    _ = @import("api/cli.zig");
    _ = @import("api/args.zig");
    _ = @import("api/workspaces.zig");
    _ = @import("api/member_search.zig");
    _ = @import("api/repositories.zig");
    _ = @import("api/pullrequests.zig");
    _ = @import("api/comments.zig");
    _ = @import("api/tasks.zig");
    _ = @import("api/snapshots.zig");
    _ = @import("api/files.zig");
    _ = @import("api/commits.zig");
    _ = @import("api/branches.zig");
    _ = @import("api/users.zig");
    _ = @import("highlight/tree_sitter_highlighter.zig");
    _ = @import("highlight/query_predicates.zig");
    _ = @import("highlight/grammar_match.zig");
    _ = @import("highlight/grammar_library_table.zig");
    _ = @import("highlight/xz_stored_stream.zig");
    _ = @import("highlight_record_once_test.zig");
    _ = @import("highlight/query_regex.zig");
    _ = @import("highlight/user_grammar.zig");
    _ = @import("highlight/grammar_cli.zig");
    _ = @import("tui/app.zig");
    _ = @import("tui/emoji.zig");
    _ = @import("tui/code_highlighting.zig");
    _ = @import("tui/config.zig");
    _ = @import("tui/comment_overview.zig");
    _ = @import("tui/review_body.zig");
    _ = @import("tui/review_card.zig");
    _ = @import("tui/scroll_marks.zig");
    _ = @import("tui/search.zig");
    _ = @import("persist/sqlite_store.zig");
}

test "pending.db and submission locks live under an absolute XDG_STATE_HOME, else HOME/.local/state" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const home = try std.fs.path.join(testing.allocator, &.{ root, "home" });
    defer testing.allocator.free(home);
    const state = try std.fs.path.join(testing.allocator, &.{ root, "state" });
    defer testing.allocator.free(state);

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", home);
    for ([_]struct { []const u8, []const u8 }{
        .{ state, "state" },
        .{ "", "home/.local/state" },
        .{ "relative/state", "home/.local/state" },
    }) |case| {
        try env.put("XDG_STATE_HOME", case[0]);
        const path = try statePath(testing.allocator, testing.io, &env);
        defer testing.allocator.free(path);
        const expected = try std.fmt.allocPrint(testing.allocator, "{s}/{s}/bbr/pending.db", .{ root, case[1] });
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, path);
        var lock_dir = try openSubmissionLockDir(testing.allocator, testing.io, &env);
        lock_dir.close(testing.io);
        const lock_path = try std.fmt.allocPrint(testing.allocator, "{s}/bbr/submission-locks", .{case[1]});
        defer testing.allocator.free(lock_path);
        var opened = try tmp.dir.openDir(testing.io, lock_path, .{});
        opened.close(testing.io);
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, "relative/state", .{}));
}

test "M24 cache the Summary Cache path lives under the XDG state home" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/ada");
    for ([_]struct { []const u8, []const u8 }{
        .{ "/state", "/state/bbr/browser-cache.json" },
        .{ "", "/home/ada/.local/state/bbr/browser-cache.json" },
        .{ "relative/state", "/home/ada/.local/state/bbr/browser-cache.json" },
    }) |case| {
        try env.put("XDG_STATE_HOME", case[0]);
        const path = (try summaryCachePath(std.testing.allocator, &env)).?;
        defer std.testing.allocator.free(path);
        try std.testing.expectEqualStrings(case[1], path);
    }
    _ = env.swapRemove("HOME");
    _ = env.swapRemove("XDG_STATE_HOME");
    try std.testing.expect((try summaryCachePath(std.testing.allocator, &env)) == null);
}

test "M24 acquisition check-browser fails when a required field is missing" {
    var repository = "sample".*;
    var output: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try printBrowserShape(&writer, .{ .repository = &repository, .missing = .{ .list = .pull_requests, .field = "participants.state" } });
    try std.testing.expectEqualStrings("missing: pull_requests participants.state\n", writer.buffered());

    writer = .fixed(&output);
    try printBrowserShape(&writer, .{ .repository = &repository, .repositories = 3, .pull_requests = 2, .participants = 4, .approvals = 1, .changes_requested = 2 });
    try std.testing.expectEqualStrings(
        "ok: 3 Repositories\nsample: 2 open PullRequests\nparticipants: 4 seen with approved and state, 1 approvals, 2 changes requested\n",
        writer.buffered(),
    );
}

test "diagnostics pending store fallback records preparation failure but not absent state home" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(root);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", root);
    var sink = bbr.diagnostics.Sink.init(allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);

    const blocked_file = try tmp.dir.createFile(testing.io, "blocked", .{});
    blocked_file.close(testing.io);
    const blocked = try std.fs.path.join(allocator, &.{ root, "blocked" });
    defer allocator.free(blocked);
    try env.put("XDG_STATE_HOME", blocked);
    const cause = if (statePath(allocator, testing.io, &env)) |path| blk: {
        allocator.free(path);
        break :blk error.TestUnexpectedResult;
    } else |err| err;
    var fallback = openStore(allocator, testing.io, &env, sink.handle(.startup, .{}));
    defer fallback.deinit();
    try testing.expectEqual(@as(u64, 1), sink.sequence);
    try env.put("XDG_STATE_HOME", "");
    try testing.expectError(error.NoStateHome, statePath(allocator, testing.io, &env));
    var ephemeral = openStore(allocator, testing.io, &env, sink.handle(.startup, .{}));
    defer ephemeral.deinit();
    try testing.expectEqual(@as(u64, 1), sink.sequence);
    _ = sink.setEnabled(false);
    var log_dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer log_dir.close(testing.io);
    var iterator = log_dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const text = try log_dir.readFileAlloc(testing.io, entry.name, allocator, .limited(8192));
    defer allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "operation=persistence phase=prepare") != null);
    try testing.expect(std.mem.indexOf(u8, text, @errorName(cause)) != null);
}

test "diagnostics failed check-verdict changes have one record and reach exitFailure as Reported" {
    const testing = std.testing;
    const pr =
        "{\"id\":42,\"title\":\"Review\",\"state\":\"OPEN\",\"author\":{\"display_name\":\"Ada\",\"uuid\":\"{author}\"}," ++
        "\"source\":{\"branch\":{\"name\":\"feature\"},\"commit\":{\"hash\":\"abc123\"}}," ++
        "\"destination\":{\"branch\":{\"name\":\"main\"},\"commit\":{\"hash\":\"def456\"}},\"participants\":[]}";
    const responses = [_]bbr.http.Canned{
        .{ .body = "{\"uuid\":\"{account}\"}" },
        .{ .body = pr },
        .{ .body = pr },
        .{ .send_error = error.ConnectionResetByPeer },
        .{ .body = pr },
        .{ .body = pr },
        .{ .body = pr },
    };
    const author_responses = [_]bbr.http.Canned{
        .{ .body = "{\"uuid\":\"{author}\"}" },
        .{ .body = pr },
    };
    for ([_]struct { responses: []const bbr.http.Canned, phase: []const u8, cause: []const u8 }{
        .{ .responses = &responses, .phase = "operation=verdict phase=execute", .cause = "error=ConnectionResetByPeer" },
        .{ .responses = &author_responses, .phase = "operation=verdict phase=validate", .cause = "error=PullRequestAuthorCannotSetReviewerVerdict" },
    }) |case| {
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
        var fake: bbr.http.FakeHttpClient = .{ .responses = case.responses };
        const handle = sink.handle(.verdict, .{});
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "w" }).withDiagnostics(handle);
        try testing.expectError(error.Reported, checkVerdict(testing.io, testing.allocator, bb, "repo", 42, handle));
        try testing.expectEqual(case.responses.len, fake.call_count);
        _ = sink.setEnabled(false);
        var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
        defer dir.close(testing.io);
        var iterator = dir.iterate();
        const entry = (try iterator.next(testing.io)).?;
        const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
        defer testing.allocator.free(bytes);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        _ = lines.next();
        const only = lines.next().?;
        try testing.expect(lines.next() == null);
        try testing.expect(std.mem.indexOf(u8, only, case.phase) != null);
        try testing.expect(std.mem.endsWith(u8, only, case.cause));
    }
}

test "login reader trims lines and preserves empty input and EOF errors" {
    const testing = std.testing;
    var reader = std.Io.Reader.fixed(" \t first \r\n \t\r\nsecond");
    const first = try promptInput(testing.allocator, testing.io, &reader, "", false, .{});
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("first", first);
    try testing.expectError(error.EmptyInput, promptInput(testing.allocator, testing.io, &reader, "", false, .{}));
    const second = try promptInput(testing.allocator, testing.io, &reader, "", false, .{});
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("second", second);
    try testing.expectError(error.LoginAborted, promptInput(testing.allocator, testing.io, &reader, "", false, .{}));
}

test "login field retries blank lines at most three times" {
    const testing = std.testing;
    var reader = std.Io.Reader.fixed("\n \r\n value \n\n\n\nignored\n");
    const value = try promptField(testing.allocator, testing.io, &reader, "", false, .{});
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("value", value);
    try testing.expectError(error.LoginAborted, promptField(testing.allocator, testing.io, &reader, "", false, .{}));
    const remaining = try promptInput(testing.allocator, testing.io, &reader, "", false, .{});
    defer testing.allocator.free(remaining);
    try testing.expectEqualStrings("ignored", remaining);
}

test "login reader rejects input longer than 1024 bytes" {
    var input: [1026]u8 = undefined;
    @memset(&input, 'x');
    input[input.len - 1] = '\n';
    var reader = std.Io.Reader.fixed(&input);
    try std.testing.expectError(error.InputTooLong, promptInput(std.testing.allocator, std.testing.io, &reader, "", false, .{}));
}

test "stdin login accepts one token and rejects trailing content" {
    for ([_][]const u8{ "fake-token", "fake-token\n", " \tfake-token \r\n\n", "fake-token\r\n \t\r\n" }) |input| {
        var reader = std.Io.Reader.fixed(input);
        const token = try readStdinToken(std.testing.allocator, &reader);
        defer std.testing.allocator.free(token);
        try std.testing.expectEqualStrings("fake-token", token);
    }
    for ([_][]const u8{ "", "\n", "fake-token\nextra", "fake-token\n\nextra\n" }) |input| {
        var reader = std.Io.Reader.fixed(input);
        try std.testing.expectError(error.InvalidToken, readStdinToken(std.testing.allocator, &reader));
    }
}

test "status probe failures distinguish access, response, and transport errors" {
    const cases = [_]struct { status: u16, body: []const u8 = "", send_error: ?anyerror = null, account: []const u8, workspace: []const u8 }{
        .{ .status = 401, .account = "invalid credential (401); run `bbr auth login`", .workspace = "invalid credential (401); run `bbr auth login`" },
        .{ .status = 403, .account = "credential lacks account access (403)", .workspace = "workspace not found or not visible" },
        .{ .status = 404, .account = "account not found (404)", .workspace = "workspace not found or not visible" },
        .{ .status = 400, .account = "request rejected", .workspace = "request rejected" },
        .{ .status = 429, .account = "transport", .workspace = "transport" },
        .{ .status = 503, .account = "transport", .workspace = "transport" },
        .{ .status = 200, .send_error = error.ConnectionResetByPeer, .account = "transport", .workspace = "transport" },
        .{ .status = 200, .send_error = error.OutOfMemory, .account = "out of memory", .workspace = "out of memory" },
    };
    for (cases) |case| {
        var fake: bbr.http.FakeHttpClient = .{ .status = case.status, .body = case.body, .send_error = case.send_error };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "w" });
        if (bb.getAuthenticatedAccountUuid(std.testing.allocator)) |uuid| {
            std.testing.allocator.free(uuid);
            return error.ExpectedProbeFailure;
        } else |err| try std.testing.expectEqualStrings(case.account, statusFailureMessage(err, false));
        if (bb.checkWorkspace(std.testing.allocator, "w")) |_| {
            return error.ExpectedProbeFailure;
        } else |err| try std.testing.expectEqualStrings(case.workspace, statusFailureMessage(err, true));
    }
}

// The demo is our offline validation surface, so guard that its synthetic data
// actually weaves as intended: anchors land on real lines, the suggestion is
// detected, resolved threads hide, and the outdated one groups per file.
test "demo data weaves through the real pipeline" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try bbr.diff.parse(a, demo_diff);
    const comments = [_]bbr.review.Comment{
        .{ .id = 1, .author = "Reviewer", .body = "PR-level note." },
        .{ .id = 2, .author = "Reviewer", .body = "Why 60?", .anchor = .{ .path = "src/server.zig", .to = 11 } },
        .{ .id = 4, .parent_id = 2, .author = "Author", .body = "```suggestion\n    const timeout_s = 60;\n```" },
        .{ .id = 5, .author = "Reviewer", .body = "nit", .resolved = true, .anchor = .{ .path = "src/server.zig", .to = 13 } },
        .{ .id = 7, .author = "Reviewer", .body = "stale", .state = .outdated, .anchor = .{ .path = "src/server.zig", .from = 99 } },
    };
    const threads = try bbr.review.buildThreads(a, &comments);

    // The inline suggestion is detected on comment #4.
    try testing.expect(comments[2].suggestion() != null);

    // Collapsed disclosures contribute no content rows.
    const hidden = try buffer_mod.buildWithComments(a, diff, .unified, threads, .{});
    var hidden_comments: usize = 0;
    var outdated_sections: usize = 0;
    for (hidden.rows) |r| {
        // A multi-line body emits one row per visual line (M11); count the
        // header (`is_first`) rows to tally distinct comments woven.
        if (r == .comment and r.comment.part == .header) hidden_comments += 1;
        if (r == .disclosure and r.disclosure.kind == .outdated) outdated_sections += 1;
    }
    // PR-level (#1) + inline root (#2) + suggestion reply (#4); both hidden
    // groups remain represented by their disclosure rows.
    try testing.expectEqual(@as(usize, 3), hidden_comments);
    try testing.expectEqual(@as(usize, 1), outdated_sections);

    // Revealed: the resolved thread's root now appears too.
    const shown = try buffer_mod.buildWithComments(a, diff, .unified, threads, .{ .expanded_disclosures = &.{
        .{ .resolved_thread = 5 },
        .{ .outdated_file = &diff.files[0] },
    } });
    var shown_comments: usize = 0;
    for (shown.rows) |r| {
        if (r == .comment and r.comment.part == .header) shown_comments += 1;
    }
    try testing.expectEqual(@as(usize, 5), shown_comments);
}

test {
    _ = @import("tui/presentation.zig");
    _ = @import("benchmark/file_cache.zig");
    _ = @import("tui/selected_version_hardening_test.zig");
}
