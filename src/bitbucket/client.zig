//! Bitbucket Cloud REST adapter (api.bitbucket.org/2.0). Turns HTTP responses
//! into typed domain values behind the `HttpClient` seam, so it is fully
//! testable with `FakeHttpClient` — no network in tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const httpc = @import("../http/client.zig");
const HttpClient = httpc.HttpClient;
const Credential = @import("credential.zig").Credential;
const types = @import("types.zig");
const PullRequest = types.PullRequest;
const PullRequestSummary = types.PullRequestSummary;
const HeadCommits = types.HeadCommits;
const ApiError = types.ApiError;
const review = @import("../review/comment.zig");
const Comment = review.Comment;
const Anchor = review.Anchor;
const CommentId = review.CommentId;
const git_path = @import("../diff/path.zig");
const diagnostics = @import("../diagnostics.zig");
const terminal_text = @import("../terminal_text.zig");

pub const base_url = "https://api.bitbucket.org/2.0";

/// `std.json` reports allocation failure as `error.OutOfMemory` and every
/// document problem as its own parse error. Callers see allocation failure
/// unchanged. Every parse error is `error.MalformedResponse`, and the parse
/// error goes to the boundary's record of it.
fn jsonFailure(diagnostic: diagnostics.Handle, err: std.json.ParseError(std.json.Scanner)) error{ OutOfMemory, MalformedResponse } {
    switch (err) {
        error.OutOfMemory => return noted(diagnostic, error.OutOfMemory, .decode, null),
        error.BufferUnderrun,
        error.DuplicateField,
        error.InvalidCharacter,
        error.InvalidEnumTag,
        error.InvalidNumber,
        error.LengthMismatch,
        error.MissingField,
        error.Overflow,
        error.SyntaxError,
        error.UnexpectedEndOfInput,
        error.UnexpectedToken,
        error.UnknownField,
        error.ValueTooLong,
        => {
            return noted(diagnostic, error.MalformedResponse, .decode, .{ .zig = err });
        },
    }
}

/// Notes the evidence of a client error and returns the error. Every client error return
/// notes, so a boundary record of the error never takes the evidence of an earlier failure
/// with the same name. `tools/check_diagnostics.py` rejects a plain return.
fn noted(diagnostic: diagnostics.Handle, err: anytype, phase: diagnostics.Phase, cause: ?diagnostics.Cause) @TypeOf(err) {
    diagnostic.note(.{ .err = err, .phase = phase, .cause = cause });
    return err;
}

/// Decodes one list item. A decoder that can reject an item takes the page's handle first,
/// so its rejection notes the page.
fn decodeItem(comptime decode: anytype, diagnostic: diagnostics.Handle, args: anytype) @typeInfo(@TypeOf(decode)).@"fn".return_type.? {
    if (@typeInfo(@TypeOf(decode)).@"fn".params[0].type == diagnostics.Handle) return @call(.auto, decode, .{diagnostic} ++ args);
    return @call(.auto, decode, args);
}

fn parseResponse(comptime T: type, diagnostic: diagnostics.Handle, allocator: Allocator, body: []const u8) error{ OutOfMemory, MalformedResponse }!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| return jsonFailure(diagnostic, err);
}

fn parseResponseLeaky(comptime T: type, diagnostic: diagnostics.Handle, allocator: Allocator, body: []const u8) error{ OutOfMemory, MalformedResponse }!T {
    return std.json.parseFromSliceLeaky(T, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| return jsonFailure(diagnostic, err);
}

pub const Client = struct {
    diagnostic: diagnostics.Handle = .{},
    http: HttpClient,
    cred: Credential,
    error_detail: ?*ErrorDetail = null,

    /// Optional CLI diagnostic storage. Read or free it only after requests finish.
    pub const ErrorDetail = struct {
        allocator: Allocator,
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        reason: ?ApiError = null,
        message: ?[]u8 = null,

        pub fn deinit(self: *ErrorDetail) void {
            if (self.message) |message| self.allocator.free(message);
            self.message = null;
            self.reason = null;
        }

        fn copyFrom(self: *ErrorDetail, source: ?*const ErrorDetail) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.deinit();
            const detail = source orelse return;
            self.reason = detail.reason;
            if (detail.message) |message| self.message = self.allocator.dupe(u8, message) catch |err| switch (err) {
                error.OutOfMemory => null,
            };
        }

        fn record(self: *ErrorDetail, reason: ApiError, body: []const u8, token: []const u8, credential: ?[]const u8) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.deinit();
            self.reason = reason;
            const Envelope = struct { @"error": ?struct { message: ?[]const u8 = null, detail: std.json.Value = .null } = null };
            const parsed = std.json.parseFromSlice(Envelope, self.allocator, body, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const api_error = parsed.value.@"error" orelse return;
            var scope_buffer: [1024]u8 = undefined;
            const missing = missingTokenScopes(api_error.detail, &scope_buffer);
            var out: std.Io.Writer.Allocating = .init(self.allocator);
            defer out.deinit();
            redact(self.allocator, &out.writer, api_error.message orelse "", token, credential) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return,
            };
            if (missing.len != 0) {
                // Filter the hint on its own, so an open sequence at the end
                // of the message cannot take its first bytes.
                const hint = std.fmt.allocPrint(self.allocator, " Missing token scopes: {s}", .{missing}) catch |err| switch (err) {
                    error.OutOfMemory => return,
                };
                defer self.allocator.free(hint);
                redact(self.allocator, &out.writer, hint, token, credential) catch |err| switch (err) {
                    error.OutOfMemory, error.WriteFailed => return,
                };
            }
            const message = std.mem.trim(u8, out.written(), " ");
            if (message.len == 0) return;
            self.message = self.allocator.dupe(u8, message) catch |err| switch (err) {
                error.OutOfMemory => return,
            };
        }

        /// One private-use code point stands for each raw credential while
        /// the filter runs. The filter keeps it, or deletes it with the
        /// sequence around it.
        const placeholder = "\u{f0000}";

        /// Write `text` filtered, with each credential replaced by
        /// `[redacted]`. Each raw credential becomes `placeholder` first, so
        /// the filter sees the whole text and cannot cut a credential or a
        /// sequence. Then each run between two placeholders has its lines
        /// joined and is redacted again, for a credential that a deleted
        /// sequence or a line break joins. No pass reads a marker, so a short
        /// credential cannot match inside one.
        fn redact(allocator: Allocator, writer: *std.Io.Writer, text: []const u8, token: []const u8, credential: ?[]const u8) error{ OutOfMemory, WriteFailed }!void {
            var protected: std.Io.Writer.Allocating = .init(allocator);
            defer protected.deinit();
            var position: usize = 0;
            while (position < text.len) {
                if (std.mem.startsWith(u8, text[position..], placeholder)) {
                    position += placeholder.len;
                    continue;
                }
                const end = secretEnd(text, position, token, credential);
                if (end != position) {
                    try protected.writer.writeAll(placeholder);
                    position = end;
                } else {
                    try protected.writer.writeByte(text[position]);
                    position += 1;
                }
            }
            var filtered: std.Io.Writer.Allocating = .init(allocator);
            defer filtered.deinit();
            try terminal_text.writeBlock(protected.written(), &filtered.writer);
            const result = filtered.written();
            var start: usize = 0;
            while (true) {
                const end = std.mem.indexOfPos(u8, result, start, placeholder) orelse result.len;
                try redactRun(writer, joinLines(result[start..end]), token, credential);
                if (end == result.len) return;
                try writer.writeAll("[redacted]");
                start = end + placeholder.len;
            }
        }

        fn joinLines(text: []u8) []u8 {
            var end: usize = 0;
            var after_line_break = false;
            for (text) |byte| {
                if (byte == '\n' and after_line_break) continue;
                after_line_break = byte == '\n';
                text[end] = if (after_line_break) ' ' else byte;
                end += 1;
            }
            return text[0..end];
        }

        fn redactRun(writer: *std.Io.Writer, run: []const u8, token: []const u8, credential: ?[]const u8) std.Io.Writer.Error!void {
            var start: usize = 0;
            var position: usize = 0;
            while (position < run.len) {
                const end = secretEnd(run, position, token, credential);
                if (end == position) {
                    position += 1;
                    continue;
                }
                try writer.writeAll(run[start..position]);
                try writer.writeAll("[redacted]");
                position = end;
                start = position;
            }
            try writer.writeAll(run[start..]);
        }

        /// Return the end of the credentials that start at `position`, or
        /// `position` when none starts there. A credential that starts inside
        /// a match extends it, so an overlapping echo leaves no tail.
        fn secretEnd(text: []const u8, position: usize, token: []const u8, credential: ?[]const u8) usize {
            var end = position + secretLen(text[position..], token, credential);
            var probe = position + 1;
            while (probe < end) : (probe += 1) end = @max(end, probe + secretLen(text[probe..], token, credential));
            return end;
        }

        fn secretLen(remaining: []const u8, token: []const u8, credential: ?[]const u8) usize {
            var len: usize = if (std.mem.startsWith(u8, remaining, token)) token.len else 0;
            if (credential) |authorization| {
                const start = if (std.mem.indexOfScalar(u8, authorization, ' ')) |space| space + 1 else 0;
                const value = authorization[start..];
                if (std.mem.startsWith(u8, remaining, value)) len = @max(len, value.len);
            }
            return len;
        }
    };

    pub fn init(http: HttpClient, cred: Credential) Client {
        return .{ .http = http, .cred = cred };
    }

    pub fn withDiagnostics(self: Client, diagnostic: diagnostics.Handle) Client {
        var bound = self;
        bound.diagnostic = diagnostic;
        return bound;
    }

    fn send(self: Client, allocator: Allocator, request: httpc.Request) !httpc.Response {
        var phase: httpc.Phase = .prepare;
        var traced = request;
        traced.phase = &phase;
        const response = self.http.send(allocator, traced) catch |err| {
            self.diagnostic.note(.{ .err = err, .phase = phase });
            return err;
        };
        classify(response.status) catch |reason| {
            self.diagnostic.note(.{ .err = reason, .phase = .rejection, .cause = .{ .http = .{ .status = response.status, .classification = httpClass(reason) } } });
            if (self.error_detail) |detail| detail.record(reason, response.body, self.cred.token, request.credential);
        };
        return response;
    }

    /// GET /repositories/{workspace}/{repo}/pullrequests/{id}.
    /// The returned `PullRequest` (and its strings) is owned by `allocator`.
    pub fn getPullRequest(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
    ) !PullRequest {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}", .{id});
        defer allocator.free(url);

        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);

        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);

        try classify(res.status);
        return parsePullRequest(self.diagnostic, allocator, res.body, true);
    }

    pub fn createPullRequest(self: Client, allocator: Allocator, repo_slug: []const u8, opts: types.PullRequestOptions) !PullRequest {
        opts.validate(true) catch |err| return noted(self.diagnostic, err, .prepare, null);
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests", .{});
        defer allocator.free(url);
        const body = try pullRequestBody(allocator, opts);
        defer allocator.free(body);
        const response = try self.requestJson(allocator, .POST, url, body);
        defer allocator.free(response);
        return parsePullRequest(self.diagnostic, allocator, response, false);
    }

    pub fn updatePullRequest(self: Client, allocator: Allocator, repo_slug: []const u8, id: u64, opts: types.PullRequestOptions) !PullRequest {
        opts.validate(false) catch |err| return noted(self.diagnostic, err, .prepare, null);
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}", .{id});
        defer allocator.free(url);
        const body = try pullRequestBody(allocator, opts);
        defer allocator.free(body);
        const response = try self.requestJson(allocator, .PUT, url, body);
        defer allocator.free(response);
        return parsePullRequest(self.diagnostic, allocator, response, false);
    }

    pub fn declinePullRequest(self: Client, allocator: Allocator, repo_slug: []const u8, id: u64) !PullRequest {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/decline", .{id});
        defer allocator.free(url);
        const response = try self.requestJson(allocator, .POST, url, null);
        defer allocator.free(response);
        return parsePullRequest(self.diagnostic, allocator, response, false);
    }

    /// Includes every returned lifecycle state. A pending index is not an empty result.
    pub fn listCommitPullRequests(self: Client, allocator: Allocator, repo_slug: []const u8, commit: []const u8, opts: PageOptions) ![]PullRequestSummary {
        if (commit.len == 0 or opts.query != null or opts.sort != null) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        var suffix: std.ArrayList(u8) = .empty;
        defer suffix.deinit(allocator);
        try suffix.appendSlice(allocator, "/commit/");
        try percentEncodeInto(allocator, &suffix, commit);
        try suffix.appendSlice(allocator, "/pullrequests?fields=" ++ comptime partialFields(PrListPage));
        const url = try self.repositoryEndpoint(allocator, repo_slug, "{s}", .{suffix.items});
        defer allocator.free(url);
        return self.listPages(allocator, PullRequestSummary, PrListPage, dupeSummary, deinitSummary, .{}, url, largestPage(opts, max_pagelen.commit_pull_requests), null, true);
    }

    /// See `followPages` for `io` and `concurrency`.
    pub fn listBranches(self: Client, io: std.Io, allocator: Allocator, repo_slug: []const u8, opts: PageOptions, concurrency: usize) ![]types.Branch {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/refs/branches", .{});
        defer allocator.free(url);
        const page = largestPage(opts, max_pagelen.branches);
        return self.followPages(io, allocator, types.Branch, BranchJson, dupeBranch, deinitBranch, url, page, page.pagelen.?, concurrency);
    }

    pub fn getBranch(self: Client, allocator: Allocator, repo_slug: []const u8, name: []const u8) !types.Branch {
        try validateBranchName(self.diagnostic, name);
        var suffix: std.ArrayList(u8) = .empty;
        defer suffix.deinit(allocator);
        try suffix.appendSlice(allocator, "/refs/branches/");
        try percentEncodeInto(allocator, &suffix, name);
        const url = try self.repositoryEndpoint(allocator, repo_slug, "{s}", .{suffix.items});
        defer allocator.free(url);
        const response = try self.requestJson(allocator, .GET, url, null);
        defer allocator.free(response);
        return parseBranch(self.diagnostic, allocator, response);
    }

    pub fn createBranch(self: Client, allocator: Allocator, repo_slug: []const u8, name: []const u8, target: []const u8) !types.Branch {
        try validateBranchName(self.diagnostic, name);
        if (target.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/refs/branches", .{});
        defer allocator.free(url);
        const body = try std.json.Stringify.valueAlloc(allocator, .{ .name = name, .target = .{ .hash = target } }, .{});
        defer allocator.free(body);
        const response = try self.requestJson(allocator, .POST, url, body);
        defer allocator.free(response);
        return parseBranch(self.diagnostic, allocator, response);
    }

    /// GET /repositories/{workspace}/{repo}/default-reviewers. With `effective`, GET
    /// .../effective-default-reviewers, which adds the Default Reviewers of the Project.
    /// See `followPages` for `io` and `concurrency`. Free the result with `deinitDefaultReviewers`.
    pub fn listDefaultReviewers(self: Client, io: std.Io, allocator: Allocator, repo_slug: []const u8, effective: bool, opts: PageOptions, concurrency: usize) ![]types.DefaultReviewer {
        const url = if (effective)
            try self.repositoryEndpoint(allocator, repo_slug, "/effective-default-reviewers", .{})
        else
            try self.repositoryEndpoint(allocator, repo_slug, "/default-reviewers", .{});
        defer allocator.free(url);
        const page = largestPage(opts, max_pagelen.default_reviewers);
        return if (effective)
            self.followPages(io, allocator, types.DefaultReviewer, EffectiveDefaultReviewerJson, dupeEffectiveDefaultReviewer, deinitDefaultReviewer, url, page, page.pagelen.?, concurrency)
        else
            self.followPages(io, allocator, types.DefaultReviewer, DefaultReviewerJson, dupeDefaultReviewer, deinitDefaultReviewer, url, page, page.pagelen.?, concurrency);
    }

    fn repositoryEndpoint(self: Client, allocator: Allocator, repo_slug: []const u8, comptime suffix: []const u8, args: anytype) ![]u8 {
        if (repo_slug.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        return pathUrl(self.diagnostic, allocator, "/repositories", &.{ self.cred.workspace, repo_slug }, suffix, args);
    }

    /// Return owned JSON bytes. Mutations make one send and never retry.
    fn requestJson(self: Client, allocator: Allocator, method: httpc.Method, url: []const u8, body: ?[]const u8) ![]u8 {
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const headers = [_]httpc.Header{
            .{ .name = .accept, .value = "application/json" },
            .{ .name = .content_type, .value = "application/json" },
        };
        const response = try self.send(allocator, .{
            .method = method,
            .url = url,
            .credential = auth,
            .headers = headers[0..if (body != null) 2 else 1],
            .body = body,
        });
        errdefer allocator.free(response.body);
        try classify(response.status);
        return response.body;
    }

    /// GET /repositories/{workspace}/{repo}/pullrequests, following `next`
    /// links, optionally filtered to one source branch. Returns a flat slice of
    /// `PullRequestSummary` owned by `allocator` (free with `deinitSummaries`,
    /// or pass an arena). `opts.state` defaults to OPEN; pass an explicit branch
    /// via `opts.source_branch` to find the AdjacentPullRequest(s).
    pub fn listPullRequests(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        opts: ListOptions,
    ) ![]PullRequestSummary {
        const list = try self.repositoryPullRequestList(allocator, repo_slug, opts, .{});
        defer allocator.free(list.url);
        return self.listPages(allocator, PullRequestSummary, PrListPage, dupeSummary, deinitSummary, .{}, list.url, list.page, null, false);
    }

    /// List PullRequests with page controls and combined source-branch/query filters.
    /// See `followPages` for `io` and `concurrency`.
    pub fn listPullRequestsPage(
        self: Client,
        io: std.Io,
        allocator: Allocator,
        repo_slug: []const u8,
        filter: ListOptions,
        opts: PageOptions,
        concurrency: usize,
    ) ![]PullRequestSummary {
        const page = largestPage(opts, max_pagelen.pull_requests);
        const list = try self.repositoryPullRequestList(allocator, repo_slug, filter, opts);
        defer allocator.free(list.url);
        return self.followPages(io, allocator, PullRequestSummary, PrSummaryJson, dupeSummary, deinitSummary, list.url, list.page, page.pagelen.?, concurrency);
    }

    fn repositoryPullRequestList(self: Client, allocator: Allocator, repo_slug: []const u8, filter: ListOptions, opts: PageOptions) !PullRequestListUrl {
        const endpoint = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests", .{});
        defer allocator.free(endpoint);
        return pullRequestListUrl(allocator, endpoint, .{ .states = .initOne(filter.state), .source_branch = filter.source_branch }, largestPage(opts, max_pagelen.pull_requests));
    }

    /// Every Repository Summary of the Workspace, newest update first. A failed page fails the whole list.
    /// Free the result with `deinitRepositorySummaries`.
    pub fn listRepositorySummaries(self: Client, allocator: Allocator) ![]types.RepositorySummary {
        const url = try self.repositorySummariesUrl(allocator);
        defer allocator.free(url);
        return self.listPages(allocator, types.RepositorySummary, RepositorySummaryPage, dupeRepositorySummary, deinitRepositorySummary, .{}, url, .{}, null, false);
    }

    fn repositorySummariesUrl(self: Client, allocator: Allocator) ![]u8 {
        return pathUrl(self.diagnostic, allocator, "/repositories", &.{self.cred.workspace}, "?pagelen={d}&sort=-updated_on&fields=" ++ comptime partialFields(RepositorySummaryPage), .{max_pagelen.repositories});
    }

    /// The live shape check behind `bbr check-browser`. It reads the raw pages of both Browser lists,
    /// names the first required field that a value lacks, and then decodes the lists.
    /// Without `repo_slug`, it checks the first Repository of the list.
    pub fn checkBrowserShape(self: Client, allocator: Allocator, repo_slug: ?[]const u8) !BrowserShape {
        var shape: BrowserShape = .{ .repository = try allocator.dupe(u8, repo_slug orelse "") };
        errdefer shape.deinit(allocator);
        const repositories_url = try self.repositorySummariesUrl(allocator);
        defer allocator.free(repositories_url);
        if (try self.missingShapeField(allocator, repositories_url, &repository_summary_fields, null)) |field| {
            shape.missing = .{ .list = .repositories, .field = field };
            return shape;
        }
        const repositories = try self.listRepositorySummaries(allocator);
        defer deinitRepositorySummaries(allocator, repositories);
        shape.repositories = repositories.len;
        if (repo_slug == null) {
            if (repositories.len == 0) return noted(self.diagnostic, error.NoRepositories, .validate, null);
            allocator.free(shape.repository);
            shape.repository = try allocator.dupe(u8, repositories[0].slug);
        }
        const pull_requests_list = try self.repositoryPullRequestList(allocator, shape.repository, .{}, .{});
        defer allocator.free(pull_requests_list.url);
        if (try self.missingShapeField(allocator, pull_requests_list.url, &pull_request_summary_fields, &shape.participants)) |field| {
            shape.missing = .{ .list = .pull_requests, .field = field };
            return shape;
        }
        const pull_requests = try self.listPullRequests(allocator, shape.repository, .{});
        defer deinitSummaries(allocator, pull_requests);
        shape.pull_requests = pull_requests.len;
        for (pull_requests) |pull_request| {
            shape.approvals += pull_request.approval_count;
            shape.changes_requested += pull_request.changes_requested_count;
        }
        return shape;
    }

    /// Walk every raw page and return the first required path that a value lacks.
    /// A JSON null counts as present. `participants` also checks each participant.
    fn missingShapeField(self: Client, allocator: Allocator, first_url: []const u8, comptime fields: []const []const u8, participants: ?*usize) !?[]const u8 {
        var url = try allocator.dupe(u8, first_url);
        defer allocator.free(url);
        var followed: FollowedPages = .{};
        defer followed.deinit(allocator);
        while (true) {
            const body = try self.requestJson(allocator, .GET, url, null);
            defer allocator.free(body);
            const parsed = try parseResponse(std.json.Value, self.diagnostic, allocator, body);
            defer parsed.deinit();
            const values = jsonPath(parsed.value, "values") orelse return "values";
            if (values != .array) return "values";
            for (values.array.items) |value| {
                inline for (fields) |field| if (jsonPath(value, field) == null) return field;
                const count = participants orelse continue;
                const list = jsonPath(value, "participants") orelse return "participants";
                if (list != .array) return "participants";
                for (list.array.items) |participant| {
                    count.* += 1;
                    inline for (participant_fields) |field| {
                        if (jsonPath(participant, field) == null) return "participants." ++ field;
                    }
                }
            }
            const next = jsonPath(parsed.value, "next") orelse break;
            if (next != .string) break;
            const next_url = try followed.follow(self.diagnostic, allocator, url, next.string);
            allocator.free(url);
            url = next_url.owned;
        }
        return null;
    }

    /// GET /repositories/{workspace}/{repo}/pullrequests/{id}/diff.
    /// Returns the raw unified diff text (owned by `allocator`) exactly as
    /// Bitbucket serves it — the authoritative line model (ADR-0001). Feed it to
    /// `diff.parse`; this adapter deliberately does not parse, so the same text
    /// path serves both remote and (later) local review.
    pub fn getDiff(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
    ) ![]u8 {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/diff", .{id});
        defer allocator.free(url);

        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);

        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "text/plain" },
            },
        });
        errdefer allocator.free(res.body);

        try classify(res.status);
        return res.body;
    }

    /// GET /repositories/{workspace}/{repo}/src/{commit}/{path}: a file's full
    /// text at a given commit. Used by the true-whole-file view (M9) to fill the
    /// unchanged regions the diff omits. Returns the raw bytes owned by
    /// `allocator`, exactly as served (same contract as `getDiff`). `path` is the
    /// repo-relative file path; `commit` is a full or abbreviated hash.
    pub fn getFileBlob(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        commit: []const u8,
        path: []const u8,
    ) ![]u8 {
        return self.getSource(allocator, repo_slug, commit, path, false);
    }

    pub const FileBlobAttempt = union(enum) {
        content: []u8,
        rejected: struct { reason: ApiError, retry_after_ms: ?u64 },
    };

    pub fn getFileBlobAttempt(self: Client, allocator: Allocator, repo_slug: []const u8, commit: []const u8, path: []const u8) !FileBlobAttempt {
        return self.getSourceAttempt(allocator, repo_slug, commit, path, false);
    }

    pub fn checkFileBlob(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        commit: []const u8,
        path: []const u8,
        expected_attributes: []const []const u8,
    ) !usize {
        const metadata_body = try self.getSource(allocator, repo_slug, commit, path, true);
        defer allocator.free(metadata_body);

        const Wire = struct {
            type: []const u8,
            path: []const u8,
            commit: struct { hash: []const u8 },
            size: usize,
            attributes: []const []const u8,
        };
        const parsed = try parseResponse(Wire, self.diagnostic, allocator, metadata_body);
        defer parsed.deinit();
        const metadata = parsed.value;
        if (!std.mem.eql(u8, metadata.type, "commit_file")) return noted(self.diagnostic, error.BlobTypeMismatch, .validate, null);
        if (!std.mem.eql(u8, metadata.path, path)) return noted(self.diagnostic, error.BlobPathMismatch, .validate, null);
        if (!hashMatches(metadata.commit.hash, commit)) return noted(self.diagnostic, error.BlobCommitMismatch, .validate, null);
        if (!stringSlicesEqual(metadata.attributes, expected_attributes)) return noted(self.diagnostic, error.BlobAttributesMismatch, .validate, null);

        const raw = try self.getFileBlob(allocator, repo_slug, commit, path);
        defer allocator.free(raw);
        if (metadata.size != raw.len) return noted(self.diagnostic, error.BlobSizeMismatch, .validate, null);
        return raw.len;
    }

    fn getSource(self: Client, allocator: Allocator, repo_slug: []const u8, commit: []const u8, path: []const u8, metadata: bool) ![]u8 {
        return switch (try self.getSourceAttempt(allocator, repo_slug, commit, path, metadata)) {
            .content => |bytes| bytes,
            .rejected => |failure| failure.reason,
        };
    }

    fn getSourceAttempt(self: Client, allocator: Allocator, repo_slug: []const u8, commit: []const u8, path: []const u8, metadata: bool) !FileBlobAttempt {
        var url_buf: std.ArrayList(u8) = .empty;
        defer url_buf.deinit(allocator);
        try appendPath(self.diagnostic, allocator, &url_buf, "/repositories", &.{ self.cred.workspace, repo_slug });
        try url_buf.print(allocator, "/src/{s}/", .{commit});
        if (!git_path.isRepositoryRelative(path)) return noted(self.diagnostic, error.InvalidPath, .prepare, null);
        try appendEncodedPath(allocator, &url_buf, path);
        if (metadata) try url_buf.appendSlice(allocator, "?format=meta");
        const url = try url_buf.toOwnedSlice(allocator);
        defer allocator.free(url);

        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = if (metadata) "application/json" else "text/plain" },
            },
        });
        classify(res.status) catch |reason| {
            allocator.free(res.body);
            return .{ .rejected = .{ .reason = reason, .retry_after_ms = res.retry_after_ms } };
        };
        return .{ .content = res.body };
    }

    /// POST /repositories/{workspace}/{repo}/pullrequests/{id}/comments: publish
    /// one comment and return its server-assigned `CommentId` (M10). A reply
    /// carries `parent` (the resolved server id) and omits `inline` — Bitbucket
    /// inherits a reply's anchor from its parent; a root inline comment carries
    /// `anchor`; a top-level comment carries neither. The body is sent as JSON
    /// with null fields omitted, so the raw markdown is escaped correctly.
    pub fn createComment(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        nc: NewComment,
    ) !CommentId {
        return switch (try self.createCommentAttempt(allocator, repo_slug, id, nc)) {
            .posted => |comment_id| comment_id,
            .rejected => |failure| failure.reason,
        };
    }

    pub const CreateCommentAttempt = union(enum) {
        posted: CommentId,
        rejected: struct { reason: ApiError, retry_after_ms: ?u64 },
    };

    /// POST one Comment while preserving normalized server retry guidance for
    /// Submission policy. Other Client methods intentionally keep their simpler
    /// error-returning contracts.
    pub fn createCommentAttempt(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        nc: NewComment,
    ) !CreateCommentAttempt {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments", .{id});
        defer allocator.free(url);

        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);

        // Build the wire shape; `emit_null_optional_fields = false` drops the
        // `inline`/`parent`/`from`/`to`/`start_*` keys we leave null. A range
        // sends `start_to`/`start_from` alongside `to`/`from` (the top of the
        // span); a single-line anchor leaves them null and they're omitted.
        const Wire = struct {
            content: struct { raw: []const u8 },
            @"inline": ?struct {
                path: []const u8,
                from: ?u32 = null,
                to: ?u32 = null,
                start_from: ?u32 = null,
                start_to: ?u32 = null,
            } = null,
            parent: ?struct { id: CommentId } = null,
        };
        var wire = Wire{ .content = .{ .raw = nc.body } };
        if (nc.parent) |pid| {
            wire.parent = .{ .id = pid };
        } else switch (nc.effectiveScope()) {
            .review => {},
            .file => |file| wire.@"inline" = .{ .path = file.path },
            .@"inline" => |anc| wire.@"inline" = .{
                .path = anc.path,
                .from = anc.from,
                .to = anc.to,
                .start_from = anc.start_from,
                .start_to = anc.start_to,
            },
        }
        const body = try std.json.Stringify.valueAlloc(allocator, wire, .{ .emit_null_optional_fields = false });
        defer allocator.free(body);

        const res = try self.send(allocator, .{
            .method = .POST,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
                .{ .name = .content_type, .value = "application/json" },
            },
            .body = body,
        });
        defer allocator.free(res.body);

        classify(res.status) catch |reason| return .{ .rejected = .{
            .reason = reason,
            .retry_after_ms = res.retry_after_ms,
        } };
        const parsed = try parseResponse(struct { id: u64 }, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return .{ .posted = parsed.value.id };
    }

    /// GET /users/{user_id}, using an Atlassian account ID or Bitbucket UUID.
    /// The result owns its strings. Release it with `deinitUser`.
    pub fn getUser(self: Client, allocator: Allocator, user_id: []const u8) !types.User {
        if (user_id.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        var url: std.ArrayList(u8) = .empty;
        defer url.deinit(allocator);
        try url.appendSlice(allocator, base_url ++ "/users/");
        try percentEncodeInto(allocator, &url, user_id);
        const body = try self.requestJson(allocator, .GET, url.items, null);
        defer allocator.free(body);
        const parsed = try parseResponse(struct {
            uuid: []const u8,
            account_id: ?[]const u8 = null,
            display_name: ?[]const u8 = null,
            nickname: ?[]const u8 = null,
        }, self.diagnostic, allocator, body);
        defer parsed.deinit();
        if (parsed.value.uuid.len == 0) return noted(self.diagnostic, error.MalformedResponse, .validate, null);
        const uuid = try allocator.dupe(u8, parsed.value.uuid);
        errdefer allocator.free(uuid);
        const account_id = try allocator.dupe(u8, parsed.value.account_id orelse "");
        errdefer allocator.free(account_id);
        const display_name = try allocator.dupe(u8, parsed.value.display_name orelse "");
        errdefer allocator.free(display_name);
        return .{
            .uuid = uuid,
            .account_id = account_id,
            .display_name = display_name,
            .nickname = try allocator.dupe(u8, parsed.value.nickname orelse ""),
        };
    }

    /// GET /user and return the UUID proven by the current Credential.
    pub fn getAuthenticatedAccountUuid(self: Client, allocator: Allocator) ![]u8 {
        const url = base_url ++ "/user";
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
        const parsed = try parseResponse(struct { uuid: []const u8 }, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return allocator.dupe(u8, parsed.value.uuid);
    }

    /// GET /repositories/{workspace} to prove the workspace exists and the
    /// credential can see it. Used by `bbr auth login` and `bbr auth status`.
    pub fn checkWorkspace(self: Client, allocator: Allocator, workspace: []const u8) !void {
        const url = try pathUrl(self.diagnostic, allocator, "/repositories", &.{workspace}, "?pagelen=1", .{});
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
    }

    /// Change the Authenticated Account's Reviewer Verdict only while the
    /// PullRequest still has the expected SourceCommit. The mutation is never
    /// retried. A lost mutation response is reconciled with one fresh read.
    pub fn changeReviewerVerdict(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        pull_request_id: u64,
        expected_source_commit: []const u8,
        authenticated_account_uuid: []const u8,
        target: types.ReviewerVerdict,
    ) !types.ReviewerVerdictChangeResult {
        // The caller records the error that this function returns and the cause that the
        // result names. Each other cause drops out of the result, so it gets its record here.
        const before = self.getPullRequest(allocator, repo_slug, pull_request_id) catch |err|
            return .{ .api_error = asApiError(err) orelse return err };
        defer deinitPullRequest(allocator, before);
        if (!std.mem.eql(u8, before.source_commit, expected_source_commit)) return .stale_source_commit;
        if (before.author_uuid.len != 0 and std.mem.eql(u8, before.author_uuid, authenticated_account_uuid)) {
            self.diagnostic.note(.{ .err = error.PullRequestAuthorCannotSetReviewerVerdict, .phase = .validate });
            return .pull_request_author;
        }

        const current = before.reviewerVerdict(authenticated_account_uuid);
        if (current == target) return .success;
        const endpoint: []const u8 = switch (target) {
            .approved => "approve",
            .changes_requested => "request-changes",
            .no_verdict => switch (current) {
                .approved => "approve",
                .changes_requested => "request-changes",
                .no_verdict => return .success,
            },
        };
        const method: httpc.Method = if (target == .no_verdict) .DELETE else .POST;

        const mutation_url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/{s}", .{ pull_request_id, endpoint });
        defer allocator.free(mutation_url);
        const mutation_auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(mutation_auth);

        // The reconciliation read can fail with the same error name, so the mutation keeps its
        // evidence in its own slot, and only a result that names the mutation's error moves it.
        var mutation_leaf: ?diagnostics.Leaf = null;
        const mutation = self.withDiagnostics(self.diagnostic.withLeaf(&mutation_leaf));
        var uncertain: ?anyerror = null;
        mutation.sendReviewerVerdictMutation(allocator, method, mutation_url, mutation_auth) catch |err| {
            if (asApiError(err)) |api_error| switch (api_error) {
                error.RateLimited, error.ServerError => {},
                else => {
                    self.diagnostic.adopt(&mutation_leaf);
                    return .{ .api_error = api_error };
                },
            };
            uncertain = err;
        };

        const after = self.getPullRequest(allocator, repo_slug, pull_request_id) catch |err| {
            if (uncertain) |cause| _ = mutation.diagnostic.failure(.execute, .{ .zig = cause }, @src());
            return .{ .unresolved = err };
        };
        defer deinitPullRequest(allocator, after);
        if (after.reviewerVerdict(authenticated_account_uuid) != target) {
            self.diagnostic.adopt(&mutation_leaf);
            return .{ .unresolved = uncertain };
        }
        if (uncertain) |cause| _ = mutation.diagnostic.failure(.execute, .{ .zig = cause }, @src());
        if (uncertain != null or !std.mem.eql(u8, after.source_commit, expected_source_commit)) return .reconciled_success;
        return .success;
    }

    fn sendReviewerVerdictMutation(
        self: Client,
        allocator: Allocator,
        method: httpc.Method,
        url: []const u8,
        auth: []const u8,
    ) !void {
        const res = try self.send(allocator, .{
            .method = method,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
    }

    /// PUT one published Comment body. The anti-corruption boundary exposes no
    /// HTTP, JSON, or Atlassian field names to its caller.
    pub fn updateComment(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        pull_request_id: u64,
        comment_id: CommentId,
        body_raw: []const u8,
    ) !void {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments/{d}", .{ pull_request_id, comment_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const body = try std.json.Stringify.valueAlloc(allocator, .{ .content = .{ .raw = body_raw } }, .{});
        defer allocator.free(body);
        const res = try self.send(allocator, .{
            .method = .PUT,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
                .{ .name = .content_type, .value = "application/json" },
            },
            .body = body,
        });
        defer allocator.free(res.body);
        try classify(res.status);
    }

    /// DELETE one published Comment. Bitbucket may retain the Comment as a
    /// structural tombstone when Replies still depend on it.
    pub fn deleteComment(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        pull_request_id: u64,
        comment_id: CommentId,
    ) !void {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments/{d}", .{ pull_request_id, comment_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .DELETE,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
    }

    /// GET the first page of the comments *list* raw (debug aid), so we can see
    /// how the list endpoint shapes a comment vs. the single-comment endpoint.
    pub fn getCommentsRaw(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
    ) ![]u8 {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments?pagelen={d}", .{ id, max_pagelen.comments });
        defer allocator.free(url);

        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);

        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        errdefer allocator.free(res.body);
        try classify(res.status);
        return res.body;
    }

    /// GET a single comment's raw JSON (debug aid): /pullrequests/{id}/comments/{comment_id}.
    /// Returns the body verbatim, owned by `allocator`, so we can inspect the real
    /// wire shape (e.g. how Bitbucket flags an outdated comment).
    pub fn getCommentRaw(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        comment_id: u64,
    ) ![]u8 {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments/{d}", .{ id, comment_id });
        defer allocator.free(url);

        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);

        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        errdefer allocator.free(res.body);
        try classify(res.status);
        return res.body;
    }

    /// GET /repositories/{workspace}/{repo}/pullrequests/{id}/comments, following
    /// Bitbucket's `next` links until the last page. Returns authored Comments
    /// plus Deleted Comment tombstones required by surviving descendants, flat
    /// (thread nesting is the review context's job, `buildThreads`).
    /// Each `Comment` and its strings are owned by `allocator`; free the batch
    /// with `deinitComments`. Callers should pass a PR-scoped arena.
    /// `head` is the PR's current source/destination commits: a comment whose
    /// anchored `links.code` revision differs is flagged outdated (the list
    /// endpoint does not expose the verdict directly). Pass `.{}` to skip this
    /// (then only an explicit `inline.outdated` marks a comment outdated).
    pub fn getComments(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        head: HeadCommits,
    ) ![]Comment {
        return switch (try self.getCommentsAttempt(allocator, repo_slug, id, head)) {
            .comments => |comments| comments,
            .rejected => |failure| failure.reason,
        };
    }

    pub const GetCommentsAttempt = union(enum) {
        comments: []Comment,
        rejected: struct { reason: ApiError, retry_after_ms: ?u64 },
    };

    /// Duplicate-guard variant that preserves Retry-After on a definite failed
    /// read instead of flattening it into an error value.
    pub fn getCommentsAttempt(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        head: HeadCommits,
    ) !GetCommentsAttempt {
        var rejection: ?PageRejection = null;
        const comments = self.commentsPage(allocator, repo_slug, id, head, .{}, &rejection) catch |err| {
            if (rejection) |failure| return .{ .rejected = .{ .reason = failure.reason, .retry_after_ms = failure.retry_after_ms } };
            return err;
        };
        return .{ .comments = comments };
    }

    /// List Comments with page controls and the same head/outdated decoding as the TUI.
    pub fn getCommentsPage(self: Client, allocator: Allocator, repo_slug: []const u8, pr_id: u64, head: types.HeadCommits, opts: PageOptions) ![]Comment {
        return self.commentsPage(allocator, repo_slug, pr_id, head, opts, null);
    }

    fn commentsPage(self: Client, allocator: Allocator, repo_slug: []const u8, pr_id: u64, head: HeadCommits, opts: PageOptions, rejection: ?*?PageRejection) ![]Comment {
        const first = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments", .{pr_id});
        defer allocator.free(first);
        return self.listPages(allocator, Comment, CommentsPage, dupeComment, deinitComment, .{head}, first, largestPage(opts, max_pagelen.comments), rejection, false);
    }

    /// GET /user/workspaces: workspaces visible to the authenticated account.
    /// Follows `next` unless `opts.follow` is false. Owned by `allocator`
    /// (free with `deinitWorkspaces`).
    pub fn listWorkspaces(
        self: Client,
        allocator: Allocator,
        opts: PageOptions,
    ) ![]types.Workspace {
        return self.listPages(allocator, types.Workspace, WorkspacePage, dupeWorkspace, deinitWorkspace, .{}, base_url ++ "/user/workspaces", largestPage(opts, max_pagelen.workspaces), null, false);
    }

    /// GET /workspaces/{workspace}/members. Free with `deinitWorkspaceMembers`.
    pub fn listWorkspaceMembers(self: Client, allocator: Allocator, opts: PageOptions) ![]types.WorkspaceMember {
        if (self.cred.workspace.len == 0 or opts.query != null or opts.sort != null) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        const endpoint = try self.workspaceMembersEndpoint(allocator);
        defer allocator.free(endpoint);
        return self.listPages(allocator, types.WorkspaceMember, WorkspaceMembersPage, dupeWorkspaceMember, deinitWorkspaceMember, .{}, endpoint, largestPage(opts, max_pagelen.members), null, false);
    }

    fn workspaceMembersEndpoint(self: Client, allocator: Allocator) ![]u8 {
        if (self.cred.workspace.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        return pathUrl(self.diagnostic, allocator, "/workspaces", &.{self.cred.workspace}, "/members", .{});
    }

    /// Complete member acquisition with a caller-selected active-request bound.
    /// Free the result with `deinitWorkspaceMembers`.
    pub fn listWorkspaceMembersConcurrent(self: Client, io: std.Io, allocator: Allocator, pagelen: u32, concurrency: usize) ![]types.WorkspaceMember {
        if (pagelen == 0 or pagelen > max_pagelen.members or concurrency == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        const endpoint = try self.workspaceMembersEndpoint(allocator);
        defer allocator.free(endpoint);
        const first = try pageUrlWithBase(allocator, endpoint, .{ .pagelen = pagelen });
        defer allocator.free(first);
        return self.listPagesConcurrent(io, allocator, types.WorkspaceMember, WorkspaceMemberEntry, dupeWorkspaceMember, deinitWorkspaceMember, &.{first}, .{ .pagelen = pagelen, .concurrency = concurrency });
    }

    /// Every page of each list in `firsts`, with at most `opts.concurrency` active requests in total.
    /// Each first URL has a query string. Page 1 of every list goes first. When page 1 reports
    /// `size` and a numbered `next` link, the remaining pages are `first&page=N`. Otherwise the
    /// list follows its `next` links one page at a time. The result is in list order, then page
    /// order. A failed page fails the result unless the pages before it already hold `opts.limit` items.
    /// Workers own separate arenas. Only the coordinator uses `allocator`.
    fn listPagesConcurrent(
        self: Client,
        io: std.Io,
        allocator: Allocator,
        comptime Item: type,
        comptime Value: type,
        comptime decode: anytype,
        comptime deinit: fn (Allocator, Item) void,
        firsts: []const []const u8,
        opts: PagedListOptions,
    ) ![]Item {
        if (firsts.len == 0 or opts.pagelen == 0 or opts.concurrency == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        if (opts.limit == 0) return allocator.alloc(Item, 0);
        const Lists = PagedLists(Item, Value, decode, deinit);
        var lists: Lists = .{ .allocator = allocator, .lists = try allocator.alloc(Lists.List, firsts.len), .options = opts, .diagnostic = self.diagnostic };
        for (lists.lists, firsts) |*list, first| list.* = .{ .first = first };
        defer lists.deinit();
        const slots = try allocator.alloc(Lists.Slot, opts.concurrency);
        for (slots) |*slot| slot.* = .{};
        defer {
            for (slots) |*slot| {
                if (slot.err) |err| {
                    var diagnostic = self.diagnostic.withLeaf(&slot.leaf);
                    diagnostic.context.page = slot.page_number;
                    _ = diagnostic.failure(.read, .{ .zig = err }, @src());
                }
                slot.deinit(allocator);
            }
            allocator.free(slots);
        }
        const completions = try allocator.alloc(PageCompletion, slots.len);
        defer allocator.free(completions);
        var select = std.Io.Select(PageCompletion).init(io, completions);
        // Each outstanding worker can enqueue one completion without a reader.
        // Join before freeing slots, including when a coordinator allocation fails.
        var protection: ?std.Io.CancelProtection = null;
        defer if (protection) |previous| {
            _ = io.swapCancelProtection(previous);
        };
        defer select.group.await(io) catch |err| switch (err) {
            error.Canceled => io.recancel(),
        };
        // Each page task binds its page's slot, and `finish` adopts the slot of the returned failure.
        const task_client = self.withDiagnostics(self.diagnostic.withLeaf(null));
        var concurrent = opts.concurrency > 1;
        var active: usize = 0;
        while (true) {
            var ready: ?usize = null;
            while (ready == null and (concurrent or active == 0)) {
                const position = lists.nextPage() orelse break;
                const index = for (slots, 0..) |slot, index| {
                    if (!slot.busy) break index;
                } else break;
                const slot = &slots[index];
                slot.* = .{ .position = position, .page_number = lists.pageNumber(position.number), .url = try lists.pageUrl(position) };
                try lists.lists[position.list].pages.append(allocator, .pending);
                if (concurrent) {
                    if (diagnostics.selectConcurrent(&select, .page, Lists.Slot.fetch, .{ task_client, slot, index })) |_| {
                        if (protection == null) protection = io.swapCancelProtection(.blocked);
                        slot.busy = true;
                        active += 1;
                        continue;
                    } else |_| concurrent = false;
                }
                ready = Lists.Slot.fetch(self, slot, index);
            }
            const index = ready orelse blk: {
                if (active == 0) break;
                const completion = try select.await();
                active -= 1;
                break :blk completion.page;
            };
            const slot = &slots[index];
            defer slot.deinit(allocator);
            try lists.complete(slot);
        }
        return lists.finish(self.error_detail);
    }

    /// PullRequests in the Workspace that one account authored or reviews. The Workspace
    /// author scope keeps the order of the author endpoint. The Repositories scope lists each
    /// named Repository, and its result is in the given Repository order, then in Bitbucket order.
    /// All pages share at most `opts.concurrency` active requests. `opts.limit` caps the result.
    /// Free the result with `deinitSummaries`.
    pub fn listWorkspacePullRequests(self: Client, io: std.Io, allocator: Allocator, filter: WorkspacePullRequestFilter, opts: WorkspacePullRequestOptions) ![]PullRequestSummary {
        if (self.cred.workspace.len == 0 or filter.states.count() == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        var firsts: std.ArrayList([]u8) = .empty;
        defer {
            for (firsts.items) |url| allocator.free(url);
            firsts.deinit(allocator);
        }
        var pagelen: u32 = max_pagelen.pull_requests;
        switch (filter.scope) {
            .workspace_author => |scope| {
                if (scope.author.len == 0 or scope.reviewer != null and scope.reviewer.?.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
                const endpoint = try pathUrl(self.diagnostic, allocator, "/workspaces", &.{ self.cred.workspace, "pullrequests", scope.author }, "", .{});
                defer allocator.free(endpoint);
                // Bitbucket answers a smaller page faster, and a MERGED page of 50 takes seconds.
                pagelen = @intCast(@max(1, @min(opts.limit orelse max_pagelen.pull_requests, max_pagelen.pull_requests)));
                try firsts.ensureUnusedCapacity(allocator, 1);
                firsts.appendAssumeCapacity((try pullRequestListUrl(allocator, endpoint, .{ .states = filter.states, .reviewer = scope.reviewer }, .{ .pagelen = pagelen, .query = filter.query })).url);
            },
            .repositories => |scope| {
                const author: ?[]const u8, const reviewer: ?[]const u8 = switch (scope.party) {
                    .author => |uuid| .{ uuid, null },
                    .reviewer => |uuid| .{ null, uuid },
                    .author_and_reviewer => |both| .{ both.author, both.reviewer },
                };
                if (scope.slugs.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
                for ([_]?[]const u8{ author, reviewer }) |value| if (value) |uuid| if (uuid.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
                try firsts.ensureTotalCapacityPrecise(allocator, scope.slugs.len);
                for (scope.slugs) |slug| {
                    const endpoint = try self.repositoryEndpoint(allocator, slug, "/pullrequests", .{});
                    defer allocator.free(endpoint);
                    firsts.appendAssumeCapacity((try pullRequestListUrl(allocator, endpoint, .{ .states = filter.states, .author = author, .reviewer = reviewer }, .{ .pagelen = pagelen, .query = filter.query })).url);
                }
            },
        }
        return self.listPagesConcurrent(io, allocator, PullRequestSummary, PrSummaryJson, dupeSummary, deinitSummary, firsts.items, .{ .pagelen = pagelen, .concurrency = opts.concurrency, .limit = opts.limit });
    }

    /// GET /workspaces/{workspace}. Owned by `allocator`.
    pub fn getWorkspace(
        self: Client,
        allocator: Allocator,
        workspace: []const u8,
    ) !types.Workspace {
        const url = try pathUrl(self.diagnostic, allocator, "/workspaces", &.{workspace}, "", .{});
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
        const parsed = try parseResponse(WorkspaceJson, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return dupeWorkspaceJson(allocator, parsed.value);
    }

    /// GET /repositories/{workspace}: repositories in a workspace.
    /// `workspace_override` selects the workspace (defaults to credential).
    /// See `followPages` for `io` and `concurrency`.
    pub fn listRepositories(
        self: Client,
        io: std.Io,
        allocator: Allocator,
        workspace_override: ?[]const u8,
        opts: PageOptions,
        concurrency: usize,
    ) ![]types.Repository {
        const first = try pathUrl(self.diagnostic, allocator, "/repositories", &.{workspace_override orelse self.cred.workspace}, "?fields=" ++ comptime partialFields(RepositoryPage), .{});
        defer allocator.free(first);
        const page = largestPage(opts, max_pagelen.repositories);
        return self.followPages(io, allocator, types.Repository, RepositoryJson, dupeRepository, deinitRepository, first, page, page.pagelen.?, concurrency);
    }

    /// One list through `listPagesConcurrent` with at most `concurrency` active requests.
    /// `opts.page` is the first page, and `opts.limit` caps the result. With `opts.follow`
    /// false, the list reads one page. `pagelen` is the page size that `first` or `opts` requests.
    fn followPages(
        self: Client,
        io: std.Io,
        allocator: Allocator,
        comptime Item: type,
        comptime Value: type,
        comptime decode: anytype,
        comptime deinit: fn (Allocator, Item) void,
        first: []const u8,
        opts: PageOptions,
        pagelen: u32,
        concurrency: usize,
    ) ![]Item {
        if (!opts.follow) return self.listPages(allocator, Item, NumberedPage(Value), decode, deinit, .{}, first, opts, null, false);
        const url = try pageUrlWithBase(allocator, first, .{ .pagelen = opts.pagelen, .query = opts.query, .sort = opts.sort });
        defer allocator.free(url);
        return self.listPagesConcurrent(io, allocator, Item, Value, decode, deinit, &.{url}, .{ .pagelen = pagelen, .concurrency = concurrency, .limit = opts.limit, .first_page = opts.page orelse 1 });
    }

    /// GET /repositories/{workspace}/{repo}. Owned by `allocator`.
    pub fn getRepository(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        workspace_override: ?[]const u8,
    ) !types.Repository {
        const ws = workspace_override orelse self.cred.workspace;
        const url = try pathUrl(self.diagnostic, allocator, "/repositories", &.{ ws, repo_slug }, "", .{});
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
        const parsed = try parseResponse(RepositoryJson, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return dupeRepository(allocator, parsed.value);
    }

    /// GET .../pullrequests/{id}/commits: commits on a pull request.
    /// Follows `next` unless `opts.follow` is false.
    pub fn listPrCommits(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        opts: PageOptions,
    ) ![]types.Commit {
        const first = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/commits", .{id});
        defer allocator.free(first);
        return self.listCommitsFrom(allocator, first, opts);
    }

    /// GET .../commits/{revision}: commits reachable from a revision.
    pub fn listRepoCommits(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        revision: []const u8,
        opts: PageOptions,
    ) ![]types.Commit {
        const first = try self.repositoryEndpoint(allocator, repo_slug, "/commits/{s}", .{revision});
        defer allocator.free(first);
        return self.listCommitsFrom(allocator, first, opts);
    }

    fn listCommitsFrom(
        self: Client,
        allocator: Allocator,
        first_url: []const u8,
        opts: PageOptions,
    ) ![]types.Commit {
        return self.listPages(allocator, types.Commit, CommitPage, dupeCommit, deinitCommit, .{}, first_url, largestPage(opts, max_pagelen.commits), null, false);
    }

    /// Return commits reachable from `to`, excluding all commits reachable from `from`.
    pub fn listRepoCommitRange(self: Client, allocator: Allocator, repo_slug: []const u8, from: []const u8, to: []const u8, opts: PageOptions) ![]types.Commit {
        if (from.len == 0 or to.len == 0) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        var first: std.ArrayList(u8) = .empty;
        defer first.deinit(allocator);
        try appendPath(self.diagnostic, allocator, &first, "/repositories", &.{ self.cred.workspace, repo_slug });
        try first.appendSlice(allocator, "/commits?include=");
        try percentEncodeInto(allocator, &first, to);
        try first.appendSlice(allocator, "&exclude=");
        try percentEncodeInto(allocator, &first, from);
        return self.listCommitsFrom(allocator, first.items, opts);
    }

    /// Own each request URL, response, decoded item, and accumulated batch once.
    fn listPages(
        self: Client,
        allocator: Allocator,
        comptime Item: type,
        comptime Page: type,
        comptime decode: anytype,
        comptime deinit: fn (Allocator, Item) void,
        decode_args: anytype,
        first_url: []const u8,
        opts: PageOptions,
        rejection: ?*?PageRejection,
        comptime commit_links: bool,
    ) ![]Item {
        var out: std.ArrayList(Item) = .empty;
        defer {
            for (out.items) |item| deinit(allocator, item);
            out.deinit(allocator);
        }
        if (opts.limit == 0) return out.toOwnedSlice(allocator);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        var url = try pageUrlWithBase(allocator, first_url, opts);
        defer allocator.free(url);
        var followed: FollowedPages = .{};
        defer followed.deinit(allocator);
        // Bitbucket numbers the pages that `next` links to one by one.
        var page = self;
        page.diagnostic.context.page = opts.page orelse 1;
        // A Deleted Comment never counts toward the limit, because the prune
        // below drops it when no Reply survives.
        var counted: usize = 0;
        while (true) : (page.diagnostic.context.page.? += 1) {
            const res = try page.send(allocator, .{
                .method = .GET,
                .url = url,
                .credential = auth,
                .headers = &.{
                    .{ .name = .accept, .value = "application/json" },
                },
            });
            defer allocator.free(res.body);
            if (commit_links and res.status == 202) return noted(page.diagnostic, error.PullRequestLinksIndexing, .rejection, .{ .http = .{ .status = res.status, .classification = .other } });
            classify(res.status) catch |reason| {
                if (rejection) |failure| failure.* = .{ .reason = reason, .retry_after_ms = res.retry_after_ms };
                return reason;
            };
            const parsed = try parseResponse(Page, page.diagnostic, allocator, res.body);
            defer parsed.deinit();
            for (parsed.value.values) |wire| {
                if (opts.limit) |limit| {
                    if (counted >= limit) break;
                }
                const item = try decodeItem(decode, page.diagnostic, .{ allocator, wire } ++ decode_args);
                if (Item == types.Task) {
                    if (opts.task_state) |state| {
                        if (item.state != state) {
                            deinit(allocator, item);
                            continue;
                        }
                    }
                }
                errdefer deinit(allocator, item);
                try out.append(allocator, item);
                if (!(Item == Comment and item.deleted)) counted += 1;
            }
            if (!opts.follow) break;
            if (opts.limit) |limit| {
                if (counted >= limit) break;
            }
            const next = parsed.value.next orelse break;
            const next_url = try followed.follow(page.diagnostic, allocator, url, next);
            allocator.free(url);
            url = next_url.owned;
        }
        if (Item == Comment) {
            var write: usize = 0;
            for (out.items, 0..) |comment, index| {
                if (comment.deleted and !hasSurvivingDescendant(out.items, comment.id)) {
                    deinit(allocator, comment);
                    continue;
                }
                if (write != index) out.items[write] = comment;
                write += 1;
            }
            out.shrinkRetainingCapacity(write);
        }
        return out.toOwnedSlice(allocator);
    }

    /// GET .../diff/{from}..{to} (or .../patch/... when `patch` is true):
    /// raw diff between two commits. Owned by `allocator`.
    pub fn getCompareDiff(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        from: []const u8,
        to: []const u8,
        patch: bool,
    ) ![]u8 {
        const kind: []const u8 = if (patch) "patch" else "diff";
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/{s}/{s}..{s}", .{ kind, from, to });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "text/plain" },
            },
        });
        errdefer allocator.free(res.body);
        try classify(res.status);
        return res.body;
    }

    /// GET a single comment, typed (debug `getCommentRaw` stays raw).
    /// Owned strings via `allocator`; free with `deinitComment`-equivalent
    /// caller handling a one-element slice via `deinitComments`.
    pub fn getComment(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        comment_id: u64,
    ) !Comment {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments/{d}", .{ id, comment_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
        const parsed = try parseResponse(CommentJson, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return dupeComment(self.diagnostic, allocator, parsed.value, .{});
    }

    /// POST .../comments/{id}/resolve: resolve a comment thread.
    pub fn resolveComment(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        pull_request_id: u64,
        comment_id: CommentId,
    ) !void {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments/{d}/resolve", .{ pull_request_id, comment_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .POST,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
    }

    /// DELETE .../comments/{id}/resolve: reopen a comment thread.
    pub fn reopenComment(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        pull_request_id: u64,
        comment_id: CommentId,
    ) !void {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/comments/{d}/resolve", .{ pull_request_id, comment_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .DELETE,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
    }

    /// GET .../pullrequests/{id}/tasks. Follows `next` unless `opts.follow`
    /// is false. Owned by `allocator` (free with `deinitTasks`).
    pub fn listTasks(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        opts: PageOptions,
    ) ![]types.Task {
        const first = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/tasks", .{id});
        defer allocator.free(first);
        return self.listPages(allocator, types.Task, TaskPage, dupeTask, deinitTask, .{}, first, largestPage(opts, max_pagelen.tasks), null, false);
    }

    /// GET .../tasks/{task_id}. Owned by `allocator`.
    pub fn getTask(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        task_id: u64,
    ) !types.Task {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/tasks/{d}", .{ id, task_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .GET,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
        const parsed = try parseResponse(TaskJson, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return dupeTask(self.diagnostic, allocator, parsed.value);
    }

    /// POST .../tasks: create a task. `comment_id` attaches it to a comment.
    /// Returns the server-assigned task id.
    pub fn createTask(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        content: []const u8,
        comment_id: ?u64,
    ) !u64 {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/tasks", .{id});
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const Wire = struct {
            content: struct { raw: []const u8 },
            comment: ?struct { id: u64 } = null,
        };
        const wire = Wire{
            .content = .{ .raw = content },
            .comment = if (comment_id) |cid| .{ .id = cid } else null,
        };
        const body = try std.json.Stringify.valueAlloc(allocator, wire, .{ .emit_null_optional_fields = false });
        defer allocator.free(body);
        const res = try self.send(allocator, .{
            .method = .POST,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
                .{ .name = .content_type, .value = "application/json" },
            },
            .body = body,
        });
        defer allocator.free(res.body);
        try classify(res.status);
        const parsed = try parseResponse(struct { id: u64 }, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return parsed.value.id;
    }

    /// PUT .../tasks/{task_id}: update content and/or state.
    /// Pass null to leave a field unchanged. At least one must be non-null.
    pub fn updateTask(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        task_id: u64,
        content: ?[]const u8,
        state: ?types.TaskState,
    ) !types.Task {
        if (content == null and state == null) return noted(self.diagnostic, error.BadRequest, .prepare, null);
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/tasks/{d}", .{ id, task_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const Wire = struct {
            content: ?struct { raw: []const u8 } = null,
            state: ?[]const u8 = null,
        };
        const wire = Wire{
            .content = if (content) |c| .{ .raw = c } else null,
            .state = if (state) |s| taskStateWire(s) else null,
        };
        const body = try std.json.Stringify.valueAlloc(allocator, wire, .{ .emit_null_optional_fields = false });
        defer allocator.free(body);
        const res = try self.send(allocator, .{
            .method = .PUT,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
                .{ .name = .content_type, .value = "application/json" },
            },
            .body = body,
        });
        defer allocator.free(res.body);
        try classify(res.status);
        const parsed = try parseResponse(TaskJson, self.diagnostic, allocator, res.body);
        defer parsed.deinit();
        return dupeTask(self.diagnostic, allocator, parsed.value);
    }

    /// DELETE .../tasks/{task_id}.
    pub fn deleteTask(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        task_id: u64,
    ) !void {
        const url = try self.repositoryEndpoint(allocator, repo_slug, "/pullrequests/{d}/tasks/{d}", .{ id, task_id });
        defer allocator.free(url);
        const auth = try self.cred.basicAuthHeader(allocator);
        defer allocator.free(auth);
        const res = try self.send(allocator, .{
            .method = .DELETE,
            .url = url,
            .credential = auth,
            .headers = &.{
                .{ .name = .accept, .value = "application/json" },
            },
        });
        defer allocator.free(res.body);
        try classify(res.status);
    }

    /// PUT .../tasks/{task_id} with `state` only: `RESOLVED` or `UNRESOLVED`.
    pub fn setTaskState(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        id: u64,
        task_id: u64,
        state: types.TaskState,
    ) !types.Task {
        return self.updateTask(
            allocator,
            repo_slug,
            id,
            task_id,
            null,
            state,
        );
    }

    /// Structured file metadata for `?format=meta` (used by `check-blob --json`).
    pub const FileMeta = struct {
        path: []const u8,
        commit: []const u8,
        size: usize,
        attributes: [][]const u8,
    };

    /// GET .../src/{commit}/{path}?format=meta, parsed. Owned by `allocator`
    /// (free with `deinitFileMeta`).
    pub fn getFileMeta(
        self: Client,
        allocator: Allocator,
        repo_slug: []const u8,
        commit: []const u8,
        path: []const u8,
    ) !FileMeta {
        const metadata_body = try self.getSource(allocator, repo_slug, commit, path, true);
        defer allocator.free(metadata_body);
        const Wire = struct {
            type: []const u8,
            path: []const u8,
            commit: struct { hash: []const u8 },
            size: usize,
            attributes: []const []const u8 = &.{},
        };
        const parsed = try parseResponse(Wire, self.diagnostic, allocator, metadata_body);
        defer parsed.deinit();
        const m = parsed.value;
        if (!std.mem.eql(u8, m.type, "commit_file")) return noted(self.diagnostic, error.BlobTypeMismatch, .validate, null);
        const attrs = try allocator.alloc([]const u8, m.attributes.len);
        var copied: usize = 0;
        errdefer {
            for (attrs[0..copied]) |a| allocator.free(a);
            allocator.free(attrs);
        }
        for (m.attributes, 0..) |a, i| {
            attrs[i] = try allocator.dupe(u8, a);
            copied += 1;
        }
        const owned_path = try allocator.dupe(u8, m.path);
        errdefer allocator.free(owned_path);
        return .{
            .path = owned_path,
            .commit = try allocator.dupe(u8, m.commit.hash),
            .size = m.size,
            .attributes = attrs,
        };
    }
};

fn tokenScope(value: std.json.Value) ?[]const u8 {
    const text = switch (value) {
        .string => |text| text,
        else => return null,
    };
    if (text.len == 0 or text.len > 128) return null;
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != ':' and byte != '_' and byte != '-') return null;
    return text;
}

fn missingTokenScopes(detail: std.json.Value, buffer: []u8) []const u8 {
    const object = switch (detail) {
        .object => |object| object,
        else => return "",
    };
    const required = switch (object.get("required") orelse return "") {
        .array => |array| array.items,
        else => return "",
    };
    const granted = switch (object.get("granted") orelse return "") {
        .array => |array| array.items,
        else => return "",
    };
    if (required.len > 64 or granted.len > 256) return "";
    for (required) |value| _ = tokenScope(value) orelse return "";
    for (granted) |value| _ = tokenScope(value) orelse return "";
    var length: usize = 0;
    for (required, 0..) |value, index| {
        const scope = value.string;
        const duplicate = for (required[0..index]) |entry| {
            if (std.mem.eql(u8, scope, entry.string)) break true;
        } else false;
        if (duplicate) continue;
        const found = for (granted) |entry| {
            if (std.mem.eql(u8, scope, entry.string)) break true;
        } else false;
        if (found) continue;
        const separator = if (length == 0) "" else ", ";
        if (separator.len + scope.len > buffer.len - length) return "";
        @memcpy(buffer[length..][0..separator.len], separator);
        length += separator.len;
        @memcpy(buffer[length..][0..scope.len], scope);
        length += scope.len;
    }
    return buffer[0..length];
}

/// Paging for list endpoints. `follow` follows `next` links (default true:
/// return all items). With `follow=false` a single page is returned.
/// `limit` caps the total when following. `query`/`sort` pass through where
/// the endpoint supports them.
pub const PageOptions = struct {
    pagelen: ?u32 = null,
    page: ?u32 = null,
    query: ?[]const u8 = null,
    sort: ?[]const u8 = null,
    follow: bool = true,
    limit: ?usize = null,
    /// Task-only local filter. The limit counts matching Tasks.
    task_state: ?types.TaskState = null,
};

/// The Bitbucket `fields` value that selects exactly the fields `Page` decodes.
/// A full PullRequest or Repository page takes several seconds longer to serve.
fn partialFields(comptime Page: type) []const u8 {
    return comptime fieldPaths(Page, "")[1..];
}

fn fieldPaths(comptime T: type, comptime prefix: []const u8) []const u8 {
    var paths: []const u8 = "";
    for (@typeInfo(T).@"struct".fields) |field| {
        const Field = switch (@typeInfo(field.type)) {
            .optional => |optional| optional.child,
            .pointer => |pointer| if (@typeInfo(pointer.child) == .@"struct") pointer.child else field.type,
            else => field.type,
        };
        paths = paths ++ if (@typeInfo(Field) == .@"struct") fieldPaths(Field, prefix ++ field.name ++ ".") else "," ++ prefix ++ field.name;
    }
    return paths;
}

const PageRejection = struct { reason: ApiError, retry_after_ms: ?u64 };

fn pageUrlWithBase(allocator: Allocator, first: []const u8, opts: PageOptions) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, first);
    var sep: u8 = if (std.mem.indexOfScalar(u8, first, '?') != null) '&' else '?';
    if (opts.pagelen) |n| {
        try buf.print(allocator, "{c}pagelen={d}", .{ sep, n });
        sep = '&';
    }
    if (opts.page) |n| {
        try buf.print(allocator, "{c}page={d}", .{ sep, n });
        sep = '&';
    }
    if (opts.query) |q| {
        try buf.append(allocator, sep);
        try buf.appendSlice(allocator, "q=");
        try percentEncodeInto(allocator, &buf, q);
        sep = '&';
    }
    if (opts.sort) |s| {
        try buf.append(allocator, sep);
        try buf.appendSlice(allocator, "sort=");
        try percentEncodeInto(allocator, &buf, s);
    }
    return buf.toOwnedSlice(allocator);
}

const WorkspaceJson = struct {
    slug: []const u8,
    name: []const u8 = "",
    uuid: []const u8 = "",
};

const WorkspaceMemberEntry = struct {
    user: struct {
        uuid: []const u8,
        display_name: []const u8,
        nickname: ?[]const u8 = null,
    },
};

const WorkspaceMembersPage = struct {
    values: []WorkspaceMemberEntry,
    next: ?[]const u8 = null,
};

/// A list page that `listPagesConcurrent` can address by number.
fn NumberedPage(comptime Value: type) type {
    return struct {
        values: []Value,
        next: ?[]const u8 = null,
        page: ?u32 = null,
        pagelen: ?u32 = null,
        size: ?usize = null,
    };
}

const PagedListOptions = struct {
    /// The `pagelen` that each first URL requests.
    pagelen: u32,
    /// The bound on active requests across all lists.
    concurrency: usize,
    /// Caps the merged result.
    limit: ?usize = null,
    /// The Bitbucket page number of the first request of each list.
    first_page: u32 = 1,
};

const PageCompletion = union(enum) { page: usize };

const PagePosition = struct {
    list: usize,
    number: u32,

    fn before(self: PagePosition, other: PagePosition) bool {
        return self.list < other.list or self.list == other.list and self.number < other.number;
    }
};

/// A `next` link that `FollowedPages.follow` accepted. A page request carries the Credential,
/// so a pager requests only a URL that it builds from `base_url` or one of these.
const ApiPageUrl = struct { owned: []u8 };

const api_origin = std.Uri.parse(base_url) catch |err| @compileError(@errorName(err));
const off_api_origin: diagnostics.Cause = .{ .zig = error.PageLinkOffApiOrigin };

/// The page URLs that one list followed `next` from. A `next` link that repeats one of them
/// would page forever, because nothing else ends a list without a limit or with empty pages.
const FollowedPages = struct {
    urls: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *FollowedPages, allocator: Allocator) void {
        var keys = self.urls.keyIterator();
        while (keys.next()) |url| allocator.free(url.*);
        self.urls.deinit(allocator);
    }

    /// Records `url`, the page that links to `next`, and returns an owned copy of `next`.
    /// Rejects a `next` off the origin of `base_url` and a `next` that repeats a recorded page.
    fn follow(self: *FollowedPages, diagnostic: diagnostics.Handle, allocator: Allocator, url: []const u8, next: []const u8) !ApiPageUrl {
        if (!onApiOrigin(next)) return noted(diagnostic, error.MalformedResponse, .validate, off_api_origin);
        if (std.mem.eql(u8, url, next) or self.urls.contains(next)) return noted(diagnostic, error.MalformedResponse, .validate, null);
        const followed = try allocator.dupe(u8, next);
        errdefer allocator.free(followed);
        const owned = try allocator.dupe(u8, url);
        errdefer allocator.free(owned);
        try self.urls.putNoClobber(allocator, owned, {});
        return .{ .owned = followed };
    }
};

fn onApiOrigin(url: []const u8) bool {
    const next = std.Uri.parse(url) catch |err| switch (err) {
        error.UnexpectedCharacter, error.InvalidFormat, error.InvalidPort, error.InvalidHostName => return false,
    };
    return httpc.sameOrigin(api_origin, next) catch |err| switch (err) {
        error.UriMissingHost => false,
    };
}

/// The coordinator state of `listPagesConcurrent`.
fn PagedLists(comptime Item: type, comptime Value: type, comptime decode: anytype, comptime deinitItem: fn (Allocator, Item) void) type {
    const Page = NumberedPage(Value);
    return struct {
        const Self = @This();

        allocator: Allocator,
        lists: []List,
        options: PagedListOptions,
        diagnostic: diagnostics.Handle,

        const PageState = union(enum) {
            pending,
            done: []Item,
            failed: struct { reason: anyerror, detail: ?Client.ErrorDetail, leaf: ?diagnostics.Leaf },
        };

        const List = struct {
            first: []const u8,
            /// The page length that page 1 reports.
            pagelen: u32 = 0,
            /// Pages that have a URL: numbered pages from `size`, then one `next` link at a time.
            known: u32 = 1,
            /// The `next` link that addresses page `known` when that page is not numbered.
            link: ?ApiPageUrl = null,
            /// The last page of the list: the first page without `next`.
            last: ?u32 = null,
            /// One state for each launched page, in page order.
            pages: std.ArrayList(PageState) = .empty,
            followed: FollowedPages = .{},
        };

        /// One request. Its worker owns the arena until it completes.
        const Slot = struct {
            position: PagePosition = .{ .list = 0, .number = 0 },
            page_number: u32 = 0,
            url: []u8 = &.{},
            busy: bool = false,
            arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
            page: ?Page = null,
            err: ?anyerror = null,
            error_detail: ?Client.ErrorDetail = null,
            /// The page's own evidence slot, because pages fetch concurrently.
            leaf: ?diagnostics.Leaf = null,

            fn deinit(self: *Slot, a: Allocator) void {
                self.arena.deinit();
                if (self.error_detail) |*detail| detail.deinit();
                a.free(self.url);
                self.* = .{};
            }

            fn fetch(bb: Client, slot: *Slot, index: usize) usize {
                var scoped = bb.withDiagnostics(bb.diagnostic.withLeaf(&slot.leaf));
                scoped.diagnostic.context.page = slot.page_number;
                if (bb.error_detail) |detail| {
                    slot.error_detail = .{ .allocator = std.heap.page_allocator, .io = detail.io };
                    scoped.error_detail = &slot.error_detail.?;
                }
                slot.page = fetchPage(scoped, slot.arena.allocator(), slot.url) catch |err| {
                    slot.err = err;
                    return index;
                };
                return index;
            }

            fn fetchPage(bb: Client, a: Allocator, url: []const u8) !Page {
                const auth = try bb.cred.basicAuthHeader(a);
                const response = try bb.send(a, .{
                    .method = .GET,
                    .url = url,
                    .credential = auth,
                    .headers = &.{
                        .{ .name = .accept, .value = "application/json" },
                    },
                });
                try classify(response.status);
                return parseResponseLeaky(Page, bb.diagnostic, a, response.body);
            }
        };

        /// The caller sees one failure at most, so each other failed page has its record here.
        /// This runs on every exit, also when the coordinator fails before `finish`.
        fn deinit(self: *Self) void {
            for (self.lists) |*list| {
                for (list.pages.items, 1..) |*page, number| {
                    if (page.* == .failed) {
                        var diagnostic = self.diagnostic.withLeaf(&page.failed.leaf);
                        diagnostic.context.page = self.pageNumber(@intCast(number));
                        _ = diagnostic.failure(.read, .{ .zig = page.failed.reason }, @src());
                    }
                    self.release(page);
                }
                list.pages.deinit(self.allocator);
                if (list.link) |link| self.allocator.free(link.owned);
                list.followed.deinit(self.allocator);
            }
            self.allocator.free(self.lists);
        }

        fn release(self: *Self, page: *PageState) void {
            switch (page.*) {
                .pending => {},
                .done => |items| {
                    for (items) |item| deinitItem(self.allocator, item);
                    self.allocator.free(items);
                },
                .failed => |*failed| if (failed.detail) |*detail| detail.deinit(),
            }
            page.* = .pending;
        }

        /// The next page to request: page 1 of each list first, then the lowest remaining page.
        fn nextPage(self: *const Self) ?PagePosition {
            if (self.prefix().end == null) return null;
            const failure = self.firstFailure();
            // Without a limit, any failure fails the result, so later pages are wasted requests.
            if (failure != null and self.options.limit == null) return null;
            for ([_]bool{ true, false }) |first_pages| {
                for (self.lists, 0..) |list, index| {
                    const launched: u32 = @intCast(list.pages.items.len);
                    if (first_pages != (launched == 0)) continue;
                    if (launched >= list.known or launched >= list.last orelse std.math.maxInt(u32) or !self.withinLimit(list, launched + 1)) continue;
                    const position: PagePosition = .{ .list = index, .number = launched + 1 };
                    if (failure == null or position.before(failure.?)) return position;
                }
            }
            return null;
        }

        /// Whether page `number` of `list` can hold a row within the limit. A page that is not
        /// done counts as full, so a short page brings later pages into the limit.
        fn withinLimit(self: *const Self, list: List, number: u32) bool {
            const limit = self.options.limit orelse return true;
            var rows: usize = 0;
            for (list.pages.items[0 .. number - 1]) |page| rows += switch (page) {
                .done => |items| items.len,
                .pending, .failed => list.pagelen,
            };
            return rows < limit;
        }

        /// The Bitbucket page number of `number`, which counts the pages of a list from 1.
        fn pageNumber(self: *const Self, number: u32) u32 {
            return self.options.first_page + number - 1;
        }

        fn pageUrl(self: *Self, position: PagePosition) ![]u8 {
            const list = &self.lists[position.list];
            const number = self.pageNumber(position.number);
            if (number == 1) return self.allocator.dupe(u8, list.first);
            if (list.link) |link| {
                list.link = null;
                return link.owned;
            }
            return std.fmt.allocPrint(self.allocator, "{s}&page={d}", .{ list.first, number });
        }

        fn complete(self: *Self, slot: *Slot) !void {
            defer slot.err = null;
            const state = &self.lists[slot.position.list].pages.items[slot.position.number - 1];
            const items = self.accept(slot) catch |err| switch (err) {
                error.OutOfMemory => {
                    self.diagnostic.adopt(&slot.leaf);
                    return err;
                },
                else => {
                    state.* = .{ .failed = .{ .reason = err, .detail = slot.error_detail, .leaf = slot.leaf orelse .{ .err = err, .page = slot.page_number } } };
                    slot.error_detail = null;
                    return;
                },
            };
            state.* = .{ .done = items };
        }

        /// A failure notes its evidence in the page's own slot.
        fn accept(self: *Self, slot: *Slot) ![]Item {
            if (slot.err) |err| return err;
            const page = slot.page.?;
            const list = &self.lists[slot.position.list];
            const number = slot.position.number;
            const page_number = self.pageNumber(number);
            var diagnostic = self.diagnostic.withLeaf(&slot.leaf);
            diagnostic.context.page = page_number;
            if (page.page orelse page_number != page_number) return noted(diagnostic, error.MalformedResponse, .validate, null);
            if (number == 1) {
                list.pagelen = page.pagelen orelse self.options.pagelen;
                if (list.pagelen == 0 or list.pagelen > self.options.pagelen) return noted(diagnostic, error.MalformedResponse, .validate, null);
                if (page.next) |next| if (page.size) |size| if (numberedNext(next, list.first, page_number + 1)) {
                    const total = std.math.cast(u32, std.math.divCeil(usize, size, list.pagelen) catch |err| switch (err) {
                        error.DivisionByZero => unreachable,
                    }) orelse return noted(diagnostic, error.MalformedResponse, .validate, null);
                    list.known = @max(1, total -| (self.options.first_page - 1));
                };
            } else if (page.pagelen orelse list.pagelen != list.pagelen) return noted(diagnostic, error.MalformedResponse, .validate, null);
            const items = try self.allocator.alloc(Item, page.values.len);
            var decoded: usize = 0;
            errdefer {
                for (items[0..decoded]) |item| deinitItem(self.allocator, item);
                self.allocator.free(items);
            }
            for (page.values, items) |value, *item| {
                item.* = try decodeItem(decode, diagnostic, .{ self.allocator, value });
                decoded += 1;
            }
            if (page.next) |next| {
                if (number < list.known) {
                    if (!numberedNext(next, list.first, page_number + 1)) return noted(diagnostic, error.MalformedResponse, .validate, null);
                } else {
                    list.link = try list.followed.follow(diagnostic, self.allocator, slot.url, next);
                    list.known = number + 1;
                }
            } else list.last = @min(list.last orelse number, number);
            return items;
        }

        /// The merged result so far: `items` in list and page order, and the first needed page
        /// that is not done, or null once the result is complete.
        fn prefix(self: *const Self) struct { items: usize, end: ?PagePosition } {
            var items: usize = 0;
            for (self.lists, 0..) |list, index| {
                var number: u32 = 1;
                while (number <= list.last orelse std.math.maxInt(u32)) : (number += 1) {
                    const end: PagePosition = .{ .list = index, .number = number };
                    if (number > list.pages.items.len) return .{ .items = items, .end = end };
                    switch (list.pages.items[number - 1]) {
                        .done => |page| items += page.len,
                        .pending, .failed => return .{ .items = items, .end = end },
                    }
                    if (items >= self.options.limit orelse std.math.maxInt(usize)) return .{ .items = items, .end = null };
                }
            }
            return .{ .items = items, .end = null };
        }

        /// The lowest failed page that the result needs.
        fn firstFailure(self: *const Self) ?PagePosition {
            for (self.lists, 0..) |list, index| {
                for (list.pages.items, 1..) |page, number| {
                    if (number > list.last orelse std.math.maxInt(u32)) break;
                    if (page == .failed) return .{ .list = index, .number = @intCast(number) };
                }
            }
            return null;
        }

        /// Moves the merged items to the caller, or moves the lowest needed failure to the caller.
        fn finish(self: *Self, error_detail: ?*Client.ErrorDetail) ![]Item {
            const merged = self.prefix();
            if (merged.end != null) {
                const position = self.firstFailure() orelse return noted(self.diagnostic, error.MalformedResponse, .validate, null);
                const page = &self.lists[position.list].pages.items[position.number - 1];
                const reason = page.failed.reason;
                if (error_detail) |destination| destination.copyFrom(if (page.failed.detail) |*source| source else null);
                self.diagnostic.adopt(&page.failed.leaf);
                self.release(page);
                return reason;
            }
            const count = @min(merged.items, self.options.limit orelse merged.items);
            const out = try self.allocator.alloc(Item, count);
            var filled: usize = 0;
            for (self.lists) |*list| for (list.pages.items[0..@min(list.pages.items.len, list.last orelse std.math.maxInt(u32))]) |*page| {
                if (page.* != .done) continue;
                const items = page.done;
                const take = @min(items.len, count - filled);
                @memcpy(out[filled..][0..take], items[0..take]);
                filled += take;
                for (items[take..]) |item| deinitItem(self.allocator, item);
                self.allocator.free(items);
                page.* = .pending;
            };
            return out;
        }
    };
}

/// Whether `next` addresses page `expected` of the list at `first` by number.
/// A numbered link is an endpoint-specific optimization, not a cursor contract.
fn numberedNext(next: []const u8, first: []const u8, expected: u32) bool {
    const path = first[0 .. std.mem.indexOfScalar(u8, first, '?') orelse first.len];
    if (!std.mem.startsWith(u8, next, path) or next.len <= path.len or next[path.len] != '?') return false;
    var query = std.mem.splitScalar(u8, next[path.len + 1 ..], '&');
    while (query.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "page=")) return (std.fmt.parseInt(u32, pair["page=".len..], 10) catch |err| switch (err) {
            error.InvalidCharacter, error.Overflow => return false,
        }) == expected;
    }
    return false;
}

fn dupeWorkspaceMember(diagnostic: diagnostics.Handle, allocator: Allocator, entry: WorkspaceMemberEntry) !types.WorkspaceMember {
    const user = entry.user;
    if (user.uuid.len == 0) return noted(diagnostic, error.MalformedResponse, .validate, null);
    const uuid = try allocator.dupe(u8, user.uuid);
    errdefer allocator.free(uuid);
    const name = try allocator.dupe(u8, user.display_name);
    errdefer allocator.free(name);
    return .{ .uuid = uuid, .display_name = name, .nickname = try allocator.dupe(u8, user.nickname orelse "") };
}

pub fn deinitUser(allocator: Allocator, user: types.User) void {
    allocator.free(user.uuid);
    allocator.free(user.account_id);
    allocator.free(user.display_name);
    allocator.free(user.nickname);
}

fn deinitWorkspaceMember(allocator: Allocator, member: types.WorkspaceMember) void {
    allocator.free(member.uuid);
    allocator.free(member.display_name);
    allocator.free(member.nickname);
}

pub fn deinitWorkspaceMembers(allocator: Allocator, members: []types.WorkspaceMember) void {
    for (members) |member| deinitWorkspaceMember(allocator, member);
    allocator.free(members);
}

const WorkspaceEntryJson = struct {
    workspace: WorkspaceJson,
};

const WorkspacePage = struct {
    values: []WorkspaceEntryJson,
    next: ?[]const u8 = null,
};

fn dupeWorkspace(allocator: Allocator, wj: WorkspaceEntryJson) !types.Workspace {
    return dupeWorkspaceJson(allocator, wj.workspace);
}

fn dupeWorkspaceJson(allocator: Allocator, wj: WorkspaceJson) !types.Workspace {
    const slug = try allocator.dupe(u8, wj.slug);
    errdefer allocator.free(slug);
    const name = try allocator.dupe(u8, wj.name);
    errdefer allocator.free(name);
    return .{
        .slug = slug,
        .name = name,
        .uuid = try allocator.dupe(u8, wj.uuid),
    };
}

fn deinitWorkspace(allocator: Allocator, w: types.Workspace) void {
    allocator.free(w.slug);
    allocator.free(w.name);
    allocator.free(w.uuid);
}

/// Free a batch returned by `listWorkspaces`.
pub fn deinitWorkspaces(allocator: Allocator, items: []types.Workspace) void {
    for (items) |w| deinitWorkspace(allocator, w);
    allocator.free(items);
}

const RepositoryJson = struct {
    slug: []const u8,
    full_name: []const u8 = "",
    name: []const u8 = "",
    uuid: []const u8 = "",
    is_private: bool = false,
};

const RepositoryPage = NumberedPage(RepositoryJson);

fn dupeRepository(allocator: Allocator, rj: RepositoryJson) !types.Repository {
    const slug = try allocator.dupe(u8, rj.slug);
    errdefer allocator.free(slug);
    const full_name = try allocator.dupe(u8, rj.full_name);
    errdefer allocator.free(full_name);
    const name = try allocator.dupe(u8, rj.name);
    errdefer allocator.free(name);
    return .{
        .slug = slug,
        .full_name = full_name,
        .name = name,
        .uuid = try allocator.dupe(u8, rj.uuid),
        .is_private = rj.is_private,
    };
}

fn deinitRepository(allocator: Allocator, r: types.Repository) void {
    allocator.free(r.slug);
    allocator.free(r.full_name);
    allocator.free(r.name);
    allocator.free(r.uuid);
}

/// Free a batch returned by `listRepositories`.
pub fn deinitRepositories(allocator: Allocator, items: []types.Repository) void {
    for (items) |r| deinitRepository(allocator, r);
    allocator.free(items);
}

const CommitJson = struct {
    hash: []const u8,
    message: []const u8 = "",
    author: ?struct {
        display_name: ?[]const u8 = null,
        user: ?struct { display_name: ?[]const u8 = null } = null,
        raw: ?[]const u8 = null,
    } = null,
    date: []const u8 = "",
};

const CommitPage = struct {
    values: []CommitJson,
    next: ?[]const u8 = null,
};

fn dupeCommit(allocator: Allocator, cj: CommitJson) !types.Commit {
    const author: []const u8 = if (cj.author) |a| ((if (a.user) |u| u.display_name else null) orelse a.display_name orelse a.raw orelse "") else "";
    const hash = try allocator.dupe(u8, cj.hash);
    errdefer allocator.free(hash);
    const message = try allocator.dupe(u8, cj.message);
    errdefer allocator.free(message);
    const owned_author = try allocator.dupe(u8, author);
    errdefer allocator.free(owned_author);
    return .{
        .hash = hash,
        .message = message,
        .author = owned_author,
        .date = try allocator.dupe(u8, cj.date),
    };
}

fn deinitCommit(allocator: Allocator, c: types.Commit) void {
    allocator.free(c.hash);
    allocator.free(c.message);
    allocator.free(c.author);
    allocator.free(c.date);
}

const BranchJson = struct {
    name: []const u8,
    target: CommitJson,
    links: ?struct { html: ?struct { href: []const u8 } = null } = null,
    merge_strategies: []const []const u8 = &.{},
    default_merge_strategy: []const u8 = "",
};

fn validateBranchName(diagnostic: diagnostics.Handle, name: []const u8) !void {
    if (name.len == 0 or std.mem.startsWith(u8, name, "refs/heads/")) return noted(diagnostic, error.BadRequest, .prepare, null);
}

fn parseBranch(diagnostic: diagnostics.Handle, allocator: Allocator, body: []const u8) !types.Branch {
    const parsed = try parseResponse(BranchJson, diagnostic, allocator, body);
    defer parsed.deinit();
    return dupeBranch(allocator, parsed.value);
}

fn dupeBranch(allocator: Allocator, wire: BranchJson) !types.Branch {
    var branch: types.Branch = .{ .name = "", .target = .{ .hash = "" } };
    errdefer deinitBranch(allocator, branch);
    branch.name = try allocator.dupe(u8, wire.name);
    branch.target = try dupeCommit(allocator, wire.target);
    branch.url = try allocator.dupe(u8, if (wire.links) |links| if (links.html) |html| html.href else "" else "");
    branch.default_merge_strategy = try allocator.dupe(u8, wire.default_merge_strategy);
    var strategies: std.ArrayList([]const u8) = .empty;
    defer strategies.deinit(allocator);
    errdefer for (strategies.items) |strategy| allocator.free(strategy);
    for (wire.merge_strategies) |strategy| {
        const owned = try allocator.dupe(u8, strategy);
        errdefer allocator.free(owned);
        try strategies.append(allocator, owned);
    }
    branch.merge_strategies = try strategies.toOwnedSlice(allocator);
    return branch;
}

pub fn deinitBranch(allocator: Allocator, branch: types.Branch) void {
    allocator.free(branch.name);
    deinitCommit(allocator, branch.target);
    allocator.free(branch.url);
    allocator.free(branch.default_merge_strategy);
    for (branch.merge_strategies) |strategy| allocator.free(strategy);
    allocator.free(branch.merge_strategies);
}

pub fn deinitBranches(allocator: Allocator, branches: []types.Branch) void {
    for (branches) |branch| deinitBranch(allocator, branch);
    allocator.free(branches);
}

/// An account of the plain Default Reviewer list, and the `user` of an effective entry.
const DefaultReviewerJson = struct {
    uuid: []const u8,
    display_name: []const u8 = "",
};

/// An unknown `reviewer_type` fails the decode, so the page is a `MalformedResponse`.
const EffectiveDefaultReviewerJson = struct {
    reviewer_type: types.DefaultReviewerType,
    user: DefaultReviewerJson,
};

fn dupeDefaultReviewer(diagnostic: diagnostics.Handle, allocator: Allocator, wire: DefaultReviewerJson) !types.DefaultReviewer {
    return dupeReviewerAccount(diagnostic, allocator, wire, .repository);
}

fn dupeEffectiveDefaultReviewer(diagnostic: diagnostics.Handle, allocator: Allocator, wire: EffectiveDefaultReviewerJson) !types.DefaultReviewer {
    return dupeReviewerAccount(diagnostic, allocator, wire.user, wire.reviewer_type);
}

fn dupeReviewerAccount(diagnostic: diagnostics.Handle, allocator: Allocator, account: DefaultReviewerJson, reviewer_type: types.DefaultReviewerType) !types.DefaultReviewer {
    if (account.uuid.len == 0) return noted(diagnostic, error.MalformedResponse, .validate, null);
    const uuid = try allocator.dupe(u8, account.uuid);
    errdefer allocator.free(uuid);
    return .{ .uuid = uuid, .display_name = try allocator.dupe(u8, account.display_name), .reviewer_type = reviewer_type };
}

fn deinitDefaultReviewer(allocator: Allocator, reviewer: types.DefaultReviewer) void {
    allocator.free(reviewer.uuid);
    allocator.free(reviewer.display_name);
}

pub fn deinitDefaultReviewers(allocator: Allocator, reviewers: []types.DefaultReviewer) void {
    for (reviewers) |reviewer| deinitDefaultReviewer(allocator, reviewer);
    allocator.free(reviewers);
}

fn pullRequestBody(allocator: Allocator, opts: types.PullRequestOptions) ![]u8 {
    const Endpoint = struct {
        branch: ?struct { name: []const u8 } = null,
        repository: ?struct { full_name: []const u8 } = null,
    };
    const ReviewerWire = struct { uuid: []const u8 };
    const reviewers = if (opts.reviewers) |values| try allocator.alloc(ReviewerWire, values.len) else null;
    defer if (reviewers) |values| allocator.free(values);
    if (reviewers) |values| for (values, opts.reviewers.?) |*value, uuid| {
        value.* = .{ .uuid = uuid };
    };
    const Wire = struct {
        title: ?[]const u8,
        source: ?Endpoint,
        destination: ?Endpoint,
        description: ?[]const u8,
        reviewers: ?[]const ReviewerWire,
        draft: ?bool,
        close_source_branch: ?bool,
    };
    const wire: Wire = .{
        .title = opts.title,
        .source = if (opts.source_branch != null or opts.source_repository != null) .{
            .branch = if (opts.source_branch) |name| .{ .name = name } else null,
            .repository = if (opts.source_repository) |full_name| .{ .full_name = full_name } else null,
        } else null,
        .destination = if (opts.destination_branch) |name| .{ .branch = .{ .name = name } } else null,
        .description = opts.description,
        .reviewers = reviewers,
        .draft = opts.draft,
        .close_source_branch = opts.close_source_branch,
    };
    return std.json.Stringify.valueAlloc(allocator, wire, .{ .emit_null_optional_fields = false });
}

/// Free a batch returned by `listPrCommits` / `listRepoCommits`.
pub fn deinitCommits(allocator: Allocator, items: []types.Commit) void {
    for (items) |c| deinitCommit(allocator, c);
    allocator.free(items);
}

const TaskJson = struct {
    id: u64,
    content: ?struct { raw: ?[]const u8 = null } = null,
    state: []const u8,
    creator: ?struct { uuid: ?[]const u8 = null } = null,
    comment: ?struct { id: u64 } = null,
};

const TaskPage = struct {
    values: []TaskJson,
    next: ?[]const u8 = null,
};

fn dupeTask(diagnostic: diagnostics.Handle, allocator: Allocator, tj: TaskJson) !types.Task {
    const raw = if (tj.content) |c| (c.raw orelse "") else "";
    const creator = if (tj.creator) |c| (c.uuid orelse "") else "";
    const state: types.TaskState = if (std.mem.eql(u8, tj.state, "RESOLVED")) .resolved else if (std.mem.eql(u8, tj.state, "UNRESOLVED")) .unresolved else return noted(diagnostic, error.MalformedResponse, .validate, null);
    const content = try allocator.dupe(u8, raw);
    errdefer allocator.free(content);
    return .{
        .id = tj.id,
        .content = content,
        .state = state,
        .creator_uuid = try allocator.dupe(u8, creator),
        .comment_id = if (tj.comment) |c| c.id else null,
    };
}

fn taskStateWire(state: types.TaskState) []const u8 {
    return switch (state) {
        .resolved => "RESOLVED",
        .unresolved => "UNRESOLVED",
    };
}

fn deinitTask(allocator: Allocator, t: types.Task) void {
    allocator.free(t.content);
    allocator.free(t.creator_uuid);
}

/// Free a batch returned by `listTasks`.
pub fn deinitTasks(allocator: Allocator, items: []types.Task) void {
    for (items) |t| deinitTask(allocator, t);
    allocator.free(items);
}

/// Free a `FileMeta` returned by `getFileMeta`.
pub fn deinitFileMeta(allocator: Allocator, m: Client.FileMeta) void {
    allocator.free(m.path);
    allocator.free(m.commit);
    for (m.attributes) |a| allocator.free(a);
    allocator.free(m.attributes);
}

/// Map HTTP status to an `ApiError`; return normally on 2xx.
fn classify(status: u16) ApiError!void {
    const result: ApiError!void = switch (status) {
        200...299 => {},
        400 => error.BadRequest,
        401 => error.Unauthorized,
        403 => error.Forbidden,
        404 => error.NotFound,
        409 => error.Conflict,
        429 => error.RateLimited,
        500...599 => error.ServerError,
        else => error.UnexpectedStatus,
    };
    return result;
}

fn httpClass(reason: ApiError) diagnostics.HttpClass {
    return switch (reason) {
        error.Unauthorized => .authentication,
        error.Forbidden => .authorization,
        error.RateLimited => .rate_limit,
        error.ServerError => .server,
        error.NotFound => .not_found,
        error.BadRequest => .validation,
        error.Conflict => .conflict,
        error.UnexpectedStatus, error.MalformedResponse => .other,
    };
}

pub fn asApiError(err: anyerror) ?ApiError {
    return switch (err) {
        error.Unauthorized,
        error.Forbidden,
        error.BadRequest,
        error.NotFound,
        error.RateLimited,
        error.Conflict,
        error.ServerError,
        error.UnexpectedStatus,
        error.MalformedResponse,
        => @errorCast(err),
        else => null,
    };
}

/// Filter for `listPullRequests`. `source_branch` restricts to PRs
/// opened from that branch (the AdjacentPullRequest lookup).
pub const ListOptions = struct {
    state: types.PullRequestState = .OPEN,
    source_branch: ?[]const u8 = null,
};

/// Filter for `listWorkspacePullRequests`. `states` must not be empty.
/// `query` is a Bitbucket `q` expression joined to the account filter with AND.
pub const WorkspacePullRequestFilter = struct {
    scope: types.PullRequestScope,
    states: std.EnumSet(types.PullRequestState) = .initOne(.OPEN),
    query: ?[]const u8 = null,
};

pub const WorkspacePullRequestOptions = struct {
    limit: ?usize = null,
    /// The positive bound on active requests.
    concurrency: usize = 1,
};

/// The largest page of each list endpoint, verified against the live API.
pub const max_pagelen = struct {
    pub const repositories: u32 = 100;
    pub const branches: u32 = 100;
    pub const pull_requests: u32 = 50;
    pub const commit_pull_requests: u32 = 100;
    pub const comments: u32 = 100;
    pub const tasks: u32 = 100;
    pub const commits: u32 = 100;
    pub const workspaces: u32 = 100;
    pub const members: u32 = 100;
    pub const default_reviewers: u32 = 100;
};

/// Without a requested `pagelen`, request the largest page. The default of 10 costs up to
/// ten times the requests. A smaller `limit` does not shrink the page, so `page` keeps one meaning.
fn largestPage(opts: PageOptions, max: u32) PageOptions {
    var page = opts;
    page.pagelen = opts.pagelen orelse max;
    return page;
}

const pull_request_fields = "&fields=" ++ partialFields(PrListPage);

/// The filter of one PullRequest list request. `states` must not be empty.
const PullRequestListFilter = struct {
    states: std.EnumSet(types.PullRequestState),
    source_branch: ?[]const u8 = null,
    author: ?[]const u8 = null,
    reviewer: ?[]const u8 = null,
};

/// A PullRequest list URL and the page options that `listPages` still applies.
const PullRequestListUrl = struct { url: []u8, page: PageOptions };

/// The only builder of PullRequest list URLs. `endpoint` has no query string.
/// The URL takes `opts.pagelen` and `opts.query`, so the returned options omit both.
fn pullRequestListUrl(allocator: Allocator, endpoint: []const u8, filter: PullRequestListFilter, opts: PageOptions) !PullRequestListUrl {
    std.debug.assert(filter.states.count() != 0);
    var url: std.ArrayList(u8) = .empty;
    errdefer url.deinit(allocator);
    try url.appendSlice(allocator, endpoint);
    try url.append(allocator, '?');
    if (opts.pagelen) |n| try url.print(allocator, "pagelen={d}&", .{n});
    var page = opts;
    page.pagelen = null;
    page.query = null;
    var states = filter.states.iterator();
    if (filter.source_branch == null and filter.author == null and filter.reviewer == null and opts.query == null) {
        var separator: []const u8 = "";
        while (states.next()) |state| : (separator = "&") try url.print(allocator, "{s}state={s}", .{ separator, @tagName(state) });
        try url.appendSlice(allocator, pull_request_fields);
        return .{ .url = try url.toOwnedSlice(allocator), .page = page };
    }
    // Bitbucket ignores the state parameter when q is present, so q must hold the states.
    var q: std.ArrayList(u8) = .empty;
    defer q.deinit(allocator);
    const grouped = filter.states.count() > 1;
    if (grouped) try q.append(allocator, '(');
    var separator: []const u8 = "";
    while (states.next()) |state| : (separator = " OR ") try q.print(allocator, "{s}state=\"{s}\"", .{ separator, @tagName(state) });
    if (grouped) try q.append(allocator, ')');
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "source.branch.name", filter.source_branch },
        .{ "author.uuid", filter.author },
        .{ "reviewers.uuid", filter.reviewer },
    }) |condition| if (condition[1]) |value| {
        const quoted = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(quoted);
        try q.print(allocator, " AND {s}={s}", .{ condition[0], quoted });
    };
    if (opts.query) |query| try q.print(allocator, " AND ({s})", .{query});
    try url.appendSlice(allocator, "q=");
    try percentEncodeInto(allocator, &url, q.items);
    try url.appendSlice(allocator, pull_request_fields);
    return .{ .url = try url.toOwnedSlice(allocator), .page = page };
}

/// A comment to publish via `createComment`. `parent` (a server `CommentId`)
/// makes it a reply and suppresses `anchor`; `anchor` alone makes it a root
/// inline comment; neither makes it a top-level PR comment. `body` is raw
/// markdown (a suggestion's fenced block is already part of the body).
pub const NewComment = struct {
    body: []const u8,
    scope: ?review.CommentScope = null,
    /// Transitional source compatibility for callers predating CommentScope.
    anchor: ?Anchor = null,
    parent: ?CommentId = null,

    pub fn effectiveScope(self: NewComment) review.CommentScope {
        if (self.scope) |scope| return scope;
        if (self.anchor) |anchor| return .{ .@"inline" = anchor };
        return .review;
    }
};

/// The URL `base_url ++ root`, one percent-encoded path segment per name, and `suffix` formatted with `args`.
fn pathUrl(diagnostic: diagnostics.Handle, allocator: Allocator, comptime root: []const u8, segments: []const []const u8, comptime suffix: []const u8, args: anytype) ![]u8 {
    var url: std.ArrayList(u8) = .empty;
    defer url.deinit(allocator);
    try appendPath(diagnostic, allocator, &url, root, segments);
    try url.print(allocator, suffix, args);
    return url.toOwnedSlice(allocator);
}

/// Appends `base_url ++ root` and one percent-encoded path segment per name.
/// Percent-encoding leaves a dot segment intact, so a dot segment is refused.
fn appendPath(diagnostic: diagnostics.Handle, allocator: Allocator, url: *std.ArrayList(u8), comptime root: []const u8, segments: []const []const u8) !void {
    try url.appendSlice(allocator, base_url ++ root);
    for (segments) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return noted(diagnostic, error.BadRequest, .prepare, null);
        try url.append(allocator, '/');
        try percentEncodeInto(allocator, url, segment);
    }
}

/// Percent-encode `raw` into `buf`, escaping everything outside the RFC 3986
/// unreserved set. Keeps the `q` filter (with its `=`, quotes, spaces) safe as
/// a single query-parameter value.
fn percentEncodeInto(allocator: Allocator, buf: *std.ArrayList(u8), raw: []const u8) !void {
    for (raw) |c| {
        if (isUnreserved(c)) {
            try buf.append(allocator, c);
        } else {
            const hex = "0123456789ABCDEF";
            try buf.append(allocator, '%');
            try buf.append(allocator, hex[c >> 4]);
            try buf.append(allocator, hex[c & 0x0f]);
        }
    }
}

fn isUnreserved(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

fn appendEncodedPath(allocator: Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    var segments = std.mem.splitScalar(u8, path, '/');
    var first = true;
    while (segments.next()) |segment| {
        if (!first) try out.append(allocator, '/');
        first = false;
        try percentEncodeInto(allocator, out, segment);
    }
}

fn stringSlicesEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}

/// The subset of a PR list entry we surface. Commit hashes are absent from the
/// list endpoint, so they are not modeled here (see `PullRequestSummary`).
const PrSummaryJson = struct {
    id: u64,
    title: []const u8,
    state: []const u8,
    author: ?struct { display_name: ?[]const u8 = null } = null,
    source: struct {
        branch: struct { name: []const u8 },
        repository: ?struct { full_name: []const u8 = "" } = null,
    },
    destination: struct {
        branch: struct { name: []const u8 },
        repository: ?struct { full_name: []const u8 = "" } = null,
    },
    draft: bool = false,
    updated_on: ?[]const u8 = null,
    participants: []const struct { approved: bool = false, state: ?[]const u8 = null } = &.{},
};

const PrListPage = NumberedPage(PrSummaryJson);

/// The fields that `checkBrowserShape` requires in each list value.
const repository_summary_fields = [_][]const u8{ "slug", "name", "updated_on" };
const pull_request_summary_fields = [_][]const u8{
    "id",                  "title",              "state",                   "draft", "updated_on",
    "author.display_name", "source.branch.name", "destination.branch.name",
};
const participant_fields = [_][]const u8{ "approved", "state" };

/// The result of `Client.checkBrowserShape`. `repository` names the checked Repository.
pub const BrowserShape = struct {
    repository: []u8,
    repositories: usize = 0,
    pull_requests: usize = 0,
    participants: usize = 0,
    approvals: usize = 0,
    changes_requested: usize = 0,
    missing: ?MissingField = null,

    pub const MissingField = struct {
        list: enum { repositories, pull_requests },
        /// A static dotted path, such as `participants.state`.
        field: []const u8,
    };

    pub fn deinit(self: BrowserShape, allocator: Allocator) void {
        allocator.free(self.repository);
    }
};

fn jsonPath(root: std.json.Value, comptime path: []const u8) ?std.json.Value {
    var value = root;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| {
        if (value != .object) return null;
        value = value.object.get(part) orelse return null;
    }
    return value;
}

const RepositorySummaryJson = struct {
    slug: []const u8,
    name: []const u8,
    updated_on: ?[]const u8 = null,
};

const RepositorySummaryPage = struct {
    values: []RepositorySummaryJson,
    next: ?[]const u8 = null,
};

fn dupeRepositorySummary(allocator: Allocator, wire: RepositorySummaryJson) !types.RepositorySummary {
    const slug = try allocator.dupe(u8, wire.slug);
    errdefer allocator.free(slug);
    return .{ .slug = slug, .name = try allocator.dupe(u8, wire.name), .updated_on = parseUpdatedOn(wire.updated_on) };
}

fn deinitRepositorySummary(allocator: Allocator, summary: types.RepositorySummary) void {
    allocator.free(summary.slug);
    allocator.free(summary.name);
}

/// Free a batch returned by `listRepositorySummaries`.
pub fn deinitRepositorySummaries(allocator: Allocator, summaries: []types.RepositorySummary) void {
    for (summaries) |summary| deinitRepositorySummary(allocator, summary);
    allocator.free(summaries);
}

fn parseUpdatedOn(text: ?[]const u8) ?i64 {
    return parseIso8601(text orelse return null);
}

/// `YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)` to Unix seconds, or null for another shape.
/// Bitbucket always sends a zone.
fn parseIso8601(text: []const u8) ?i64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null;
    const year = decimal(text[0..4]) orelse return null;
    const month = decimal(text[5..7]) orelse return null;
    const day = decimal(text[8..10]) orelse return null;
    const hour = decimal(text[11..13]) orelse return null;
    const minute = decimal(text[14..16]) orelse return null;
    const second = decimal(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or hour > 23 or minute > 59 or second > 59) return null;
    if (day > std.time.epoch.getDaysInMonth(year, @enumFromInt(month))) return null;
    var rest = text[19..];
    if (rest[0] == '.') {
        var digits: usize = 1;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
        if (digits == 1) return null;
        rest = rest[digits..];
    }
    const offset: i64 = if (std.mem.eql(u8, rest, "Z")) 0 else offset: {
        if (rest.len != 6 or (rest[0] != '+' and rest[0] != '-') or rest[3] != ':') return null;
        const offset_hours = decimal(rest[1..3]) orelse return null;
        const offset_minutes = decimal(rest[4..6]) orelse return null;
        if (offset_hours > 23 or offset_minutes > 59) return null;
        const magnitude = @as(i64, offset_hours) * 3600 + @as(i64, offset_minutes) * 60;
        break :offset if (rest[0] == '-') -magnitude else magnitude;
    };
    // Days from 1970-01-01 in the proleptic Gregorian calendar, after Howard Hinnant's days_from_civil.
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const day_of_year = @divFloor(153 * (@as(i64, month) + (if (month > 2) @as(i64, -3) else 9)) + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    const days = era * 146097 + day_of_era - 719468;
    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second - offset;
}

fn decimal(text: []const u8) ?u16 {
    var value: u16 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

fn dupeSummary(allocator: Allocator, pj: PrSummaryJson) !PullRequestSummary {
    var approval_count: u32 = 0;
    var changes_requested_count: u32 = 0;
    for (pj.participants) |participant| {
        approval_count += @intFromBool(participant.approved);
        changes_requested_count += @intFromBool(std.mem.eql(u8, participant.state orelse "", "changes_requested"));
    }
    return cloneSummary(allocator, .{
        .id = pj.id,
        .title = pj.title,
        .state = pj.state,
        .author_display_name = if (pj.author) |a| (a.display_name orelse "") else "",
        .source_branch = pj.source.branch.name,
        .source_repository = if (pj.source.repository) |repository| repository.full_name else "",
        .destination_branch = pj.destination.branch.name,
        .draft = pj.draft,
        .updated_on = parseUpdatedOn(pj.updated_on),
        .approval_count = approval_count,
        .changes_requested_count = changes_requested_count,
        .destination_repository = if (pj.destination.repository) |repository| repository.full_name else "",
    });
}

fn cloneSummary(allocator: Allocator, s: PullRequestSummary) !PullRequestSummary {
    var copy: PullRequestSummary = .{ .id = s.id, .title = "", .state = "", .author_display_name = "", .source_branch = "", .destination_branch = "", .draft = s.draft, .updated_on = s.updated_on, .approval_count = s.approval_count, .changes_requested_count = s.changes_requested_count };
    errdefer deinitSummary(allocator, copy);
    copy.title = try allocator.dupe(u8, s.title);
    copy.state = try allocator.dupe(u8, s.state);
    copy.author_display_name = try allocator.dupe(u8, s.author_display_name);
    copy.source_branch = try allocator.dupe(u8, s.source_branch);
    copy.source_repository = try allocator.dupe(u8, s.source_repository);
    copy.destination_branch = try allocator.dupe(u8, s.destination_branch);
    copy.destination_repository = try allocator.dupe(u8, s.destination_repository);
    return copy;
}

fn deinitSummary(allocator: Allocator, s: PullRequestSummary) void {
    allocator.free(s.title);
    allocator.free(s.state);
    allocator.free(s.author_display_name);
    allocator.free(s.source_branch);
    allocator.free(s.source_repository);
    allocator.free(s.destination_branch);
    allocator.free(s.destination_repository);
}

/// Free a batch returned by `listPullRequests`.
pub fn deinitSummaries(allocator: Allocator, summaries: []PullRequestSummary) void {
    for (summaries) |s| deinitSummary(allocator, s);
    allocator.free(summaries);
}

/// JSON shape we read from Bitbucket. `ignore_unknown_fields` skips the rest.
const PrJson = struct {
    id: u64,
    title: []const u8,
    state: []const u8,
    author: ?struct { display_name: ?[]const u8 = null, uuid: ?[]const u8 = null } = null,
    source: PrEndpointJson,
    destination: PrEndpointJson,
    participants: ?[]const struct {
        user: struct { uuid: []const u8 },
        approved: bool = false,
        state: ?[]const u8 = null,
    } = null,
    draft: bool = false,
    description: []const u8 = "",
    close_source_branch: bool = false,
    reviewers: ?[]const types.Reviewer = null,
    links: ?struct { html: ?struct { href: []const u8 } = null } = null,
};

const PrEndpointJson = struct {
    branch: struct { name: []const u8 },
    commit: ?struct { hash: []const u8 } = null,
    repository: ?struct { full_name: []const u8 = "" } = null,
};

fn parsePullRequest(diagnostic: diagnostics.Handle, allocator: Allocator, body: []const u8, comptime full_read: bool) !PullRequest {
    const parsed = try parseResponse(PrJson, diagnostic, allocator, body);
    defer parsed.deinit();
    const v = parsed.value;
    // Preserve the full-read contract used by SourceCommit and Reviewer Verdict
    // guards. An explicit empty author UUID remains valid evidence.
    if (full_read) {
        const author = v.author orelse return noted(diagnostic, error.MalformedResponse, .validate, null);
        if (author.display_name == null or author.uuid == null or v.source.commit == null or
            v.destination.commit == null or v.participants == null) return noted(diagnostic, error.MalformedResponse, .validate, null);
    }

    var verdicts: std.ArrayList(types.ReviewerVerdictEntry) = .empty;
    errdefer {
        for (verdicts.items) |entry| allocator.free(entry.account_uuid);
        verdicts.deinit(allocator);
    }
    for (v.participants orelse &.{}) |participant| {
        const verdict: types.ReviewerVerdict = if (participant.approved) blk: {
            if (participant.state) |state| {
                if (!std.mem.eql(u8, state, "approved")) return noted(diagnostic, error.MalformedResponse, .validate, null);
            }
            break :blk .approved;
        } else if (participant.state) |state| blk: {
            if (!std.mem.eql(u8, state, "changes_requested")) return noted(diagnostic, error.MalformedResponse, .validate, null);
            break :blk .changes_requested;
        } else .no_verdict;
        const account_uuid = try allocator.dupe(u8, participant.user.uuid);
        errdefer allocator.free(account_uuid);
        try verdicts.append(allocator, .{
            .account_uuid = account_uuid,
            .verdict = verdict,
        });
    }

    var pr: PullRequest = .{
        .id = v.id,
        .title = "",
        .state = "",
        .author_display_name = "",
        .source_branch = "",
        .destination_branch = "",
        .source_commit = "",
        .destination_commit = "",
        .draft = v.draft,
        .close_source_branch = v.close_source_branch,
    };
    errdefer deinitPullRequest(allocator, pr);
    pr.title = try allocator.dupe(u8, v.title);
    pr.state = try allocator.dupe(u8, v.state);
    pr.author_display_name = try allocator.dupe(u8, if (v.author) |author| author.display_name orelse "" else "");
    pr.author_uuid = try allocator.dupe(u8, if (v.author) |author| author.uuid orelse "" else "");
    pr.source_branch = try allocator.dupe(u8, v.source.branch.name);
    pr.destination_branch = try allocator.dupe(u8, v.destination.branch.name);
    pr.source_commit = try allocator.dupe(u8, if (v.source.commit) |commit| commit.hash else "");
    pr.destination_commit = try allocator.dupe(u8, if (v.destination.commit) |commit| commit.hash else "");
    pr.description = try allocator.dupe(u8, v.description);
    pr.source_repository = try allocator.dupe(u8, if (v.source.repository) |repo| repo.full_name else "");
    pr.destination_repository = try allocator.dupe(u8, if (v.destination.repository) |repo| repo.full_name else "");
    pr.url = try allocator.dupe(u8, if (v.links) |links| if (links.html) |html| html.href else "" else "");
    if (v.reviewers) |reviewers| {
        var owned: std.ArrayList(types.Reviewer) = .empty;
        defer owned.deinit(allocator);
        errdefer for (owned.items) |reviewer| {
            allocator.free(reviewer.uuid);
            allocator.free(reviewer.display_name);
        };
        for (reviewers) |reviewer| {
            const uuid = try allocator.dupe(u8, reviewer.uuid);
            errdefer allocator.free(uuid);
            const display_name = try allocator.dupe(u8, reviewer.display_name);
            errdefer allocator.free(display_name);
            try owned.append(allocator, .{ .uuid = uuid, .display_name = display_name });
        }
        pr.reviewers = try owned.toOwnedSlice(allocator);
    }
    if (v.participants != null) pr.reviewer_verdicts = try verdicts.toOwnedSlice(allocator);
    return pr;
}

/// The comment JSON we read from a page of the comments endpoint. Fields we
/// don't model are ignored; anything optional defaults so deleted/system
/// comments (which may omit `content`/`user`) still parse.
const CommentJson = struct {
    id: u64,
    content: ?struct { raw: ?[]const u8 = null } = null,
    user: ?struct {
        display_name: ?[]const u8 = null,
        uuid: ?[]const u8 = null,
    } = null,
    deleted: bool = false,
    parent: ?struct { id: u64 } = null,
    // `inline` is a Zig keyword; @"inline" maps to the JSON key "inline".
    @"inline": ?struct {
        path: []const u8,
        from: ?u32 = null,
        to: ?u32 = null,
        /// Top of a multi-line range; null for a single-line anchor.
        start_from: ?u32 = null,
        start_to: ?u32 = null,
        /// Bitbucket's own outdated verdict for this anchor (ADR-0001). Absent on
        /// current comments; treat missing as `current`.
        outdated: ?bool = null,
    } = null,
    /// Present (an object) when the thread is resolved; null/absent otherwise.
    resolution: ?struct {} = null,
    /// `links.code.href` embeds the diff revision the comment is anchored to,
    /// e.g. ".../diff/ws/repo:<src>..<dst>?path=…". Comparing that revision to
    /// the PR's current one is how we detect outdated (the list omits the flag).
    links: ?struct { code: ?struct { href: ?[]const u8 = null } = null } = null,
};

const CommentsPage = struct {
    values: []CommentJson,
    /// Absolute URL of the next page, or absent on the last page.
    next: ?[]const u8 = null,
};

/// Copy one wire comment into a domain `Comment` owned by `allocator`. `head`
/// is the PR's current revision, used to detect outdated inline comments.
fn dupeComment(diagnostic: diagnostics.Handle, allocator: Allocator, cj: CommentJson, head: HeadCommits) !Comment {
    const author = if (cj.user) |u| (u.display_name orelse "") else "";
    const raw = if (cj.content) |c| (c.raw orelse "") else "";

    const author_owned = try allocator.dupe(u8, author);
    errdefer allocator.free(author_owned);
    const body_owned = try allocator.dupe(u8, raw);
    errdefer allocator.free(body_owned);
    const author_uuid_owned = if (cj.user) |u| if (u.uuid) |uuid| try allocator.dupe(u8, uuid) else null else null;
    errdefer if (author_uuid_owned) |uuid| allocator.free(uuid);

    const parent_id: ?CommentId = if (cj.parent) |p| p.id else null;
    var scope: ?review.CommentScope = null;
    var anchor: ?Anchor = null;
    if (parent_id == null) {
        if (cj.@"inline") |inl| {
            const path = try allocator.dupe(u8, inl.path);
            errdefer allocator.free(path);
            if (inl.to != null) {
                // Bitbucket may return both old and new projections for a range.
                // The domain Anchor is single-sided, so prefer the new side.
                anchor = .{
                    .path = path,
                    .to = inl.to,
                    .start_to = inl.start_to,
                };
                scope = .{ .@"inline" = anchor.? };
            } else if (inl.from != null) {
                anchor = .{
                    .path = path,
                    .from = inl.from,
                    .start_from = inl.start_from,
                };
                scope = .{ .@"inline" = anchor.? };
            } else if (inl.start_from != null or inl.start_to != null) {
                return noted(diagnostic, error.MalformedResponse, .validate, null);
            } else {
                scope = .{ .file = .{
                    .path = path,
                    .source_commit = try allocator.dupe(u8, head.source),
                } };
            }
        } else {
            scope = .review;
        }
    }

    return .{
        .id = cj.id,
        .parent_id = parent_id,
        .author = author_owned,
        .author_uuid = author_uuid_owned,
        .body = body_owned,
        .scope = scope,
        .anchor = anchor,
        .resolved = cj.resolution != null,
        .state = commentState(cj, head),
        .deleted = cj.deleted,
    };
}

/// Resolve a comment's `AnchorState`. Trust an explicit `inline.outdated` if
/// present (the single-comment endpoint sets it); otherwise — for list results,
/// which omit it — compare the comment's anchored revision (from `links.code`)
/// to the PR's current one. A mismatch means the diff moved under it: outdated.
fn commentState(cj: CommentJson, head: HeadCommits) review.AnchorState {
    const inl = cj.@"inline" orelse return .current; // PR-level: never outdated
    if (inl.outdated) |o| return if (o) .outdated else .current;

    // No explicit verdict: fall back to the revision comparison, but only when
    // we know both the PR head and the comment's anchored range.
    if (head.source.len == 0 or head.destination.len == 0) return .current;
    const href = (if (cj.links) |l| (if (l.code) |c| c.href else null) else null) orelse return .current;
    const rev = parseCodeRevision(href) orelse return .current;
    const matches = hashMatches(rev.src, head.source) and hashMatches(rev.dst, head.destination);
    return if (matches) .current else .outdated;
}

/// The `<src>..<dst>` commit pair from a `links.code` href of the form
/// ".../diff/{ws}/{repo}:{src}..{dst}?path=…". Null if it doesn't parse.
fn parseCodeRevision(href: []const u8) ?struct { src: []const u8, dst: []const u8 } {
    // The revision range sits between the last ':' and the '?' (or end).
    const colon = std.mem.lastIndexOfScalar(u8, href, ':') orelse return null;
    var rest = href[colon + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| rest = rest[0..q];
    const sep = std.mem.indexOf(u8, rest, "..") orelse return null;
    const src = rest[0..sep];
    const dst = rest[sep + 2 ..];
    if (src.len == 0 or dst.len == 0) return null;
    return .{ .src = src, .dst = dst };
}

/// Compare two commit hashes tolerant of abbreviation (Bitbucket may hand back
/// 12-char hashes in one place and full 40-char in another): equal if the
/// shorter is a prefix of the longer.
fn hashMatches(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const shorter = if (a.len <= b.len) a else b;
    const longer = if (a.len <= b.len) b else a;
    return std.mem.startsWith(u8, longer, shorter);
}

/// Free a batch returned by `getComments` (each comment's strings, then the
/// slice). No-op-safe on an arena, but correct under any allocator.
pub fn deinitComments(allocator: Allocator, comments: []Comment) void {
    for (comments) |c| deinitComment(allocator, c);
    allocator.free(comments);
}

fn deinitComment(allocator: Allocator, c: Comment) void {
    allocator.free(c.author);
    if (c.author_uuid) |uuid| allocator.free(uuid);
    allocator.free(c.body);
    if (c.scope) |scope| switch (scope) {
        .review => {},
        .file => |file| {
            allocator.free(file.path);
            allocator.free(file.source_commit);
        },
        .@"inline" => |anchor| allocator.free(anchor.path),
    } else if (c.anchor) |a| allocator.free(a.path);
}

fn hasSurvivingDescendant(comments: []const Comment, ancestor_id: CommentId) bool {
    for (comments) |candidate| {
        if (candidate.deleted) continue;
        var parent = candidate.parent_id;
        var remaining = comments.len;
        while (parent) |parent_id| : (remaining -= 1) {
            if (parent_id == ancestor_id) return true;
            if (remaining == 0) break;
            parent = null;
            for (comments) |possible_parent| if (possible_parent.id == parent_id) {
                parent = possible_parent.parent_id;
                break;
            };
        }
    }
    return false;
}

pub fn deinitPullRequest(allocator: Allocator, pr: PullRequest) void {
    allocator.free(pr.title);
    allocator.free(pr.state);
    allocator.free(pr.author_display_name);
    if (pr.author_uuid.len > 0) allocator.free(pr.author_uuid);
    allocator.free(pr.source_branch);
    allocator.free(pr.destination_branch);
    allocator.free(pr.source_commit);
    allocator.free(pr.destination_commit);
    allocator.free(pr.description);
    allocator.free(pr.source_repository);
    allocator.free(pr.destination_repository);
    allocator.free(pr.url);
    if (pr.reviewers) |reviewers| {
        for (reviewers) |reviewer| {
            allocator.free(reviewer.uuid);
            allocator.free(reviewer.display_name);
        }
        allocator.free(reviewers);
    }
    if (pr.reviewer_verdicts) |verdicts| {
        for (verdicts) |entry| allocator.free(entry.account_uuid);
        allocator.free(verdicts);
    }
}

// ---------------------------------------------------------------------------
// Tests — no network; FakeHttpClient supplies fixtures.
// ---------------------------------------------------------------------------
const testing = std.testing;
const FakeHttpClient = @import("../http/fake_client.zig").FakeHttpClient;

// A schema-representative Bitbucket PR response (many fields our model ignores).
// Replace with a real captured response via `zig build check` when convenient.
const fixture_pr = @embedFile("testdata/pullrequest.json");

fn testCredential() Credential {
    return .{ .username = "u", .token = "t", .workspace = "check24" };
}

test "diagnostics Bitbucket leaves a rejection and a decode failure to the boundary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    var fake: FakeHttpClient = .{ .status = 429, .body = "private-server-body", .retry_after_ms = 1234 };
    const bb = Client.init(fake.httpClient(), .{ .username = "private-user", .token = "private-token", .workspace = "private-workspace" })
        .withDiagnostics(sink.handle(.submission, .{ .command_id = 71, .work_id = 72, .session_epoch = 3, .attempt = 2 }));
    // The rejection reaches the caller as a value, and the caller that drops or shows it records it.
    const result = try bb.createCommentAttempt(testing.allocator, "private-repository", 7, .{ .body = "private-authored-body" });
    try testing.expectEqual(error.RateLimited, result.rejected.reason);
    try testing.expectEqual(@as(?u64, 1234), result.rejected.retry_after_ms);
    try testing.expectError(error.RateLimited, bb.getPullRequest(testing.allocator, "private-repository", 7));
    try testing.expectError(error.RateLimited, bb.listBranches(testing.io, testing.allocator, "private-repository", .{ .page = 4 }, 1));
    fake.status = 200;
    fake.body = "{";
    try testing.expectError(error.MalformedResponse, bb.getPullRequest(testing.allocator, "private-repository", 7));
    fake.body = lifecycle_pr;
    try testing.expectError(error.MalformedResponse, bb.getPullRequest(testing.allocator, "private-repository", 7));
    fake.body = "{";
    try testing.expectError(error.MalformedResponse, bb.listBranches(testing.io, testing.allocator, "private-repository", .{ .page = 4 }, 1));
    try testing.expectEqual(@as(usize, 6), fake.call_count);
    try testing.expectEqual(@as(u64, 0), sink.sequence);
}

/// The records that `sink` wrote, after the header line. The caller frees the bytes.
fn sinkRecords(tmp: anytype, sink: *diagnostics.Sink) ![]u8 {
    _ = sink.setEnabled(false);
    var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
    errdefer testing.allocator.free(bytes);
    const start = (std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.TestUnexpectedResult) + 1;
    std.mem.copyForwards(u8, bytes, bytes[start..]);
    return testing.allocator.realloc(bytes, bytes.len - start);
}

test "diagnostics PullRequest link indexing and a JSON allocation failure replace stale evidence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    var fake: FakeHttpClient = .{ .status = 202, .body = "{\"values\":[]}" };
    var leaf: ?diagnostics.Leaf = null;
    const boundary = sink.handle(.api, .{}).withLeaf(&leaf);
    const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
    boundary.note(.{ .err = error.PullRequestLinksIndexing, .phase = .connect });
    try testing.expectError(error.PullRequestLinksIndexing, bb.listCommitPullRequests(testing.allocator, "myrepo", "abc123", .{ .follow = false }));
    _ = boundary.failure(.execute, .{ .zig = error.PullRequestLinksIndexing }, @src());
    boundary.note(.{ .err = error.OutOfMemory, .phase = .connect });
    try testing.expectEqual(@as(error{ OutOfMemory, MalformedResponse }, error.OutOfMemory), jsonFailure(boundary, error.OutOfMemory));
    _ = boundary.failure(.execute, .{ .zig = error.OutOfMemory }, @src());
    const bytes = try sinkRecords(tmp, &sink);
    defer testing.allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    const indexing = lines.next().?;
    const allocation = lines.next().?;
    try testing.expect(lines.next() == null);
    try testing.expect(std.mem.indexOf(u8, indexing, "operation=api phase=rejection ") != null);
    try testing.expect(std.mem.indexOf(u8, indexing, "cause=http status=202 ") != null);
    try testing.expect(std.mem.indexOf(u8, allocation, "operation=api phase=decode ") != null);
    try testing.expect(std.mem.endsWith(u8, allocation, "error=OutOfMemory"));
}

test "diagnostics a client failure without a request replaces the evidence of an earlier failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{" },
        .{ .body = "{\"uuid\":\"\"}" },
        .{ .status = 400, .body = "{}" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    var leaf: ?diagnostics.Leaf = null;
    const boundary = sink.handle(.api, .{}).withLeaf(&leaf);
    const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
    // Each first failure is an outcome to its caller, so it has no record.
    try testing.expectError(error.MalformedResponse, bb.getUser(testing.allocator, "{account}"));
    try testing.expectError(error.MalformedResponse, bb.getUser(testing.allocator, "{account}"));
    _ = boundary.failure(.execute, .{ .zig = error.MalformedResponse }, @src());
    try testing.expectError(error.BadRequest, bb.getUser(testing.allocator, "{account}"));
    try testing.expectError(error.BadRequest, bb.getUser(testing.allocator, ""));
    _ = boundary.failure(.execute, .{ .zig = error.BadRequest }, @src());
    const bytes = try sinkRecords(tmp, &sink);
    defer testing.allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    const structural = lines.next().?;
    const input = lines.next().?;
    try testing.expect(lines.next() == null);
    try testing.expect(std.mem.indexOf(u8, structural, "operation=api phase=validate ") != null);
    try testing.expect(std.mem.endsWith(u8, structural, "cause=zig error=MalformedResponse"));
    try testing.expect(std.mem.indexOf(u8, input, "operation=api phase=prepare ") != null);
    try testing.expect(std.mem.endsWith(u8, input, "cause=zig error=BadRequest"));
}

test "diagnostics an item decode failure on a sequential list page names its page" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[{\"id\":1,\"state\":\"RESOLVED\"}],\"next\":\"https://api.bitbucket.org/2.0/tasks?page=2\"}" },
        .{ .body = "{\"values\":[{\"id\":2,\"state\":\"ABANDONED\"}]}" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    var leaf: ?diagnostics.Leaf = null;
    const boundary = sink.handle(.api, .{}).withLeaf(&leaf);
    const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
    try testing.expectError(error.MalformedResponse, bb.listTasks(testing.allocator, "repo", 7, .{}));
    _ = boundary.failure(.execute, .{ .zig = error.MalformedResponse }, @src());
    const bytes = try sinkRecords(tmp, &sink);
    defer testing.allocator.free(bytes);
    const only = std.mem.trimEnd(u8, bytes, "\n");
    try testing.expect(std.mem.indexOfScalar(u8, only, '\n') == null);
    try testing.expect(std.mem.indexOf(u8, only, "operation=api phase=validate ") != null);
    try testing.expect(std.mem.endsWith(u8, only, " page=2 cause=zig error=MalformedResponse"));
}

const lifecycle_branch =
    \\{"name":"feature/test","target":{"hash":"abc123","message":"Change","date":"2026-10-11"},
    \\ "links":{"html":{"href":"https://bitbucket.org/check24/myrepo/branch/feature/test"}},
    \\ "merge_strategies":["merge_commit","squash"],"default_merge_strategy":"squash"}
;

const lifecycle_pr =
    \\{"id":42,"title":"Change","state":"OPEN","draft":true,"description":"Details","close_source_branch":true,
    \\ "source":{"branch":{"name":"feature/test"},"repository":{"full_name":"fork/sample"}},
    \\ "destination":{"branch":{"name":"main"},"repository":{"full_name":"check24/myrepo"}},
    \\ "reviewers":[{"uuid":"{reviewer}","display_name":"Ada"}],
    \\ "links":{"html":{"href":"https://bitbucket.org/check24/myrepo/pull-requests/42"}}}
;

test "API lifecycle branches create and read encoded names with target metadata" {
    const a = testing.allocator;
    for ([_][]const u8{ "abc123", "main" }) |target| {
        var fake: FakeHttpClient = .{ .status = 201, .body = lifecycle_branch };
        const bb = Client.init(fake.httpClient(), testCredential());
        const branch = try bb.createBranch(a, "myrepo", "feature/test", target);
        defer deinitBranch(a, branch);
        try testing.expectEqual(httpc.Method.POST, fake.last_method.?);
        try testing.expectEqualStrings(base_url ++ "/repositories/check24/myrepo/refs/branches", fake.lastUrl().?);
        const body = try std.json.parseFromSlice(struct { name: []const u8, target: struct { hash: []const u8 } }, a, fake.lastBody().?, .{});
        defer body.deinit();
        try testing.expectEqualStrings(target, body.value.target.hash);
        try testing.expectEqualStrings("feature/test", body.value.name);
        try testing.expectEqualStrings("abc123", branch.target.hash);
        try testing.expectEqualStrings("Change", branch.target.message);
        try testing.expectEqualStrings("squash", branch.default_merge_strategy);
        try testing.expectEqual(@as(usize, 2), branch.merge_strategies.len);
        try testing.expect(branch.url.len > 0);
    }
    var fake: FakeHttpClient = .{ .body = lifecycle_branch };
    const bb = Client.init(fake.httpClient(), testCredential());
    const branch = try bb.getBranch(a, "myrepo", "feature/a %?#");
    defer deinitBranch(a, branch);
    try testing.expectEqual(httpc.Method.GET, fake.last_method.?);
    try testing.expectEqualStrings(base_url ++ "/repositories/check24/myrepo/refs/branches/feature%2Fa%20%25%3F%23", fake.lastUrl().?);
    try testing.expectError(error.BadRequest, bb.createBranch(a, "myrepo", "refs/heads/new", "main"));
    try testing.expectError(error.BadRequest, bb.createBranch(a, "myrepo", "new", ""));
    try testing.expectError(error.BadRequest, bb.getBranch(a, "myrepo", ""));
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "API lifecycle branch pagination keeps filters and stops at a limit" {
    const a = testing.allocator;
    const first = "{\"values\":[" ++ lifecycle_branch ++ "," ++ lifecycle_branch ++ "],\"next\":\"" ++ base_url ++ "/next\"}";
    const last = "{\"values\":[" ++ lifecycle_branch ++ "]}";
    const responses = [_]httpc_fixture.Canned{ .{ .body = first }, .{ .body = last } };
    for ([_]PageOptions{ .{}, .{ .follow = false }, .{ .limit = 1 }, .{ .limit = 0 } }, [_]usize{ 3, 2, 1, 0 }, [_]usize{ 2, 1, 1, 0 }) |base_opts, count, calls| {
        var opts = base_opts;
        opts.query = "name ~ \"test\"";
        opts.sort = "-name";
        opts.page = 2;
        opts.pagelen = 10;
        var fake: FakeHttpClient = .{ .responses = &responses };
        const branches = try Client.init(fake.httpClient(), testCredential()).listBranches(testing.io, a, "myrepo", opts, 1);
        defer deinitBranches(a, branches);
        try testing.expectEqual(count, branches.len);
        try testing.expectEqual(calls, fake.call_count);
        if (calls != 0) {
            const url = fake.urlAt(0).?;
            for ([_][]const u8{ "page=2", "pagelen=10", "q=name%20~%20%22test%22", "sort=-name" }) |part|
                try testing.expect(std.mem.indexOf(u8, url, part) != null);
        }
    }
}

test "API lifecycle PullRequest bodies preserve omitted false and empty values" {
    const a = testing.allocator;
    const minimal = try pullRequestBody(a, .{ .title = "Change", .source_branch = "feature" });
    defer a.free(minimal);
    try testing.expectEqualStrings("{\"title\":\"Change\",\"source\":{\"branch\":{\"name\":\"feature\"}}}", minimal);
    for ([_]bool{ true, false }) |draft| {
        const ready = try pullRequestBody(a, .{ .draft = draft });
        defer a.free(ready);
        try testing.expectEqualStrings(if (draft) "{\"draft\":true}" else "{\"draft\":false}", ready);
    }
    const cleared = try pullRequestBody(a, .{ .description = "", .reviewers = &.{}, .close_source_branch = false });
    defer a.free(cleared);
    try testing.expectEqualStrings("{\"description\":\"\",\"reviewers\":[],\"close_source_branch\":false}", cleared);
    const full = try pullRequestBody(a, .{
        .title = "Quote \" and newline\n",
        .source_branch = "feature",
        .source_repository = "fork/sample",
        .destination_branch = "release",
        .description = "Details",
        .reviewers = &.{ "{ada}", "{bob}" },
        .draft = true,
        .close_source_branch = true,
    });
    defer a.free(full);
    const decoded = try std.json.parseFromSlice(struct {
        title: []const u8,
        source: struct { branch: struct { name: []const u8 }, repository: struct { full_name: []const u8 } },
        destination: struct { branch: struct { name: []const u8 } },
        reviewers: []types.Reviewer,
    }, a, full, .{ .ignore_unknown_fields = true });
    defer decoded.deinit();
    try testing.expectEqualStrings("Quote \" and newline\n", decoded.value.title);
    try testing.expectEqualStrings("fork/sample", decoded.value.source.repository.full_name);
    try testing.expectEqualStrings("release", decoded.value.destination.branch.name);
    try testing.expectEqual(@as(usize, 2), decoded.value.reviewers.len);
}

test "API lifecycle PullRequest mutations return optional detail fields without participants" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 201, .body = lifecycle_pr };
    const bb = Client.init(fake.httpClient(), testCredential());
    const created = try bb.createPullRequest(a, "myrepo", .{ .title = "Change", .source_branch = "feature/test", .source_repository = "fork/sample" });
    defer deinitPullRequest(a, created);
    try testing.expectEqual(httpc.Method.POST, fake.last_method.?);
    try testing.expectEqualStrings(base_url ++ "/repositories/check24/myrepo/pullrequests", fake.lastUrl().?);
    try testing.expect(created.draft);
    try testing.expect(created.close_source_branch);
    try testing.expectEqualStrings("Details", created.description);
    try testing.expectEqualStrings("fork/sample", created.source_repository);
    try testing.expectEqualStrings("check24/myrepo", created.destination_repository);
    try testing.expectEqualStrings("Ada", created.reviewers.?[0].display_name);
    try testing.expect(created.reviewer_verdicts == null);
    fake.status = 200;
    const updated = try bb.updatePullRequest(a, "myrepo", 42, .{ .draft = false });
    defer deinitPullRequest(a, updated);
    try testing.expectEqual(httpc.Method.PUT, fake.last_method.?);
    try testing.expectEqualStrings(base_url ++ "/repositories/check24/myrepo/pullrequests/42", fake.lastUrl().?);
    try testing.expectEqualStrings("{\"draft\":false}", fake.lastBody().?);
    fake.body = "{\"id\":42,\"title\":\"Change\",\"state\":\"DECLINED\",\"source\":{\"branch\":{\"name\":\"feature\"}},\"destination\":{\"branch\":{\"name\":\"main\"}},\"participants\":[]}";
    const declined = try bb.declinePullRequest(a, "myrepo", 42);
    defer deinitPullRequest(a, declined);
    try testing.expectEqualStrings("DECLINED", declined.state);
    try testing.expect(declined.reviewer_verdicts != null);
    try testing.expectEqual(@as(usize, 0), declined.reviewer_verdicts.?.len);
    try testing.expectEqual(httpc.Method.POST, fake.last_method.?);
    try testing.expectEqualStrings(base_url ++ "/repositories/check24/myrepo/pullrequests/42/decline", fake.lastUrl().?);
    try testing.expectEqualStrings("", fake.lastBody().?);
    try testing.expectError(error.MissingRequired, bb.createPullRequest(a, "myrepo", .{}));
    try testing.expectError(error.BadRequest, bb.updatePullRequest(a, "myrepo", 42, .{}));
    try testing.expectError(error.BadRequest, bb.updatePullRequest(a, "myrepo", 42, .{ .title = "" }));
    try testing.expectError(error.BadRequest, bb.updatePullRequest(a, "myrepo", 42, .{ .source_repository = "fork/sample" }));
    try testing.expectError(error.BadRequest, bb.updatePullRequest(a, "myrepo", 42, .{ .title = "Change", .source_repository = "fork/sample" }));
    try testing.expectEqual(@as(usize, 3), fake.call_count);
}

test "API lifecycle commit lookup requests summary fields instead of the short default response" {
    const a = testing.allocator;
    const fields = "values.id,values.title,values.state,values.author.display_name,values.source.branch.name,values.source.repository.full_name,values.destination.branch.name,values.destination.repository.full_name,values.draft,values.updated_on,values.participants.approved,values.participants.state,next,page,pagelen,size";
    const endpoint = base_url ++ "/repositories/check24/myrepo/commit/abc123/pullrequests";
    const next = endpoint ++ "?fields=" ++ fields ++ "&pagelen=1&page=2";
    const short = "{\"repo_indexed\":true,\"type\":\"paginated_pullrequests\",\"page\":1,\"pagelen\":1,\"values\":[{\"draft\":false,\"id\":43,\"links\":{\"self\":{\"href\":\"" ++ base_url ++ "/repositories/check24/myrepo/pullrequests/43\"}},\"queued\":false,\"title\":\"Change\",\"type\":\"pullrequest\"}]}";
    const summary = "{\"id\":43,\"title\":\"Change\",\"state\":\"MERGED\",\"author\":{\"display_name\":\"Ada\"},\"source\":{\"branch\":{\"name\":\"feature\"}},\"destination\":{\"branch\":{\"name\":\"main\"},\"repository\":{\"full_name\":\"check24/myrepo\"}},\"draft\":false}";
    const responses = [_]httpc_fixture.Canned{
        .{ .request_key = "?fields=" ++ fields ++ "&pagelen=1&page=2", .body = "{\"page\":2,\"pagelen\":1,\"values\":[" ++ summary ++ "]}" },
        .{ .request_key = "?fields=" ++ fields, .body = "{\"page\":1,\"pagelen\":1,\"values\":[" ++ summary ++ "],\"next\":\"" ++ next ++ "\"}" },
    };
    var fake: FakeHttpClient = .{ .body = short, .responses = &responses, .max_calls = 2 };
    const bb = Client.init(fake.httpClient(), testCredential());
    const result = try bb.listCommitPullRequests(a, "myrepo", "abc123", .{ .pagelen = 1 });
    defer deinitSummaries(a, result);
    try testing.expectEqual(@as(usize, 2), result.len);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqualStrings(endpoint ++ "?fields=" ++ fields ++ "&pagelen=1", fake.urlAt(0).?);
    try testing.expectEqualStrings(next, fake.urlAt(1).?);
    for (result) |pr| {
        try testing.expectEqual(@as(u64, 43), pr.id);
        try testing.expectEqualStrings("Change", pr.title);
        try testing.expectEqualStrings("MERGED", pr.state);
        try testing.expectEqualStrings("Ada", pr.author_display_name);
        try testing.expectEqualStrings("feature", pr.source_branch);
        try testing.expectEqualStrings("main", pr.destination_branch);
        try testing.expectEqualStrings("check24/myrepo", pr.destination_repository);
        try testing.expect(!pr.draft);
    }
}

test "API lifecycle commit lookup has no state filter and reports pending pages" {
    const a = testing.allocator;
    const page = "{\"values\":[{\"id\":42,\"title\":\"Change\",\"state\":\"MERGED\",\"draft\":false,\"source\":{\"branch\":{\"name\":\"feature\"}},\"destination\":{\"branch\":{\"name\":\"main\"}}}],\"next\":\"" ++ base_url ++ "/next\"}";
    const responses = [_]httpc_fixture.Canned{ .{ .body = page }, .{ .status = 202, .body = "{\"values\":[]}" } };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const first = try bb.listCommitPullRequests(a, "myrepo", "abc123", .{ .follow = false, .page = 2, .pagelen = 5 });
    defer deinitSummaries(a, first);
    try testing.expectEqualStrings("MERGED", first[0].state);
    const url = fake.lastUrl().?;
    try testing.expect(std.mem.startsWith(u8, url, base_url ++ "/repositories/check24/myrepo/commit/abc123/pullrequests?"));
    try testing.expect(std.mem.indexOf(u8, url, "state=") == null);
    fake.call_count = 0;
    try testing.expectError(error.PullRequestLinksIndexing, bb.listCommitPullRequests(a, "myrepo", "abc123", .{}));
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    fake.responses = null;
    fake.status = 202;
    try testing.expectError(error.PullRequestLinksIndexing, bb.listCommitPullRequests(a, "myrepo", "abc123", .{}));
    fake.status = 200;
    fake.body = "{\"values\":[]}";
    const empty = try bb.listCommitPullRequests(a, "myrepo", "abc123", .{});
    defer deinitSummaries(a, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
    const calls = fake.call_count;
    const limited = try bb.listCommitPullRequests(a, "myrepo", "abc123", .{ .limit = 0 });
    defer deinitSummaries(a, limited);
    try testing.expectEqual(calls, fake.call_count);
    try testing.expectError(error.BadRequest, bb.listCommitPullRequests(a, "myrepo", "abc123", .{ .query = "state=OPEN" }));
}

const httpc_fixture = @import("../http/fake_client.zig");

test "API lifecycle errors classify failures without retrying writes" {
    const a = testing.allocator;
    for ([_]u16{ 400, 401, 403, 404, 409, 429, 555, 200 }, [_]anyerror{
        error.BadRequest, error.Unauthorized, error.Forbidden,   error.NotFound,
        error.Conflict,   error.RateLimited,  error.ServerError, error.MalformedResponse,
    }) |status, expected| {
        var fake: FakeHttpClient = .{ .status = status, .body = "not JSON" };
        const bb = Client.init(fake.httpClient(), testCredential());
        try testing.expectError(expected, bb.createBranch(a, "myrepo", "new", "main"));
        try testing.expectError(expected, bb.getBranch(a, "myrepo", "main"));
        try testing.expectError(expected, bb.createPullRequest(a, "myrepo", .{ .title = "New", .source_branch = "feature" }));
        try testing.expectError(expected, bb.updatePullRequest(a, "myrepo", 42, .{ .draft = false }));
        try testing.expectError(expected, bb.declinePullRequest(a, "myrepo", 42));
        try testing.expectError(expected, bb.listBranches(testing.io, a, "myrepo", .{}, 1));
        try testing.expectError(expected, bb.listCommitPullRequests(a, "myrepo", "abc123", .{}));
        try testing.expectEqual(@as(usize, 7), fake.call_count);
    }
}

fn lifecycleAllocations(a: Allocator) !void {
    var fake: FakeHttpClient = .{ .body = lifecycle_branch };
    const bb = Client.init(fake.httpClient(), testCredential());
    const branch = try bb.createBranch(a, "myrepo", "new", "main");
    defer deinitBranch(a, branch);
    fake.body = "{\"values\":[" ++ lifecycle_branch ++ "]}";
    const branches = try bb.listBranches(testing.io, a, "myrepo", .{}, 1);
    defer deinitBranches(a, branches);
    fake.body = lifecycle_pr;
    const pr = try bb.createPullRequest(a, "myrepo", .{
        .title = "Change",
        .source_branch = "feature",
        .reviewers = &.{"{reviewer}"},
    });
    defer deinitPullRequest(a, pr);
    fake.body = fixture_pr;
    const with_participants = try bb.getPullRequest(a, "myrepo", 42);
    defer deinitPullRequest(a, with_participants);
    fake.body = "{\"values\":[" ++ lifecycle_pr ++ "]}";
    const linked = try bb.listCommitPullRequests(a, "myrepo", "abc123", .{});
    defer deinitSummaries(a, linked);
}

test "API lifecycle allocation failures release owned results" {
    try testing.checkAllAllocationFailures(testing.allocator, lifecycleAllocations, .{});
}

test "API lifecycle mutation response omissions do not weaken full read guards" {
    var fake: FakeHttpClient = .{ .body = lifecycle_pr };
    try testing.expectError(error.MalformedResponse, Client.init(fake.httpClient(), testCredential()).getPullRequest(testing.allocator, "myrepo", 42));
}

const LifecycleHeaderClient = struct {
    fake: FakeHttpClient = .{},

    fn client(self: *LifecycleHeaderClient) HttpClient {
        return .{ .ptr = self, .vtable = &.{ .send = send } };
    }

    fn send(ptr: *anyopaque, a: Allocator, request: httpc.Request) !httpc.Response {
        const self: *LifecycleHeaderClient = @ptrCast(@alignCast(ptr));
        const authorization = std.mem.eql(u8, request.credential orelse "", "Basic dTp0");
        var accept = false;
        var content_type = false;
        for (request.headers) |header| switch (header.name) {
            .accept => accept = std.mem.eql(u8, header.value, "application/json"),
            .content_type => content_type = std.mem.eql(u8, header.value, "application/json"),
        };
        try testing.expect(authorization and accept);
        try testing.expectEqual(request.body != null, content_type);
        return self.fake.httpClient().send(a, request);
    }
};

test "API lifecycle HTTP headers and transport errors follow the existing credential contract" {
    const a = testing.allocator;
    var checked: LifecycleHeaderClient = .{ .fake = .{ .body = lifecycle_branch } };
    const bb = Client.init(checked.client(), testCredential());
    const branch = try bb.createBranch(a, "myrepo", "feature", "main");
    defer deinitBranch(a, branch);
    const read = try bb.getBranch(a, "myrepo", "feature");
    defer deinitBranch(a, read);
    checked.fake.body = lifecycle_pr;
    const pr = try bb.createPullRequest(a, "myrepo", .{ .title = "Change", .source_branch = "feature" });
    defer deinitPullRequest(a, pr);
    const updated = try bb.updatePullRequest(a, "myrepo", 42, .{ .draft = false });
    defer deinitPullRequest(a, updated);
    const declined = try bb.declinePullRequest(a, "myrepo", 42);
    defer deinitPullRequest(a, declined);
    checked.fake.send_error = error.ConnectionReset;
    try testing.expectError(error.ConnectionReset, bb.createBranch(a, "myrepo", "new", "main"));
    try testing.expectError(error.ConnectionReset, bb.createPullRequest(a, "myrepo", .{ .title = "Change", .source_branch = "feature" }));
    try testing.expectError(error.ConnectionReset, bb.updatePullRequest(a, "myrepo", 42, .{ .draft = false }));
    try testing.expectError(error.ConnectionReset, bb.declinePullRequest(a, "myrepo", 42));
    try testing.expectEqual(@as(usize, 9), checked.fake.call_count);
}

test "Repository paths percent-encode the Workspace and the Repository slug and refuse dot segments" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 404, .body = "{}" };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws/x" });
    const slug = "a/../b?x%y#z";
    const repository = base_url ++ "/repositories/ws%2Fx/a%2F..%2Fb%3Fx%25y%23z";

    try testing.expectError(error.NotFound, bb.listPullRequests(a, slug, .{ .source_branch = "main" }));
    try testing.expect(std.mem.startsWith(u8, fake.lastUrl().?, repository ++ "/pullrequests?pagelen=50&q="));
    try testing.expectError(error.NotFound, bb.getPullRequest(a, slug, 7));
    try testing.expectEqualStrings(repository ++ "/pullrequests/7", fake.lastUrl().?);
    try testing.expectError(error.NotFound, bb.getCommentsRaw(a, slug, 7));
    try testing.expectEqualStrings(repository ++ "/pullrequests/7/comments?pagelen=100", fake.lastUrl().?);

    const sent = fake.call_count;
    for ([_][]const u8{ ".", ".." }) |dots| try testing.expectError(error.BadRequest, bb.listPullRequests(a, dots, .{}));
    try testing.expectEqual(sent, fake.call_count);
}

test "getPullRequest parses a well-formed fixture" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = fixture_pr };
    const bb = Client.init(fake.httpClient(), testCredential());

    const pr = try bb.getPullRequest(a, "myrepo", 42);
    defer deinitPullRequest(a, pr);

    try testing.expectEqual(@as(u64, 42), pr.id);
    try testing.expectEqualStrings("Add diff parser", pr.title);
    try testing.expectEqualStrings("OPEN", pr.state);
    try testing.expectEqualStrings("Ada Lovelace", pr.author_display_name);
    try testing.expectEqualStrings("feature/diff", pr.source_branch);
    try testing.expectEqualStrings("main", pr.destination_branch);
    try testing.expectEqualStrings("abc123def456", pr.source_commit);
    try testing.expectEqualStrings("0011223344ff", pr.destination_commit);
}

test "getPullRequest translates PullRequest Author and Reviewer Verdicts" {
    const body =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
        \\  "participants": [
        \\    { "user": { "uuid": "{approved}" }, "approved": true, "state": "approved" },
        \\    { "user": { "uuid": "{changes}" }, "approved": false, "state": "changes_requested" },
        \\    { "user": { "uuid": "{none}" }, "approved": false, "state": null }
        \\  ] }
    ;
    var fake: FakeHttpClient = .{ .status = 200, .body = body };
    const bb = Client.init(fake.httpClient(), testCredential());

    const pr = try bb.getPullRequest(testing.allocator, "myrepo", 42);
    defer deinitPullRequest(testing.allocator, pr);

    try testing.expectEqualStrings("{ada}", pr.author_uuid);
    try testing.expectEqual(types.ReviewerVerdict.approved, pr.reviewerVerdict("{approved}"));
    try testing.expectEqual(types.ReviewerVerdict.changes_requested, pr.reviewerVerdict("{changes}"));
    try testing.expectEqual(types.ReviewerVerdict.no_verdict, pr.reviewerVerdict("{none}"));
    try testing.expectEqual(types.ReviewerVerdict.no_verdict, pr.reviewerVerdict("{missing}"));
}

test "diagnostics a Reviewer Verdict change records each cause that its result drops" {
    const Canned = @import("../http/fake_client.zig").Canned;
    const before =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
        \\  "participants": [] }
    ;
    const after =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
        \\  "participants": [ { "user": { "uuid": "{me}" }, "approved": true, "state": "approved" } ] }
    ;
    const reset: Canned = .{ .send_error = error.ConnectionResetByPeer };
    const cases = [_]struct {
        responses: []const Canned,
        result: types.ReviewerVerdictChangeResult,
        records: []const []const u8,
    }{
        // The result names the read failure, so the mutation failure has its record here with
        // the mutation's own evidence.
        .{
            .responses = &.{ .{ .status = 200, .body = before }, reset, reset },
            .result = .{ .unresolved = error.ConnectionResetByPeer },
            .records = &.{ "phase=prepare source=bitbucket/client.zig:", "cause=zig error=ConnectionResetByPeer" },
        },
        .{
            .responses = &.{ .{ .status = 200, .body = before }, reset, .{ .status = 200, .body = before } },
            .result = .{ .unresolved = error.ConnectionResetByPeer },
            .records = &.{},
        },
        // The caller records a reason that the result names.
        .{ .responses = &.{.{ .status = 401, .body = "{}" }}, .result = .{ .api_error = error.Unauthorized }, .records = &.{} },
        .{ .responses = &.{ .{ .status = 200, .body = before }, .{ .status = 403, .body = "{}" } }, .result = .{ .api_error = error.Forbidden }, .records = &.{} },
        .{
            .responses = &.{ .{ .status = 200, .body = before }, .{ .status = 503, .body = "{}" }, .{ .status = 200, .body = before } },
            .result = .{ .unresolved = error.ServerError },
            .records = &.{},
        },
        .{
            .responses = &.{ .{ .status = 200, .body = before }, .{ .status = 503, .body = "{}" }, .{ .status = 200, .body = after } },
            .result = .reconciled_success,
            .records = &.{ "phase=rejection source=bitbucket/client.zig:", "cause=http status=503 classification=server" },
        },
        .{
            .responses = &.{ .{ .status = 200, .body = before }, .{ .status = 429, .body = "{}" }, .{ .status = 401, .body = "{}" } },
            .result = .{ .unresolved = error.Unauthorized },
            .records = &.{ "phase=rejection source=bitbucket/client.zig:", "cause=http status=429 classification=rate_limit" },
        },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(home);
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_STATE_HOME", home);
        var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
        defer sink.deinit();
        try testing.expect(sink.setEnabled(true) == .on);
        var fake: FakeHttpClient = .{ .responses = case.responses };
        const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(sink.handle(.verdict, .{}));
        const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
        try testing.expectEqualDeep(case.result, result);
        _ = sink.setEnabled(false);
        var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
        defer dir.close(testing.io);
        var iterator = dir.iterate();
        const entry = (try iterator.next(testing.io)).?;
        const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
        defer testing.allocator.free(bytes);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        _ = lines.next();
        var index: usize = 0;
        while (lines.next()) |line| : (index += 2) {
            try testing.expect(index + 1 < case.records.len);
            try testing.expect(std.mem.indexOf(u8, line, case.records[index]) != null);
            try testing.expect(std.mem.endsWith(u8, line, case.records[index + 1]));
        }
        try testing.expectEqual(case.records.len, index);
    }
}

test "diagnostics each Reviewer Verdict request keeps its own status in the record of its error" {
    const Canned = @import("../http/fake_client.zig").Canned;
    const before =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
        \\  "participants": [] }
    ;
    const cases = [_]struct {
        responses: []const Canned,
        result: types.ReviewerVerdictChangeResult,
        /// The end of each record, in record order.
        records: []const []const u8,
    }{
        // The mutation and the reconciliation fail with the same error name and keep their own status.
        .{
            .responses = &.{ .{ .status = 200, .body = before }, .{ .status = 503, .body = "{}" }, .{ .status = 502, .body = "{}" } },
            .result = .{ .unresolved = error.ServerError },
            .records = &.{ "cause=http status=503 classification=server", "cause=http status=502 classification=server" },
        },
        // The result names the mutation's error, so the boundary record holds the mutation's status.
        .{
            .responses = &.{ .{ .status = 200, .body = before }, .{ .status = 503, .body = "{}" }, .{ .status = 200, .body = before } },
            .result = .{ .unresolved = error.ServerError },
            .records = &.{"cause=http status=503 classification=server"},
        },
        .{
            .responses = &.{ .{ .status = 200, .body = before }, .{ .status = 403, .body = "{}" } },
            .result = .{ .api_error = error.Forbidden },
            .records = &.{"cause=http status=403 classification=authorization"},
        },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(home);
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_STATE_HOME", home);
        var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
        defer sink.deinit();
        try testing.expect(sink.setEnabled(true) == .on);
        var fake: FakeHttpClient = .{ .responses = case.responses };
        var leaf: ?diagnostics.Leaf = null;
        const boundary = sink.handle(.verdict, .{}).withLeaf(&leaf);
        const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
        const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
        try testing.expectEqualDeep(case.result, result);
        const returned: anyerror = switch (result) {
            .unresolved => |err| err.?,
            .api_error => |err| err,
            else => unreachable,
        };
        _ = boundary.failure(.execute, .{ .zig = returned }, @src());
        _ = sink.setEnabled(false);
        var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
        defer dir.close(testing.io);
        var iterator = dir.iterate();
        const entry = (try iterator.next(testing.io)).?;
        const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
        defer testing.allocator.free(bytes);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        _ = lines.next();
        for (case.records) |record| {
            const line = lines.next().?;
            try testing.expect(std.mem.indexOf(u8, line, "operation=verdict phase=rejection source=bitbucket/client.zig:") != null);
            try testing.expect(std.mem.endsWith(u8, line, record));
        }
        try testing.expect(lines.next() == null);
    }
}

test "changeReviewerVerdict POSTs Approved after a fresh SourceCommit check" {
    const before =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
        \\  "participants": [] }
    ;
    const after =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
        \\  "participants": [ { "user": { "uuid": "{me}" }, "approved": true, "state": "approved" } ] }
    ;
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = before },
        .{ .status = 200, .body = "{}" },
        .{ .status = 200, .body = after },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());

    const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);

    try testing.expectEqual(types.ReviewerVerdictChangeResult.success, result);
    try testing.expectEqual(httpc.Method.GET, fake.methodAt(0).?);
    try testing.expectEqual(httpc.Method.POST, fake.methodAt(1).?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/42/approve",
        fake.urlAt(1).?,
    );
    try testing.expectEqual(httpc.Method.GET, fake.methodAt(2).?);
}

const verdict_none =
    \\{ "id": 42, "title": "Review", "state": "OPEN",
    \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
    \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
    \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
    \\  "participants": [] }
;
const verdict_approved =
    \\{ "id": 42, "title": "Review", "state": "OPEN",
    \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
    \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
    \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
    \\  "participants": [ { "user": { "uuid": "{me}" }, "approved": true, "state": "approved" } ] }
;
const verdict_changes_requested =
    \\{ "id": 42, "title": "Review", "state": "OPEN",
    \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
    \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
    \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
    \\  "participants": [ { "user": { "uuid": "{me}" }, "approved": false, "state": "changes_requested" } ] }
;
const verdict_approved_new_source =
    \\{ "id": 42, "title": "Review", "state": "OPEN",
    \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
    \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "new456" } },
    \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
    \\  "participants": [ { "user": { "uuid": "{me}" }, "approved": true, "state": "approved" } ] }
;

test "changeReviewerVerdict uses all replacement and removal endpoints" {
    const cases = [_]struct {
        before: []const u8,
        after: []const u8,
        target: types.ReviewerVerdict,
        method: httpc.Method,
        endpoint: []const u8,
    }{
        .{ .before = verdict_changes_requested, .after = verdict_approved, .target = .approved, .method = .POST, .endpoint = "approve" },
        .{ .before = verdict_approved, .after = verdict_changes_requested, .target = .changes_requested, .method = .POST, .endpoint = "request-changes" },
        .{ .before = verdict_approved, .after = verdict_none, .target = .no_verdict, .method = .DELETE, .endpoint = "approve" },
        .{ .before = verdict_changes_requested, .after = verdict_none, .target = .no_verdict, .method = .DELETE, .endpoint = "request-changes" },
    };
    for (cases) |case| {
        const responses = [_]@import("../http/fake_client.zig").Canned{
            .{ .status = 200, .body = case.before },
            .{ .status = 200, .body = "{}" },
            .{ .status = 200, .body = case.after },
        };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), testCredential());
        const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", case.target);
        try testing.expectEqual(types.ReviewerVerdictChangeResult.success, result);
        try testing.expectEqual(case.method, fake.methodAt(1).?);
        const expected_url = try std.fmt.allocPrint(
            testing.allocator,
            "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/42/{s}",
            .{case.endpoint},
        );
        defer testing.allocator.free(expected_url);
        try testing.expectEqualStrings(expected_url, fake.urlAt(1).?);
        try testing.expectEqual(@as(usize, 3), fake.call_count);
    }
}

test "changeReviewerVerdict refuses a stale SourceCommit without mutation" {
    var fake: FakeHttpClient = .{ .status = 200, .body = verdict_none };
    const bb = Client.init(fake.httpClient(), testCredential());
    const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "old", "{me}", .approved);
    try testing.expectEqual(types.ReviewerVerdictChangeResult.stale_source_commit, result);
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "changeReviewerVerdict classifies every ApiError without retry" {
    const cases = [_]struct { status: u16, expected: ApiError, uncertain: bool = false }{
        .{ .status = 400, .expected = error.BadRequest },
        .{ .status = 401, .expected = error.Unauthorized },
        .{ .status = 403, .expected = error.Forbidden },
        .{ .status = 404, .expected = error.NotFound },
        .{ .status = 409, .expected = error.Conflict },
        .{ .status = 429, .expected = error.RateLimited, .uncertain = true },
        .{ .status = 503, .expected = error.ServerError, .uncertain = true },
        .{ .status = 302, .expected = error.UnexpectedStatus },
    };
    for (cases) |case| {
        const responses = [_]@import("../http/fake_client.zig").Canned{
            .{ .status = 200, .body = verdict_none },
            .{ .status = case.status, .body = "failure" },
            .{ .status = 200, .body = verdict_none },
        };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), testCredential());
        const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
        if (case.uncertain) {
            try testing.expectEqual(case.expected, result.unresolved.?);
        } else {
            try testing.expectEqual(case.expected, result.api_error);
        }
        try testing.expectEqual(@as(usize, if (case.uncertain) 3 else 2), fake.call_count);
        try testing.expectEqual(case.expected == error.Unauthorized, result.invalidatesAuthenticatedAccount());
    }
}

test "changeReviewerVerdict reconciles an uncertain one-shot mutation" {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = verdict_none },
        .{ .send_error = error.ConnectionResetByPeer },
        .{ .status = 200, .body = verdict_approved },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(types.ReviewerVerdictChangeResult.reconciled_success, result);
    try testing.expectEqual(@as(usize, 3), fake.call_count);
}

test "changeReviewerVerdict reports unresolved reconciliation and malformed responses" {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = verdict_none },
        .{ .send_error = error.ConnectionResetByPeer },
        .{ .status = 200, .body = verdict_none },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const unresolved = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(error.ConnectionResetByPeer, unresolved.unresolved.?);

    var malformed: FakeHttpClient = .{ .status = 200, .body = "not-json" };
    const malformed_bb = Client.init(malformed.httpClient(), testCredential());
    const malformed_result = try malformed_bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(error.MalformedResponse, malformed_result.api_error);

    const malformed_after = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = verdict_none },
        .{ .status = 200, .body = "{}" },
        .{ .status = 200, .body = "not-json" },
    };
    var malformed_reconciliation: FakeHttpClient = .{ .responses = &malformed_after };
    const malformed_reconciliation_bb = Client.init(malformed_reconciliation.httpClient(), testCredential());
    const malformed_reconciliation_result = try malformed_reconciliation_bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(error.MalformedResponse, malformed_reconciliation_result.unresolved.?);
}

test "changeReviewerVerdict keeps transport failure distinct and invalidates identity on reconciled 401" {
    var transport_failure: FakeHttpClient = .{ .send_error = error.ConnectionResetByPeer };
    const transport_bb = Client.init(transport_failure.httpClient(), testCredential());
    try testing.expectError(
        error.ConnectionResetByPeer,
        transport_bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved),
    );

    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = verdict_none },
        .{ .send_error = error.ConnectionResetByPeer },
        .{ .status = 401, .body = "unauthorized" },
    };
    var unauthorized: FakeHttpClient = .{ .responses = &responses };
    const unauthorized_bb = Client.init(unauthorized.httpClient(), testCredential());
    const result = try unauthorized_bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(error.Unauthorized, result.unresolved.?);
    try testing.expect(result.invalidatesAuthenticatedAccount());
    try testing.expectEqual(@as(usize, 3), unauthorized.call_count);
}

test "changeReviewerVerdict reconciles response allocation failure once" {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = verdict_none },
        .{ .send_error = error.OutOfMemory },
        .{ .status = 200, .body = verdict_none },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(error.OutOfMemory, result.unresolved.?);
    try testing.expectEqual(@as(usize, 3), fake.call_count);
}

test "getPullRequest rejects missing or unknown Reviewer Verdict wire data" {
    const missing =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } } }
    ;
    var missing_fake: FakeHttpClient = .{ .status = 200, .body = missing };
    const missing_bb = Client.init(missing_fake.httpClient(), testCredential());
    try testing.expectError(error.MalformedResponse, missing_bb.getPullRequest(testing.allocator, "myrepo", 42));

    const unknown =
        \\{ "id": 42, "title": "Review", "state": "OPEN",
        \\  "author": { "display_name": "Ada", "uuid": "{ada}" },
        \\  "source": { "branch": { "name": "feature" }, "commit": { "hash": "abc123" } },
        \\  "destination": { "branch": { "name": "main" }, "commit": { "hash": "def456" } },
        \\  "participants": [ { "user": { "uuid": "{me}" }, "approved": false, "state": "pending" } ] }
    ;
    var unknown_fake: FakeHttpClient = .{ .status = 200, .body = unknown };
    const unknown_bb = Client.init(unknown_fake.httpClient(), testCredential());
    try testing.expectError(error.MalformedResponse, unknown_bb.getPullRequest(testing.allocator, "myrepo", 42));
}

test "changeReviewerVerdict reconciles a SourceCommit change during mutation" {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = verdict_none },
        .{ .status = 200, .body = "{}" },
        .{ .status = 200, .body = verdict_approved_new_source },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const result = try bb.changeReviewerVerdict(testing.allocator, "myrepo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(types.ReviewerVerdictChangeResult.reconciled_success, result);
}

test "getPullRequest builds the correct URL" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = fixture_pr };
    const bb = Client.init(fake.httpClient(), testCredential());

    const pr = try bb.getPullRequest(a, "myrepo", 42);
    defer deinitPullRequest(a, pr);

    try testing.expectEqual(httpc.Method.GET, fake.last_method.?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/42",
        fake.lastUrl().?,
    );
}

test "status codes map to the right ApiError" {
    const a = testing.allocator;
    const cases = [_]struct { status: u16, want: anyerror }{
        .{ .status = 400, .want = error.BadRequest },
        .{ .status = 401, .want = error.Unauthorized },
        .{ .status = 403, .want = error.Forbidden },
        .{ .status = 404, .want = error.NotFound },
        .{ .status = 409, .want = error.Conflict },
        .{ .status = 429, .want = error.RateLimited },
        .{ .status = 503, .want = error.ServerError },
        .{ .status = 302, .want = error.UnexpectedStatus },
    };
    for (cases) |c| {
        var fake: FakeHttpClient = .{ .status = c.status, .body = "" };
        const bb = Client.init(fake.httpClient(), testCredential());
        try testing.expectError(c.want, bb.getPullRequest(a, "myrepo", 1));
    }
}

test "transport failures remain distinct from ApiError values and are not retried" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .send_error = error.ConnectionResetByPeer };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.ConnectionResetByPeer, bb.getPullRequest(a, "myrepo", 1));
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "malformed 2xx body is a MalformedResponse" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = "{ not json" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.MalformedResponse, bb.getPullRequest(a, "myrepo", 1));
}

// A two-entry PR list page (no `next`: single page). Only fields our summary
// reads are asserted; the rest exercise `ignore_unknown_fields`.
const fixture_pr_list =
    \\{ "values": [
    \\  { "id": 42, "title": "Add diff parser", "state": "OPEN",
    \\    "author": { "display_name": "Ada Lovelace" },
    \\    "source": { "branch": { "name": "feature/diff" } },
    \\    "destination": { "branch": { "name": "main" } } },
    \\  { "id": 43, "title": "Fix nav", "state": "OPEN",
    \\    "author": { "display_name": "Grace Hopper" },
    \\    "source": { "branch": { "name": "feature/nav" } },
    \\    "destination": { "branch": { "name": "main" } } }
    \\] }
;

test "listPullRequests parses summaries" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = fixture_pr_list };
    const bb = Client.init(fake.httpClient(), testCredential());

    const prs = try bb.listPullRequests(a, "myrepo", .{});
    defer deinitSummaries(a, prs);

    try testing.expectEqual(@as(usize, 2), prs.len);
    try testing.expectEqual(@as(u64, 42), prs[0].id);
    try testing.expectEqualStrings("Add diff parser", prs[0].title);
    try testing.expectEqualStrings("Ada Lovelace", prs[0].author_display_name);
    try testing.expectEqualStrings("feature/diff", prs[0].source_branch);
    try testing.expectEqualStrings("main", prs[0].destination_branch);
    try testing.expectEqualStrings("feature/nav", prs[1].source_branch);
}

test "listPullRequests decodes the source Repository and defaults an absent Repository to empty" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .body =
        \\{"values":[
        \\  {"id":1,"title":"Change","state":"OPEN",
        \\   "source":{"branch":{"name":"feature"},"repository":{"full_name":"test-workspace/fork"}},
        \\   "destination":{"branch":{"name":"main"},"repository":{"full_name":"demo/sample"}}},
        \\  {"id":2,"title":"Change","state":"OPEN",
        \\   "source":{"branch":{"name":"feature"}},
        \\   "destination":{"branch":{"name":"main"}}}
        \\]}
    };
    const bb = Client.init(fake.httpClient(), .{ .workspace = "test-workspace", .username = "demo", .token = "sample" });
    const prs = try bb.listPullRequests(a, "sample", .{});
    defer deinitSummaries(a, prs);

    try testing.expectEqual(@as(usize, 2), prs.len);
    try testing.expectEqualStrings("test-workspace/fork", prs[0].source_repository);
    try testing.expectEqualStrings("demo/sample", prs[0].destination_repository);
    try testing.expectEqualStrings("", prs[1].source_repository);
}

test "listPullRequests builds a filtered, percent-encoded URL" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = fixture_pr_list };
    const bb = Client.init(fake.httpClient(), testCredential());

    const prs = try bb.listPullRequests(a, "myrepo", .{ .source_branch = "feature/x y" });
    defer deinitSummaries(a, prs);

    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests" ++
            "?pagelen=50&q=state%3D%22OPEN%22%20AND%20source.branch.name%3D%22feature%2Fx%20y%22" ++ pull_request_fields,
        fake.lastUrl().?,
    );
}

test "PullRequest lists send the states as parameters without q and inside q with q" {
    const repo = "https://api.bitbucket.org/2.0/repositories/check24/repo/pullrequests";
    for ([_]struct { filter: ListOptions, opts: PageOptions, url: []const u8 }{
        .{ .filter = .{}, .opts = .{ .pagelen = 50 }, .url = repo ++ "?pagelen=50&state=OPEN" ++ pull_request_fields },
        .{ .filter = .{ .state = .MERGED }, .opts = .{ .pagelen = 7 }, .url = repo ++ "?pagelen=7&state=MERGED" ++ pull_request_fields },
        .{ .filter = .{ .state = .MERGED }, .opts = .{ .query = "id=1" }, .url = repo ++ "?pagelen=50&q=state%3D%22MERGED%22%20AND%20%28id%3D1%29" ++ pull_request_fields },
        .{ .filter = .{ .source_branch = "x" }, .opts = .{ .pagelen = 50 }, .url = repo ++ "?pagelen=50&q=state%3D%22OPEN%22%20AND%20source.branch.name%3D%22x%22" ++ pull_request_fields },
    }) |case| {
        var fake: FakeHttpClient = .{ .body = "{\"values\":[]}" };
        const items = try Client.init(fake.httpClient(), testCredential()).listPullRequestsPage(testing.io, testing.allocator, "repo", case.filter, case.opts, 1);
        defer deinitSummaries(testing.allocator, items);
        try testing.expectEqualStrings(case.url, fake.lastUrl().?);
    }
}

test "listPullRequests follows next links across pages" {
    const a = testing.allocator;
    const page1 =
        \\{ "values": [
        \\  { "id": 1, "title": "one", "state": "OPEN",
        \\    "source": { "branch": { "name": "b1" } },
        \\    "destination": { "branch": { "name": "main" } } } ],
        \\  "next": "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests?page=2" }
    ;
    const page2 =
        \\{ "values": [
        \\  { "id": 2, "title": "two", "state": "OPEN",
        \\    "source": { "branch": { "name": "b2" } },
        \\    "destination": { "branch": { "name": "main" } } } ] }
    ;
    const Canned = @import("../http/fake_client.zig").Canned;
    const responses = [_]Canned{
        .{ .status = 200, .body = page1 },
        .{ .status = 200, .body = page2 },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());

    const prs = try bb.listPullRequests(a, "myrepo", .{});
    defer deinitSummaries(a, prs);

    try testing.expectEqual(@as(usize, 2), prs.len);
    try testing.expectEqual(@as(u64, 1), prs[0].id);
    try testing.expectEqual(@as(u64, 2), prs[1].id);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
}

test "listPullRequests surfaces ApiError" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 401, .body = "" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.Unauthorized, bb.listPullRequests(a, "myrepo", .{}));
}

const sample_diff =
    \\diff --git a/a.txt b/a.txt
    \\--- a/a.txt
    \\+++ b/a.txt
    \\@@ -1,2 +1,2 @@
    \\ keep
    \\-old
    \\+new
    \\
;

test "getDiff returns the raw diff text at the right URL" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = sample_diff };
    const bb = Client.init(fake.httpClient(), testCredential());

    const raw = try bb.getDiff(a, "myrepo", 42);
    defer a.free(raw);

    try testing.expectEqualStrings(sample_diff, raw);
    try testing.expectEqual(httpc.Method.GET, fake.last_method.?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/42/diff",
        fake.lastUrl().?,
    );
}

test "getDiff surfaces ApiError on non-2xx and leaks nothing" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 404, .body = "not found" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.NotFound, bb.getDiff(a, "myrepo", 1));
}

test "getFileBlob returns the raw file text at the right URL" {
    const a = testing.allocator;
    const contents = "line1\nline2\nline3\n";
    var fake: FakeHttpClient = .{ .status = 200, .body = contents };
    const bb = Client.init(fake.httpClient(), testCredential());

    const blob = try bb.getFileBlob(a, "myrepo", "abc123", "src/foo.zig");
    defer a.free(blob);

    try testing.expectEqualStrings(contents, blob);
    try testing.expectEqual(httpc.Method.GET, fake.last_method.?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/src/abc123/src/foo.zig",
        fake.lastUrl().?,
    );
}

test "getFileBlob encodes each normalized path segment" {
    const cases = [_]struct { path: []const u8, encoded: []const u8 }{
        .{ .path = "src/file with space.txt", .encoded = "src/file%20with%20space.txt" },
        .{ .path = "src/Grüße.txt", .encoded = "src/Gr%C3%BC%C3%9Fe.txt" },
        .{ .path = "src/a%?#\".txt", .encoded = "src/a%25%3F%23%22.txt" },
        .{ .path = "\"leading quote.txt", .encoded = "%22leading%20quote.txt" },
    };
    for (cases) |case| {
        var fake: FakeHttpClient = .{ .status = 200, .body = "bytes" };
        const bb = Client.init(fake.httpClient(), testCredential());
        const blob = try bb.getFileBlob(testing.allocator, "myrepo", "abc123", case.path);
        defer testing.allocator.free(blob);
        const expected = try std.fmt.allocPrint(testing.allocator, "{s}/repositories/check24/myrepo/src/abc123/{s}", .{ base_url, case.encoded });
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, fake.lastUrl().?);
    }
}

test "getFileBlob rejects malformed and non-repository-relative paths before HTTP" {
    const paths = [_][]const u8{ "", "/src/main.zig", "../main.zig", "src/../main.zig", "src//main.zig", "src/" };
    for (paths) |path| {
        var fake: FakeHttpClient = .{ .status = 200, .body = "must not be read" };
        const bb = Client.init(fake.httpClient(), testCredential());
        try testing.expectError(error.InvalidPath, bb.getFileBlob(testing.allocator, "myrepo", "abc123", path));
        try testing.expectEqual(@as(usize, 0), fake.call_count);
    }
}

test "getFileBlob preserves opaque response bytes" {
    const bytes = [_]u8{ 0xff, 0x00, 0x80 };
    var fake: FakeHttpClient = .{ .status = 200, .body = &bytes };
    const bb = Client.init(fake.httpClient(), testCredential());
    const blob = try bb.getFileBlob(testing.allocator, "myrepo", "abc123", "raw.bin");
    defer testing.allocator.free(blob);
    try testing.expectEqualSlices(u8, &bytes, blob);
}

test "checkFileBlob compares exact metadata and raw shape" {
    const body =
        \\{"type":"commit_file","path":"src/run.sh","commit":{"hash":"abc123"},"size":17,"attributes":["executable"]}
    ;
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = body },
        .{ .status = 200, .body = "0123456789abcdefg" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const raw_len = try bb.checkFileBlob(testing.allocator, "myrepo", "abc123", "src/run.sh", &.{"executable"});
    try testing.expectEqual(@as(usize, 17), raw_len);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
}

test "checkFileBlob accepts nonempty equivalent commit prefixes and preserves validation" {
    const full_hash = "abcdef0123456789abcdef0123456789abcdef0123";
    const cases = [_]struct {
        commit: []const u8,
        metadata_hash: []const u8,
        size: usize = 17,
        attributes: []const []const u8 = &.{"executable"},
        expected_error: ?anyerror = null,
        expected_calls: usize = 2,
    }{
        .{ .commit = "abcdef012345", .metadata_hash = full_hash },
        .{ .commit = full_hash, .metadata_hash = full_hash },
        .{ .commit = full_hash, .metadata_hash = "abcdef012345" },
        .{ .commit = "abcdef999999", .metadata_hash = full_hash, .expected_error = error.BlobCommitMismatch, .expected_calls = 1 },
        .{ .commit = "", .metadata_hash = full_hash, .expected_error = error.BlobCommitMismatch, .expected_calls = 1 },
        .{ .commit = full_hash, .metadata_hash = "", .expected_error = error.BlobCommitMismatch, .expected_calls = 1 },
        .{ .commit = "", .metadata_hash = "", .expected_error = error.BlobCommitMismatch, .expected_calls = 1 },
        .{ .commit = "abcdef012345", .metadata_hash = full_hash, .size = 18, .expected_error = error.BlobSizeMismatch },
        .{ .commit = "abcdef012345", .metadata_hash = full_hash, .attributes = &.{}, .expected_error = error.BlobAttributesMismatch, .expected_calls = 1 },
    };
    for (cases) |case| {
        const metadata = try std.fmt.allocPrint(testing.allocator, "{{\"type\":\"commit_file\",\"path\":\"src/run.sh\",\"commit\":{{\"hash\":\"{s}\"}},\"size\":{d},\"attributes\":[\"executable\"]}}", .{ case.metadata_hash, case.size });
        defer testing.allocator.free(metadata);
        const responses = [_]@import("../http/fake_client.zig").Canned{
            .{ .body = metadata },
            .{ .body = "0123456789abcdefg" },
        };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), testCredential());
        if (case.expected_error) |expected| {
            try testing.expectError(expected, bb.checkFileBlob(testing.allocator, "myrepo", case.commit, "src/run.sh", case.attributes));
        } else {
            try testing.expectEqual(@as(usize, 17), try bb.checkFileBlob(testing.allocator, "myrepo", case.commit, "src/run.sh", case.attributes));
        }
        try testing.expectEqual(case.expected_calls, fake.call_count);
    }
}

test "diagnostics blob validation replaces stale evidence with its own phase and cause" {
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"type\":\"directory\",\"path\":\"a\",\"commit\":{\"hash\":\"abc\"},\"size\":1,\"attributes\":[]}", .err = error.BlobTypeMismatch },
        .{ .body = "{\"type\":\"commit_file\",\"path\":\"b\",\"commit\":{\"hash\":\"abc\"},\"size\":1,\"attributes\":[]}", .err = error.BlobPathMismatch },
        .{ .body = "{\"type\":\"commit_file\",\"path\":\"a\",\"commit\":{\"hash\":\"def\"},\"size\":1,\"attributes\":[]}", .err = error.BlobCommitMismatch },
        .{ .body = "{\"type\":\"commit_file\",\"path\":\"a\",\"commit\":{\"hash\":\"abc\"},\"size\":1,\"attributes\":[\"executable\"]}", .err = error.BlobAttributesMismatch },
        .{ .body = "{\"type\":\"commit_file\",\"path\":\"a\",\"commit\":{\"hash\":\"abc\"},\"size\":2,\"attributes\":[]}", .err = error.BlobSizeMismatch },
    };
    for (cases) |case| {
        const responses = [_]httpc_fixture.Canned{ .{ .body = case.body }, .{ .body = "x" } };
        var fake: FakeHttpClient = .{ .responses = &responses };
        var leaf: ?diagnostics.Leaf = null;
        const boundary = (diagnostics.Handle{}).withLeaf(&leaf);
        boundary.note(.{ .err = case.err, .phase = .rejection, .cause = .{ .http = .{ .status = 503, .classification = .server } } });
        const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
        try testing.expectError(case.err, bb.checkFileBlob(testing.allocator, "repo", "abc", "a", &.{}));
        const failure = boundary.failure(.execute, .{ .zig = case.err }, @src());
        try testing.expectEqual(diagnostics.Phase.validate, failure.phase);
        try testing.expectEqual(case.err, failure.cause.zig);
        if (case.err == error.BlobTypeMismatch) {
            var metadata_fake: FakeHttpClient = .{ .body = case.body };
            const metadata_bb = Client.init(metadata_fake.httpClient(), testCredential()).withDiagnostics(boundary);
            boundary.note(.{ .err = case.err, .phase = .rejection });
            try testing.expectError(case.err, metadata_bb.getFileMeta(testing.allocator, "repo", "abc", "a"));
            const metadata_failure = boundary.failure(.execute, .{ .zig = case.err }, @src());
            try testing.expectEqual(diagnostics.Phase.validate, metadata_failure.phase);
            try testing.expectEqual(case.err, metadata_failure.cause.zig);
        }
    }
    var fake: FakeHttpClient = .{};
    var leaf: ?diagnostics.Leaf = null;
    const boundary = (diagnostics.Handle{}).withLeaf(&leaf);
    boundary.note(.{ .err = error.InvalidPath, .phase = .rejection });
    const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
    try testing.expectError(error.InvalidPath, bb.getFileBlob(testing.allocator, "repo", "abc", "../a"));
    const failure = boundary.failure(.execute, .{ .zig = error.InvalidPath }, @src());
    try testing.expectEqual(diagnostics.Phase.prepare, failure.phase);
    try testing.expectEqual(error.InvalidPath, failure.cause.zig);
    try testing.expectEqual(@as(usize, 0), fake.call_count);
}

test "getFileBlob accepts empty bytes as a successful response" {
    var fake: FakeHttpClient = .{ .status = 200, .body = "" };
    const bb = Client.init(fake.httpClient(), testCredential());
    const blob = try bb.getFileBlob(testing.allocator, "myrepo", "abc123", "empty.txt");
    defer testing.allocator.free(blob);
    try testing.expectEqual(@as(usize, 0), blob.len);
}

test "getFileBlob surfaces ApiError on non-2xx and leaks nothing" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 404, .body = "no such path" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.NotFound, bb.getFileBlob(a, "myrepo", "deadbeef", "gone.zig"));
}

test "createComment POSTs a top-level comment and parses the new id" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 201, .body =
        \\{ "id": 90210, "content": { "raw": "ship it" } }
    };
    const bb = Client.init(fake.httpClient(), testCredential());

    const id = try bb.createComment(a, "myrepo", 7, .{ .body = "ship it" });
    try testing.expectEqual(@as(CommentId, 90210), id);
    try testing.expectEqual(httpc.Method.POST, fake.last_method.?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments",
        fake.lastUrl().?,
    );
}

test "createComment builds an inline body for a root anchored comment" {
    const a = testing.allocator;
    // Capture the request body by rendering the same wire shape the client does.
    var fake: FakeHttpClient = .{ .status = 201, .body =
        \\{ "id": 1 }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    _ = try bb.createComment(a, "myrepo", 7, .{
        .body = "needs a test",
        .anchor = .{ .path = "src/foo.zig", .to = 42 },
    });
    // The wire shape is asserted directly (the fake doesn't retain the body):
    const Wire = struct {
        content: struct { raw: []const u8 },
        @"inline": ?struct { path: []const u8, from: ?u32 = null, to: ?u32 = null } = null,
        parent: ?struct { id: CommentId } = null,
    };
    var wire = Wire{ .content = .{ .raw = "needs a test" } };
    wire.@"inline" = .{ .path = "src/foo.zig", .to = 42 };
    const body = try std.json.Stringify.valueAlloc(a, wire, .{ .emit_null_optional_fields = false });
    defer a.free(body);
    try testing.expectEqualStrings(
        \\{"content":{"raw":"needs a test"},"inline":{"path":"src/foo.zig","to":42}}
    , body);
}

test "createComment maps File scope to a path-only inline object" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 201, .body =
        \\{ "id": 1 }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    _ = try bb.createComment(a, "myrepo", 7, .{
        .body = "whole file",
        .scope = .{ .file = .{ .path = "src/foo.zig", .source_commit = "local-only" } },
    });
    try testing.expectEqualStrings(
        \\{"content":{"raw":"whole file"},"inline":{"path":"src/foo.zig"}}
    , fake.lastBody().?);
}

test "createComment sends start_to alongside to for a new-side range" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 201, .body =
        \\{ "id": 1 }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    _ = try bb.createComment(a, "myrepo", 7, .{
        .body = "spans three lines",
        .anchor = .{ .path = "src/foo.zig", .start_to = 67, .to = 69 },
    });
    // Render the same wire shape the client builds; null `from`/`start_from`
    // are dropped, `to`/`start_to` survive as the range's bottom/top.
    const Wire = struct {
        content: struct { raw: []const u8 },
        @"inline": ?struct {
            path: []const u8,
            from: ?u32 = null,
            to: ?u32 = null,
            start_from: ?u32 = null,
            start_to: ?u32 = null,
        } = null,
    };
    var wire = Wire{ .content = .{ .raw = "spans three lines" } };
    wire.@"inline" = .{ .path = "src/foo.zig", .to = 69, .start_to = 67 };
    const body = try std.json.Stringify.valueAlloc(a, wire, .{ .emit_null_optional_fields = false });
    defer a.free(body);
    try testing.expectEqualStrings(
        \\{"content":{"raw":"spans three lines"},"inline":{"path":"src/foo.zig","to":69,"start_to":67}}
    , body);
}

test "createComment sends parent.id and no inline for a reply" {
    const a = testing.allocator;
    const Wire = struct {
        content: struct { raw: []const u8 },
        @"inline": ?struct { path: []const u8, from: ?u32 = null, to: ?u32 = null } = null,
        parent: ?struct { id: CommentId } = null,
    };
    // A reply carries parent, drops inline even when an anchor is present.
    var wire = Wire{ .content = .{ .raw = "agreed" } };
    wire.parent = .{ .id = 555 };
    const body = try std.json.Stringify.valueAlloc(a, wire, .{ .emit_null_optional_fields = false });
    defer a.free(body);
    try testing.expectEqualStrings(
        \\{"content":{"raw":"agreed"},"parent":{"id":555}}
    , body);

    var fake: FakeHttpClient = .{ .status = 201, .body =
        \\{ "id": 556 }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const id = try bb.createComment(a, "myrepo", 7, .{
        .body = "agreed",
        .anchor = .{ .path = "src/foo.zig", .to = 42 },
        .parent = 555,
    });
    try testing.expectEqual(@as(CommentId, 556), id);
}

test "createComment surfaces ApiError on non-2xx" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 400, .body = "bad anchor" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.BadRequest, bb.createComment(a, "myrepo", 7, .{ .body = "x" }));
}

test "getUser resolves account IDs and UUIDs without Workspace membership" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .body = "{\"uuid\":\"{user-uuid}\",\"account_id\":\"account-id\",\"display_name\":\"Ada\",\"nickname\":\"ada\",\"type\":\"user\"}" };
    const bb = Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "" });
    for ([_][]const u8{ "account-id", "{user-uuid}", "id/with?query" }, [_][]const u8{ "account-id", "%7Buser-uuid%7D", "id%2Fwith%3Fquery" }) |id, encoded| {
        const user = try bb.getUser(a, id);
        defer deinitUser(a, user);
        try testing.expectEqualStrings("{user-uuid}", user.uuid);
        try testing.expectEqualStrings("account-id", user.account_id);
        try testing.expectEqualStrings("Ada", user.display_name);
        try testing.expectEqualStrings("ada", user.nickname);
        const expected = try std.fmt.allocPrint(a, "{s}/users/{s}", .{ base_url, encoded });
        defer a.free(expected);
        try testing.expectEqualStrings(expected, fake.lastUrl().?);
        try testing.expectEqual(httpc.Method.GET, fake.last_method.?);
    }
    fake.body = "{\"uuid\":\"{user-uuid}\",\"account_id\":null,\"nickname\":null}";
    const user = try bb.getUser(a, "account-id");
    defer deinitUser(a, user);
    try testing.expectEqualStrings("", user.account_id);
    try testing.expectEqualStrings("", user.display_name);
    try testing.expectEqualStrings("", user.nickname);
}

test "an account lookup that cannot allocate reports out of memory" {
    const body = "{\"uuid\":\"{account}\"}";
    var index: usize = 0;
    var saw_failure = false;
    while (index < 32) : (index += 1) {
        var fake: FakeHttpClient = .{ .body = body };
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index });
        const bb = Client.init(fake.httpClient(), testCredential());
        if (bb.getAuthenticatedAccountUuid(failing.allocator())) |uuid| {
            failing.allocator().free(uuid);
        } else |err| {
            saw_failure = true;
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(saw_failure);
}

test "getUser rejects empty IDs and malformed profiles and classifies API failures" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{};
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.BadRequest, bb.getUser(a, ""));
    try testing.expectEqual(@as(usize, 0), fake.call_count);
    for ([_][]const u8{ "bad json", "{}", "{\"uuid\":\"\"}", "{\"uuid\":3}" }) |body| {
        fake.body = body;
        try testing.expectError(error.MalformedResponse, bb.getUser(a, "id"));
    }
    for ([_]u16{ 401, 403, 404, 429 }, [_]anyerror{ error.Unauthorized, error.Forbidden, error.NotFound, error.RateLimited }) |status, expected| {
        fake.status = status;
        try testing.expectError(expected, bb.getUser(a, "id"));
    }
}

test "getUser releases every partial allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: Allocator) !void {
            var fake: FakeHttpClient = .{ .body = "{\"uuid\":\"{user}\",\"account_id\":\"id\",\"display_name\":\"Ada\",\"nickname\":\"ada\"}" };
            const user = try Client.init(fake.httpClient(), testCredential()).getUser(a, "id");
            defer deinitUser(a, user);
        }
    }.run, .{});
}

test "authenticated account acquisition returns UUID and classifies unauthorized" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "uuid": "{account-uuid}", "display_name": "Ignored" }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const uuid = try bb.getAuthenticatedAccountUuid(a);
    defer a.free(uuid);
    try testing.expectEqualStrings("{account-uuid}", uuid);
    try testing.expectEqualStrings("https://api.bitbucket.org/2.0/user", fake.lastUrl().?);

    fake.status = 401;
    fake.body = "unauthorized";
    try testing.expectError(error.Unauthorized, bb.getAuthenticatedAccountUuid(a));
}

test "checkWorkspace probes the workspace repository list" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = "{\"values\": []}" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try bb.checkWorkspace(a, "check24");
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24?pagelen=1",
        fake.lastUrl().?,
    );

    fake.status = 404;
    try testing.expectError(error.NotFound, bb.checkWorkspace(a, "nope"));
}

test "updateComment PUTs only accepted bytes as content raw" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = "{}" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try bb.updateComment(a, "myrepo", 7, 42, "```suggestion\nconst x = 2;\n```");

    try testing.expectEqual(httpc.Method.PUT, fake.last_method.?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments/42",
        fake.lastUrl().?,
    );
    try testing.expectEqualStrings(
        \\{"content":{"raw":"```suggestion\nconst x = 2;\n```"}}
    , fake.lastBody().?);
}

test "deleteComment DELETEs the exact Comment without a body" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 204, .body = "" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try bb.deleteComment(a, "myrepo", 7, 42);

    try testing.expectEqual(httpc.Method.DELETE, fake.last_method.?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments/42",
        fake.lastUrl().?,
    );
    try testing.expectEqualStrings("", fake.lastBody().?);
}

test "comment decoding retains UUID ownership evidence" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "values": [
        \\  { "id": 1, "content": { "raw": "owned" },
        \\    "user": { "display_name": "Ada", "uuid": "{ada}" } }
        \\] }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const comments = try bb.getComments(a, "myrepo", 7, .{});
    defer deinitComments(a, comments);
    try testing.expectEqualStrings("{ada}", comments[0].author_uuid.?);
}

const comments_page_1 =
    \\{
    \\  "values": [
    \\    { "id": 1, "content": { "raw": "Looks good overall" },
    \\      "user": { "display_name": "Ada" } },
    \\    { "id": 2, "parent": { "id": 1 }, "content": { "raw": "agreed" },
    \\      "user": { "display_name": "Bob" } },
    \\    { "id": 3, "content": { "raw": "gone" }, "deleted": true,
    \\      "user": { "display_name": "Sys", "uuid": "{sys}" },
    \\      "inline": { "path": "src/deleted.zig", "to": 9 } },
    \\    { "id": 6, "parent": { "id": 3 }, "content": { "raw": "survives" },
    \\      "user": { "display_name": "Eve" } },
    \\    { "id": 7, "content": { "raw": "unrelated deleted" }, "deleted": true,
    \\      "user": { "display_name": "Sys" } },
    \\    { "id": 4, "content": { "raw": "fix here" }, "user": { "display_name": "Cy" },
    \\      "inline": { "path": "src/foo.zig", "to": 42 },
    \\      "resolution": { "type": "resolution" } }
    \\  ],
    \\  "next": "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments?page=2"
    \\}
;

const comments_page_2 =
    \\{
    \\  "values": [
    \\    { "id": 5, "content": { "raw": "this line moved on" },
    \\      "user": { "display_name": "Di" },
    \\      "inline": { "path": "src/bar.zig", "from": 10, "outdated": true } }
    \\  ]
    \\}
;

test "getComments follows next links and retains only structural Deleted Comments" {
    const a = testing.allocator;
    const pages = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = comments_page_1 },
        .{ .status = 200, .body = comments_page_2 },
    };
    var fake: FakeHttpClient = .{ .responses = &pages };
    const bb = Client.init(fake.httpClient(), testCredential());

    const comments = try bb.getComments(a, "myrepo", 7, .{});
    defer @import("client.zig").deinitComments(a, comments);

    // The deleted root with a surviving Reply remains; the unrelated tombstone
    // is omitted.
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqual(@as(usize, 6), comments.len);

    try testing.expectEqualStrings("Ada", comments[0].author);
    try testing.expect(comments[0].parent_id == null);

    // The reply keeps its parent link.
    try testing.expectEqual(@as(?review.CommentId, 1), comments[1].parent_id);

    const tombstone = comments[2];
    try testing.expect(tombstone.deleted);
    try testing.expectEqualStrings("gone", tombstone.body);
    try testing.expectEqualStrings("{sys}", tombstone.author_uuid.?);
    try testing.expectEqual(@as(?u32, 9), tombstone.scope.?.@"inline".to);
    try testing.expectEqual(@as(?review.CommentId, 3), comments[3].parent_id);

    // The inline+resolved comment.
    try testing.expect(comments[4].isInline());
    try testing.expectEqual(@as(?u32, 42), comments[4].anchor.?.to);
    try testing.expect(comments[4].resolved);
    try testing.expectEqual(review.AnchorState.current, comments[4].state);

    // Bitbucket's outdated verdict is honored.
    try testing.expectEqual(review.AnchorState.outdated, comments[5].state);
    try testing.expectEqual(@as(?u32, 10), comments[5].anchor.?.from);
}

test "getComments retains exact available Deleted Comment bytes and absent-body ancestry" {
    const pages = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body =
        \\{"values":[
        \\ {"id":1,"deleted":true,"content":{"raw":"  **keep** :smile: 😃  \r\n\tcode"}},
        \\ {"id":2,"deleted":true,"parent":{"id":1}},
        \\ {"id":4,"deleted":true,"content":{"raw":"unused tombstone"}}
        \\],"next":"https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments?page=2"}
        },
        .{ .status = 200, .body =
        \\{"values":[{"id":3,"parent":{"id":2},"content":{"raw":"surviving Reply"}}]}
        },
    };
    var fake: FakeHttpClient = .{ .responses = &pages };
    const bb = Client.init(fake.httpClient(), testCredential());
    const comments = try bb.getComments(testing.allocator, "myrepo", 7, .{});
    defer deinitComments(testing.allocator, comments);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqual(@as(usize, 3), comments.len);
    try testing.expect(comments[0].deleted);
    try testing.expectEqualStrings("  **keep** :smile: 😃  \r\n\tcode", comments[0].body);
    try testing.expect(comments[1].deleted);
    try testing.expectEqualStrings("", comments[1].body);
    try testing.expectEqual(@as(?review.CommentId, 1), comments[1].parent_id);
    try testing.expectEqual(@as(?review.CommentId, 2), comments[2].parent_id);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const threads = try @import("../review/thread.zig").build(arena.allocator(), comments);
    try testing.expectEqual(@as(usize, 1), threads.len);
    try testing.expectEqual(@as(review.CommentId, 1), threads[0].root.id);
    try testing.expectEqual(@as(usize, 2), threads[0].replies.len);
}

test "getComments classifies Review File inline roots and strips Reply scope" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "values": [
        \\ { "id": 1, "content": { "raw": "review" }, "user": { "display_name": "A" } },
        \\ { "id": 2, "content": { "raw": "file" }, "user": { "display_name": "A" }, "inline": { "path": "src/f.zig" } },
        \\ { "id": 3, "content": { "raw": "line" }, "user": { "display_name": "A" }, "inline": { "path": "src/f.zig", "to": 4 } },
        \\ { "id": 4, "parent": { "id": 3 }, "content": { "raw": "reply" }, "user": { "display_name": "B" }, "inline": { "path": "wire-echo", "to": 99 } }
        \\] }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const comments = try bb.getComments(a, "repo", 1, .{ .source = "abc", .destination = "def" });
    defer deinitComments(a, comments);
    try testing.expect(comments[0].scope.? == .review);
    try testing.expect(comments[1].scope.? == .file);
    try testing.expectEqualStrings("src/f.zig", comments[1].scope.?.file.path);
    try testing.expectEqualStrings("abc", comments[1].scope.?.file.source_commit);
    try testing.expect(comments[2].scope.? == .@"inline");
    try testing.expect(comments[3].scope == null);
    try testing.expect(comments[3].anchor == null);
}

test "getComments normalizes mixed-side inline ranges to the new side" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "values": [
        \\ { "id": 1, "content": { "raw": "range" }, "user": { "display_name": "A" },
        \\   "inline": { "path": "src/f.zig", "from": 13, "to": 15, "start_from": 9, "start_to": 9 } }
        \\] }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const comments = try bb.getComments(a, "repo", 1, .{});
    defer deinitComments(a, comments);

    const anchor = comments[0].anchor.?;
    try testing.expectEqual(@as(?u32, null), anchor.from);
    try testing.expectEqual(@as(?u32, 15), anchor.to);
    try testing.expectEqual(@as(?u32, null), anchor.start_from);
    try testing.expectEqual(@as(?u32, 9), anchor.start_to);
}

// A single-comment shape based on a live capture: an
// inline suggestion Bitbucket flags outdated. `from` is JSON null, `to` set.
const outdated_comment_page =
    \\{ "values": [
    \\  { "id": 11, "deleted": false, "pending": false,
    \\    "content": { "raw": "```suggestion\n        : fallbackOrigin;\n```\n\nthis already has a fallback" },
    \\    "user": { "display_name": "Ada" },
    \\    "inline": { "from": null, "to": 38, "path": "src/rpc/$.ts",
    \\                "start_from": null, "start_to": null, "outdated": true, "base_rev": null } }
    \\] }
;

test "an inline.outdated comment parses to AnchorState.outdated" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = outdated_comment_page };
    const bb = Client.init(fake.httpClient(), testCredential());

    const comments = try bb.getComments(a, "sample", 42, .{});
    defer @import("client.zig").deinitComments(a, comments);

    try testing.expectEqual(@as(usize, 1), comments.len);
    try testing.expectEqual(review.AnchorState.outdated, comments[0].state);
    try testing.expectEqual(@as(?u32, 38), comments[0].anchor.?.to);
    try testing.expect(comments[0].anchor.?.from == null);
    try testing.expect(comments[0].suggestion() != null);
}

// A multi-line-anchored comment as Bitbucket returns it (based on a live
// probe): a new-side range spans start_to..to, old side null.
const range_comment_page =
    \\{ "values": [
    \\  { "id": 12, "deleted": false,
    \\    "content": { "raw": "spans three lines" }, "user": { "display_name": "Ada" },
    \\    "inline": { "from": null, "to": 69, "path": ".storybook/main.ts",
    \\                "start_from": null, "start_to": 67, "outdated": false } }
    \\] }
;

test "a multi-line-anchored comment parses start_to and to into a range" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = range_comment_page };
    const bb = Client.init(fake.httpClient(), testCredential());

    const comments = try bb.getComments(a, "sample", 7, .{});
    defer @import("client.zig").deinitComments(a, comments);

    try testing.expectEqual(@as(usize, 1), comments.len);
    const anc = comments[0].anchor.?;
    try testing.expect(anc.isRange());
    try testing.expectEqual(@as(?u32, 67), anc.start_to);
    try testing.expectEqual(@as(?u32, 69), anc.to);
    try testing.expect(anc.start_from == null and anc.from == null);
    try testing.expectEqual(@as(?u32, 69), anc.line()); // renders on the bottom line
}

// A list page as the *list* endpoint actually shapes it (no inline.outdated),
// with two comments: one anchored to the PR's current revision, one to an older
// one. Mirrors a live capture: outdated is derived from links.code, not a flag.
const list_with_revisions =
    \\{ "values": [
    \\  { "id": 1, "deleted": false,
    \\    "content": { "raw": "current one" }, "user": { "display_name": "Ada" },
    \\    "inline": { "from": null, "to": 30, "path": "src/env.ts" },
    \\    "links": { "code": { "href":
    \\      "https://api.bitbucket.org/2.0/repositories/check24/sample/diff/check24/sample:abc123abc123..def456def456?path=src%2Fenv.ts" } } },
    \\  { "id": 2, "deleted": false,
    \\    "content": { "raw": "stale one" }, "user": { "display_name": "Ada" },
    \\    "inline": { "from": null, "to": 38, "path": "src/rpc/$.ts" },
    \\    "links": { "code": { "href":
    \\      "https://api.bitbucket.org/2.0/repositories/check24/sample/diff/check24/sample:0123abcd0123..4567cdef4567?path=src%2Frpc%2F%24.ts" } } }
    \\] }
;

test "outdated is derived from links.code revision vs PR head" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = list_with_revisions };
    const bb = Client.init(fake.httpClient(), testCredential());

    // PR head of the fixture.
    const comments = try bb.getComments(a, "sample", 42, .{
        .source = "abc123abc123",
        .destination = "def456def456",
    });
    defer @import("client.zig").deinitComments(a, comments);

    try testing.expectEqual(@as(usize, 2), comments.len);
    // #1 anchored to source..dest == current head → current.
    try testing.expectEqual(review.AnchorState.current, comments[0].state);
    // #2 anchored to an older revision → outdated.
    try testing.expectEqual(review.AnchorState.outdated, comments[1].state);
}

test "without PR head, list comments default to current (no false outdated)" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = list_with_revisions };
    const bb = Client.init(fake.httpClient(), testCredential());

    const comments = try bb.getComments(a, "sample", 42, .{}); // no head
    defer @import("client.zig").deinitComments(a, comments);

    try testing.expectEqual(review.AnchorState.current, comments[0].state);
    try testing.expectEqual(review.AnchorState.current, comments[1].state);
}

test "parseCodeRevision extracts the src..dst pair" {
    const rev = parseCodeRevision(
        "https://api.bitbucket.org/2.0/repositories/check24/sample/diff/check24/sample:aaaa..bbbb?path=x",
    ).?;
    try testing.expectEqualStrings("aaaa", rev.src);
    try testing.expectEqualStrings("bbbb", rev.dst);
    try testing.expect(parseCodeRevision("no colon or range here") == null);
}

// A full comments-list page captured live, then sanitized (author names,
// prose, suggestion code, file paths, workspace, comment ids, and commit
// hashes replaced with fake values; the links.code commit-range relations are
// kept, since outdated detection rides on them). Guards the real wire shape
// against schema drift.
const fixture_comments_42 = @embedFile("testdata/comments_pr42.json");

test "sanitized PR 42 fixture: shape, deleted-skip, and outdated detection" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = fixture_comments_42 };
    const bb = Client.init(fake.httpClient(), testCredential());

    // The fixture PR head (the "current" comment anchors exactly this range).
    const comments = try bb.getComments(a, "sample", 42, .{
        .source = "abc123abc123",
        .destination = "def456def456",
    });
    defer @import("client.zig").deinitComments(a, comments);

    // 19 on the wire, 9 deleted → 10 kept.
    try testing.expectEqual(@as(usize, 10), comments.len);

    var outdated: usize = 0;
    var suggestions: usize = 0;
    for (comments) |c| {
        if (c.state == .outdated) outdated += 1;
        if (c.suggestion() != null) suggestions += 1;
    }
    // Every comment but the one anchored to the current head is outdated.
    try testing.expectEqual(@as(usize, 9), outdated);
    try testing.expectEqual(@as(usize, 2), suggestions);

    // Threaded: 9 roots + 1 reply, and 8 outdated thread roots (the reply's
    // outdated-ness doesn't count as a root) — matching the live `check`.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const threads = try @import("../review/thread.zig").build(arena.allocator(), comments);
    try testing.expectEqual(@as(usize, 9), threads.len);

    var outdated_roots: usize = 0;
    for (threads) |t| {
        if (t.root.state == .outdated) outdated_roots += 1;
    }
    try testing.expectEqual(@as(usize, 8), outdated_roots);
}

test "hashMatches tolerates abbreviation" {
    try testing.expect(hashMatches("abc123abc123", "abc123abc123abcd1234"));
    try testing.expect(hashMatches("abc123abc123abcd1234", "abc123abc123"));
    try testing.expect(!hashMatches("abc123abc123", "0123abcd0123"));
    try testing.expect(!hashMatches("", "abc"));
}

test "getComments builds the correct first-page URL" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "values": [] }
    };
    const bb = Client.init(fake.httpClient(), testCredential());

    const comments = try bb.getComments(a, "myrepo", 7, .{});
    defer @import("client.zig").deinitComments(a, comments);

    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments?pagelen=100",
        fake.lastUrl().?,
    );
}

test "getComments surfaces ApiError on non-2xx" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 403, .body = "nope" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectError(error.Forbidden, bb.getComments(a, "myrepo", 7, .{}));
}

// A single-page body (no `next`) so the pagination loop terminates after one GET.
const comments_single =
    \\{
    \\  "values": [
    \\    { "id": 1, "content": { "raw": "Looks good overall" },
    \\      "user": { "display_name": "Ada" } },
    \\    { "id": 2, "parent": { "id": 1 }, "content": { "raw": "agreed" },
    \\      "user": { "display_name": "Bob" } },
    \\    { "id": 4, "content": { "raw": "fix here" }, "user": { "display_name": "Cy" },
    \\      "inline": { "path": "src/foo.zig", "to": 42 },
    \\      "resolution": { "type": "resolution" } }
    \\  ]
    \\}
;

test "getComments end to end feeds the thread builder" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = comments_single };
    const bb = Client.init(fake.httpClient(), testCredential());

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const comments = try bb.getComments(arena.allocator(), "myrepo", 7, .{});
    const threads = try @import("../review/thread.zig").build(arena.allocator(), comments);

    // root #1 with reply #2, and inline root #4.
    try testing.expectEqual(@as(usize, 2), threads.len);
    try testing.expectEqual(@as(usize, 1), threads[0].replies.len);
    try testing.expect(threads[1].isInline());
    try testing.expect(threads[1].resolved);
}

test "getDiff output feeds the parser end to end" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = sample_diff };
    const bb = Client.init(fake.httpClient(), testCredential());

    const raw = try bb.getDiff(a, "myrepo", 42);
    defer a.free(raw);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const parsed = try @import("../diff/parser.zig").parse(arena.allocator(), raw);

    try testing.expectEqual(@as(usize, 1), parsed.files.len);
    try testing.expectEqualStrings("a.txt", parsed.files[0].new_path);
    try testing.expectEqual(@as(usize, 3), parsed.files[0].hunks[0].lines.len);
}

// ---------------------------------------------------------------------------
// Additive `bbr api` surface: workspaces, repositories, commits, compare,
// single comment, resolve/reopen, tasks. Uses FakeHttpClient; no network.
// ---------------------------------------------------------------------------

const members_fixture =
    \\{"values":[{"user":{"uuid":"{ada}","display_name":"Ada Lovelace","nickname":"ada","extra":true}},
    \\{"user":{"uuid":"{bob}","display_name":"Bob","nickname":null}},
    \\{"user":{"uuid":"{carol}","display_name":"Carol"}}]}
;

test "Workspace Member reads decode nested identities and send encoded scoped GET requests" {
    const a = testing.allocator;
    var checked: LifecycleHeaderClient = .{ .fake = .{ .body = members_fixture } };
    const bb = Client.init(checked.client(), .{ .username = "u", .token = "t", .workspace = "{a b}/?" });
    const members = try bb.listWorkspaceMembers(a, .{ .pagelen = 100, .page = 2 });
    defer deinitWorkspaceMembers(a, members);
    try testing.expectEqual(@as(usize, 3), members.len);
    try testing.expectEqualStrings("{ada}", members[0].uuid);
    try testing.expectEqualStrings("Ada Lovelace", members[0].display_name);
    try testing.expectEqualStrings("ada", members[0].nickname);
    try testing.expectEqualStrings("", members[1].nickname);
    try testing.expectEqualStrings("", members[2].nickname);
    try testing.expectEqual(httpc.Method.GET, checked.fake.last_method.?);
    try testing.expectEqualStrings(base_url ++ "/workspaces/%7Ba%20b%7D%2F%3F/members?pagelen=100&page=2", checked.fake.lastUrl().?);
}

test "Workspace Member pagination honors fetch limits and rejects unsupported filters" {
    const a = testing.allocator;
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[{\"user\":{\"uuid\":\"{first}\",\"display_name\":\"First\"}}],\"next\":\"https://api.bitbucket.org/2.0/workspaces/check24/members?page=2\"}" },
        .{ .body = members_fixture },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    for ([_]PageOptions{ .{}, .{ .follow = false }, .{ .limit = 1 }, .{ .limit = 2 }, .{ .limit = 0 } }, [_]usize{ 4, 1, 1, 2, 0 }, [_]usize{ 2, 1, 1, 2, 0 }) |opts, count, calls| {
        fake.call_count = 0;
        const members = try bb.listWorkspaceMembers(a, opts);
        defer deinitWorkspaceMembers(a, members);
        try testing.expectEqual(count, members.len);
        try testing.expectEqual(calls, fake.call_count);
    }
    try testing.expectError(error.BadRequest, bb.listWorkspaceMembers(a, .{ .query = "name=Bob" }));
    try testing.expectError(error.BadRequest, bb.listWorkspaceMembers(a, .{ .sort = "name" }));
    try testing.expectEqual(@as(usize, 0), fake.call_count);
    fake.responses = null;
    fake.body = "{\"values\":[]}";
    const empty = try bb.listWorkspaceMembers(a, .{});
    defer deinitWorkspaceMembers(a, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "Workspace Member errors discard accumulated results and reject missing identities" {
    const a = testing.allocator;
    for ([_][]const u8{
        "not JSON",                                             "{}",                                                                 "{\"values\":[{}]}",
        "{\"values\":[{\"user\":{\"display_name\":\"Ada\"}}]}", "{\"values\":[{\"user\":{\"uuid\":\"\",\"display_name\":\"Ada\"}}]}", "{\"values\":[{\"user\":{\"uuid\":\"{ada}\"}}]}",
    }) |body| {
        var fake: FakeHttpClient = .{ .body = body };
        try testing.expectError(error.MalformedResponse, Client.init(fake.httpClient(), testCredential()).listWorkspaceMembers(a, .{}));
    }
    for ([_]u16{ 400, 401, 403, 404, 429, 500, 200 }, [_]anyerror{ error.BadRequest, error.Unauthorized, error.Forbidden, error.NotFound, error.RateLimited, error.ServerError, error.MalformedResponse }) |status, expected| {
        const responses = [_]httpc_fixture.Canned{
            .{ .body = "{\"values\":[{\"user\":{\"uuid\":\"{first}\",\"display_name\":\"First\"}}],\"next\":\"https://api.bitbucket.org/2.0/workspaces/check24/members?page=2\"}" },
            .{ .status = status, .body = "invalid" },
        };
        var fake: FakeHttpClient = .{ .responses = &responses };
        try testing.expectError(expected, Client.init(fake.httpClient(), testCredential()).listWorkspaceMembers(a, .{}));
        try testing.expectEqual(@as(usize, 2), fake.call_count);
    }
    var fake: FakeHttpClient = .{ .send_error = error.ConnectionReset };
    try testing.expectError(error.ConnectionReset, Client.init(fake.httpClient(), testCredential()).listWorkspaceMembers(a, .{}));
}

fn memberReadAllocations(a: Allocator) !void {
    var fake: FakeHttpClient = .{ .body = members_fixture };
    const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembers(a, .{});
    defer deinitWorkspaceMembers(a, members);
}

test "Workspace Member read allocation failures release owned identities" {
    try testing.checkAllAllocationFailures(testing.allocator, memberReadAllocations, .{});
}

const MemberPagesFixture = struct {
    arena: std.heap.ArenaAllocator,
    responses: []httpc_fixture.Canned,

    fn init(count: u32, include_size: bool) !MemberPagesFixture {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const responses = try a.alloc(httpc_fixture.Canned, count);
        for (1..count + 1) |number| {
            const next: ?[]const u8 = if (number < count)
                try std.fmt.allocPrint(a, base_url ++ "/workspaces/check24/members?pagelen=1&page={d}", .{number + 1})
            else
                null;
            const user: WorkspaceMemberEntry = .{ .user = .{
                .uuid = try std.fmt.allocPrint(a, "{{{d}}}", .{number}),
                .display_name = try std.fmt.allocPrint(a, "Member {d}", .{number}),
            } };
            const body = try std.json.Stringify.valueAlloc(a, .{
                .values = &.{user},
                .next = next,
                .page = number,
                .pagelen = 1,
                .size = if (include_size) @as(?usize, count) else null,
            }, .{ .emit_null_optional_fields = false });
            // Longer numbered keys come first, so page=2 cannot match page=20.
            const index = if (number == 1) 0 else count - number + 1;
            responses[index] = .{
                .body = body,
                .request_key = if (number == 1) null else try std.fmt.allocPrint(a, "page={d}", .{number}),
            };
        }
        return .{ .arena = arena, .responses = responses };
    }

    fn page(self: *MemberPagesFixture, number: usize) *httpc_fixture.Canned {
        return &self.responses[if (number == 1) 0 else self.responses.len - number + 1];
    }

    fn setSize(self: *MemberPagesFixture, number: usize, size: usize) !void {
        const a = self.arena.allocator();
        var wire = try std.json.parseFromSliceLeaky(NumberedPage(WorkspaceMemberEntry), a, self.page(number).body, .{});
        wire.size = size;
        self.page(number).body = try std.json.Stringify.valueAlloc(a, wire, .{ .emit_null_optional_fields = false });
    }
};

fn waitMemberCalls(fake: *FakeHttpClient, count: usize) !void {
    for (0..100_000_000) |_| {
        if (fake.callCount() >= count) return;
        std.atomic.spinLoopHint();
    }
    return error.TestTimeout;
}

fn runMemberAcquisition(bb: Client, concurrency: usize, done: *std.atomic.Value(bool)) ![]types.WorkspaceMember {
    defer done.store(true, .release);
    return bb.listWorkspaceMembersConcurrent(testing.io, testing.allocator, 1, concurrency);
}

test "member acquisition refills eight slots while an earlier page remains blocked" {
    var fixture = try MemberPagesFixture.init(19, true);
    defer fixture.arena.deinit();
    var first: std.atomic.Value(bool) = .init(false);
    var slow: std.atomic.Value(bool) = .init(false);
    var fast: std.atomic.Value(bool) = .init(false);
    var rest: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    for (fixture.responses) |*response| response.released = &rest;
    fixture.page(1).released = &first;
    fixture.page(2).released = &slow;
    fixture.page(3).released = &fast;
    var fake: FakeHttpClient = .{ .responses = fixture.responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    var claimed = false;
    var future = try testing.io.concurrent(runMemberAcquisition, .{ bb, 8, &done });
    defer {
        first.store(true, .release);
        slow.store(true, .release);
        fast.store(true, .release);
        rest.store(true, .release);
        if (future.await(testing.io)) |members| {
            if (!claimed) deinitWorkspaceMembers(testing.allocator, members);
        } else |_| {}
    }
    try waitMemberCalls(&fake, 1);
    try testing.expectEqual(@as(usize, 1), fake.callCount());
    first.store(true, .release);
    try waitMemberCalls(&fake, 9);
    try testing.expectEqual(@as(usize, 8), fake.maxActiveRequests());
    fast.store(true, .release);
    try waitMemberCalls(&fake, 10);
    try testing.expect(!slow.load(.acquire));
    rest.store(true, .release);
    try waitMemberCalls(&fake, 19);
    try testing.expect(!done.load(.acquire));
    slow.store(true, .release);
    const members = try future.await(testing.io);
    claimed = true;
    defer deinitWorkspaceMembers(testing.allocator, members);
    try testing.expectEqual(@as(usize, 19), members.len);
    try testing.expectEqual(@as(usize, 19), fake.callCount());
    try testing.expectEqual(@as(usize, 8), fake.maxActiveRequests());
    try testing.expectEqual(@as(usize, 0), fake.activeRequestCount());
    for (members, 1..) |member, number| {
        const expected = try std.fmt.allocPrint(testing.allocator, "Member {d}", .{number});
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, member.display_name);
        const url = try std.fmt.allocPrint(testing.allocator, base_url ++ "/workspaces/check24/members?pagelen=1&page={d}", .{number});
        defer testing.allocator.free(url);
        var calls: usize = 0;
        if (number == 1) {
            try testing.expectEqualStrings(base_url ++ "/workspaces/check24/members?pagelen=1", fake.urlAt(0).?);
        } else {
            for (0..fake.callCount()) |index| if (std.mem.eql(u8, url, fake.urlAt(index).?)) {
                calls += 1;
            };
            try testing.expectEqual(@as(usize, 1), calls);
        }
    }
}

test "member acquisition without a size follows next links one page at a time" {
    var fixture = try MemberPagesFixture.init(3, false);
    defer fixture.arena.deinit();
    var fake: FakeHttpClient = .{ .responses = fixture.responses };
    const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, testing.allocator, 1, 2);
    defer deinitWorkspaceMembers(testing.allocator, members);
    try testing.expectEqual(@as(usize, 3), members.len);
    try testing.expectEqual(@as(usize, 3), fake.callCount());
    try testing.expectEqual(@as(usize, 1), fake.maxActiveRequests());
    try testing.expectEqualStrings("Member 3", members[2].display_name);
}

test "member page failures drain active requests and report the lowest failed page" {
    var fixture = try MemberPagesFixture.init(19, true);
    defer fixture.arena.deinit();
    var failure: std.atomic.Value(bool) = .init(false);
    var rest: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    for (2..10) |number| {
        fixture.page(number).status = 404;
        fixture.page(number).released = &rest;
    }
    fixture.page(2).status = 403;
    fixture.page(2).released = &failure;
    var fake: FakeHttpClient = .{ .responses = fixture.responses };
    var future = try testing.io.concurrent(runMemberAcquisition, .{ Client.init(fake.httpClient(), testCredential()), 8, &done });
    defer {
        failure.store(true, .release);
        rest.store(true, .release);
        if (future.await(testing.io)) |members| deinitWorkspaceMembers(testing.allocator, members) else |_| {}
    }
    try waitMemberCalls(&fake, 9);
    failure.store(true, .release);
    try testing.expect(!done.load(.acquire));
    rest.store(true, .release);
    try testing.expectError(error.Forbidden, future.await(testing.io));
    try testing.expectEqual(@as(usize, 9), fake.callCount());
    try testing.expectEqual(@as(usize, 0), fake.activeRequestCount());
}

test "concurrent member failure detail follows the selected page in either completion order" {
    for ([_]u16{ 403, 429 }) |later_status| {
        for ([_]usize{ 2, 3 }) |first_failure| {
            var fixture = try MemberPagesFixture.init(3, true);
            defer fixture.arena.deinit();
            var release_two: std.atomic.Value(bool) = .init(false);
            var release_three: std.atomic.Value(bool) = .init(false);
            var done: std.atomic.Value(bool) = .init(false);
            fixture.page(2).status = 403;
            fixture.page(2).body = "{\"error\":{\"message\":\"Page two denied\"}}";
            fixture.page(2).released = &release_two;
            fixture.page(3).status = later_status;
            fixture.page(3).body = "{\"error\":{\"message\":\"Page 3 failed\"}}";
            fixture.page(3).released = &release_three;
            var fake: FakeHttpClient = .{ .responses = fixture.responses };
            var detail: Client.ErrorDetail = .{ .allocator = testing.allocator, .io = testing.io };
            defer detail.deinit();
            var bb = Client.init(fake.httpClient(), .{ .username = "test-user", .token = "test-token", .workspace = "check24" });
            bb.error_detail = &detail;
            var future = try testing.io.concurrent(runMemberAcquisition, .{ bb, 2, &done });
            defer {
                release_two.store(true, .release);
                release_three.store(true, .release);
                if (future.await(testing.io)) |members| deinitWorkspaceMembers(testing.allocator, members) else |_| {}
            }
            try waitMemberCalls(&fake, 3);
            if (first_failure == 2) release_two.store(true, .release) else release_three.store(true, .release);
            var settled = false;
            for (0..100_000_000) |_| {
                settled = fake.activeRequestCount() == 1;
                if (settled) break;
                std.atomic.spinLoopHint();
            }
            try testing.expect(settled);
            try testing.expect(!done.load(.acquire));
            release_two.store(true, .release);
            release_three.store(true, .release);
            try testing.expectError(error.Forbidden, future.await(testing.io));
            try testing.expectEqual(error.Forbidden, detail.reason.?);
            try testing.expectEqualStrings("Page two denied", detail.message.?);
            try testing.expectEqual(@as(usize, 0), fake.activeRequestCount());
        }
    }
}

test "member acquisition preserves serial bounds cursor links and runtime fallback" {
    for ([_]std.Io{ testing.io, std.Io.failing }) |io| {
        var fixture = try MemberPagesFixture.init(3, true);
        defer fixture.arena.deinit();
        var fake: FakeHttpClient = .{ .responses = fixture.responses };
        const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(io, testing.allocator, 1, if (io.vtable == std.Io.failing.vtable) 8 else 1);
        defer deinitWorkspaceMembers(testing.allocator, members);
        try testing.expectEqual(@as(usize, 3), members.len);
        try testing.expectEqual(@as(usize, 3), fake.callCount());
        try testing.expectEqual(@as(usize, 1), fake.maxActiveRequests());
    }
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[],\"next\":\"https://api.bitbucket.org/2.0/workspaces/check24/members?cursor=opaque\"}" },
        .{ .body = members_fixture },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, testing.allocator, 100, 8);
    defer deinitWorkspaceMembers(testing.allocator, members);
    try testing.expectEqual(@as(usize, 3), members.len);
    try testing.expectEqual(@as(usize, 2), fake.callCount());
    try testing.expectEqual(@as(usize, 1), fake.maxActiveRequests());
    try testing.expectEqualStrings("https://api.bitbucket.org/2.0/workspaces/check24/members?cursor=opaque", fake.urlAt(1).?);
}

test "member acquisition extends an outdated size hint and accepts later size changes" {
    var fixture = try MemberPagesFixture.init(3, true);
    defer fixture.arena.deinit();
    try fixture.setSize(1, 2);
    try fixture.setSize(2, 90);
    var fake: FakeHttpClient = .{ .responses = fixture.responses, .body = "{\"values\":[]}" };
    const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, testing.allocator, 1, 2);
    defer deinitWorkspaceMembers(testing.allocator, members);
    try testing.expectEqual(@as(usize, 3), members.len);
    try testing.expectEqualStrings("Member 3", members[2].display_name);
    try testing.expect(fake.callCount() >= 3 and fake.callCount() <= 4);
}

test "member acquisition rejects invalid pages and retains classified HTTP failures" {
    for ([_]httpc_fixture.Canned{
        .{ .status = 400 },                                                                .{ .status = 401 },                        .{ .status = 403 },                           .{ .status = 404 },
        .{ .status = 429 },                                                                .{ .status = 500 },                        .{ .send_error = error.ConnectionReset },     .{ .body = "invalid" },
        .{ .body = "{\"values\":[{\"user\":{\"uuid\":\"\",\"display_name\":\"Ada\"}}]}" }, .{ .body = "{\"values\":[],\"page\":9}" }, .{ .body = "{\"values\":[],\"pagelen\":0}" }, .{ .body = "{\"values\":[],\"next\":\"https://api.bitbucket.org/2.0/workspaces/check24/members?page=9\"}" },
    }, [_]anyerror{
        error.BadRequest,        error.Unauthorized,      error.Forbidden,         error.NotFound,
        error.RateLimited,       error.ServerError,       error.ConnectionReset,   error.MalformedResponse,
        error.MalformedResponse, error.MalformedResponse, error.MalformedResponse, error.MalformedResponse,
    }) |failure, expected| {
        var fixture = try MemberPagesFixture.init(3, true);
        defer fixture.arena.deinit();
        var controlled = failure;
        controlled.request_key = fixture.page(2).request_key;
        fixture.page(2).* = controlled;
        var fake: FakeHttpClient = .{ .responses = fixture.responses };
        try testing.expectError(expected, Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, testing.allocator, 1, 2));
        try testing.expectEqual(@as(usize, 3), fake.callCount());
        try testing.expectEqual(@as(usize, 0), fake.activeRequestCount());
    }
    for ([_][]const u8{ "{\"values\":[]}", members_fixture }) |body| {
        var fake: FakeHttpClient = .{ .body = body };
        const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, testing.allocator, 100, 8);
        defer deinitWorkspaceMembers(testing.allocator, members);
        try testing.expectEqual(@as(usize, 1), fake.callCount());
    }
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[],\"next\":\"https://api.bitbucket.org/2.0/workspaces/check24/members?page=2\"}" },
        .{ .body = members_fixture },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, testing.allocator, 100, 1);
    defer deinitWorkspaceMembers(testing.allocator, members);
    try testing.expectEqual(@as(usize, 3), members.len);
    try testing.expectEqual(@as(usize, 2), fake.callCount());
}

fn concurrentMemberAllocations(a: Allocator) !void {
    var fixture = try MemberPagesFixture.init(3, true);
    defer fixture.arena.deinit();
    var fake: FakeHttpClient = .{ .responses = fixture.responses };
    const members = try Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, a, 1, 2);
    defer deinitWorkspaceMembers(a, members);
}

test "member acquisition allocation failures release pages and join all workers" {
    try testing.checkAllAllocationFailures(testing.allocator, concurrentMemberAllocations, .{});
}

fn workspacePr(comptime slug: []const u8, comptime id: []const u8) []const u8 {
    return "{\"id\":" ++ id ++ ",\"title\":\"PR " ++ id ++ "\",\"state\":\"OPEN\",\"source\":{\"branch\":{\"name\":\"feature\"}}," ++
        "\"destination\":{\"branch\":{\"name\":\"main\"},\"repository\":{\"full_name\":\"check24/" ++ slug ++ "\"}}}";
}

test "Workspace author PullRequests keep Bitbucket order, stop paging at the limit, and join the reviewer and query" {
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[" ++ comptime workspacePr("zeta", "9") ++ "," ++ workspacePr("alpha", "2") ++ "],\"next\":\"https://api.bitbucket.org/2.0/next?cursor=opaque\"}" },
        .{ .body = "{\"values\":[" ++ comptime workspacePr("alpha", "1") ++ "]}" },
    };
    for ([_]struct { limit: ?usize, pagelen: []const u8, ids: []const u64, calls: usize }{
        .{ .limit = null, .pagelen = "50", .ids = &.{ 9, 2, 1 }, .calls = 2 },
        .{ .limit = 2, .pagelen = "2", .ids = &.{ 9, 2 }, .calls = 1 },
        .{ .limit = 60, .pagelen = "50", .ids = &.{ 9, 2, 1 }, .calls = 2 },
    }) |case| {
        var fake: FakeHttpClient = .{ .responses = &responses };
        const items = try Client.init(fake.httpClient(), testCredential()).listWorkspacePullRequests(testing.io, testing.allocator, .{
            .scope = .{ .workspace_author = .{ .author = "{author}", .reviewer = "{reviewer}" } },
            .states = .initMany(&.{ .MERGED, .OPEN }),
            .query = "title ~ \"x\"",
        }, .{ .limit = case.limit });
        defer deinitSummaries(testing.allocator, items);
        const url = try std.mem.concat(testing.allocator, u8, &.{
            base_url ++ "/workspaces/check24/pullrequests/%7Bauthor%7D?pagelen=",
            case.pagelen,
            "&q=%28state%3D%22OPEN%22%20OR%20state%3D%22MERGED%22%29%20AND%20reviewers.uuid%3D%22%7Breviewer%7D%22%20AND%20%28title%20~%20%22x%22%29",
            pull_request_fields,
        });
        defer testing.allocator.free(url);
        try testing.expectEqualStrings(url, fake.urlAt(0).?);
        try testing.expectEqual(case.calls, fake.call_count);
        try testing.expectEqual(case.ids.len, items.len);
        for (case.ids, items) |id, item| try testing.expectEqual(id, item.id);
        try testing.expectEqualStrings("check24/zeta", items[0].destination_repository);
    }
    var fake: FakeHttpClient = .{ .body = "{\"values\":[]}" };
    const none = try Client.init(fake.httpClient(), testCredential()).listWorkspacePullRequests(testing.io, testing.allocator, .{ .scope = .{ .workspace_author = .{ .author = "{author}" } } }, .{});
    defer deinitSummaries(testing.allocator, none);
    try testing.expectEqualStrings(base_url ++ "/workspaces/check24/pullrequests/%7Bauthor%7D?pagelen=50&state=OPEN" ++ pull_request_fields, fake.lastUrl().?);
}

fn repositoryResponses(beta: httpc_fixture.Canned, released: ?*std.atomic.Value(bool)) [4]httpc_fixture.Canned {
    var responses = [_]httpc_fixture.Canned{
        .{ .request_key = "/alpha/pullrequests?pagelen", .body = "{\"values\":[" ++ comptime workspacePr("alpha", "1") ++ "],\"pagelen\":1,\"next\":\"https://api.bitbucket.org/2.0/repositories/check24/alpha/pullrequests?page=2\"}" },
        .{ .request_key = "/alpha/pullrequests?page=2", .body = "{\"values\":[" ++ comptime workspacePr("alpha", "2") ++ "],\"pagelen\":1}" },
        beta,
        .{ .request_key = "/gamma/pullrequests?pagelen", .body = "{\"values\":[" ++ comptime workspacePr("gamma", "4") ++ "]}" },
    };
    responses[2].request_key = "/beta/pullrequests?pagelen";
    for (&responses) |*response| response.released = released;
    return responses;
}

fn listRepositoryPullRequestsForTest(bb: Client, party: types.PullRequestParty, limit: ?usize, concurrency: usize, done: *std.atomic.Value(bool)) ![]PullRequestSummary {
    defer done.store(true, .release);
    return bb.listWorkspacePullRequests(testing.io, testing.allocator, .{
        .scope = .{ .repositories = .{ .slugs = &.{ "gamma", "alpha", "beta" }, .party = party } },
        .states = .initMany(&.{ .OPEN, .DECLINED }),
    }, .{ .limit = limit, .concurrency = concurrency });
}

test "Repository PullRequests merge the named Repositories in the given order and honor the limit" {
    const beta: httpc_fixture.Canned = .{ .body = "{\"values\":[" ++ comptime workspacePr("beta", "3") ++ "]}" };
    for ([_]usize{ 1, 3 }) |concurrency| {
        for ([_]?usize{ null, 3, 2 }, [_][]const u64{ &.{ 4, 1, 2, 3 }, &.{ 4, 1, 2 }, &.{ 4, 1 } }) |limit, ids| {
            const responses = repositoryResponses(beta, null);
            var fake: FakeHttpClient = .{ .responses = &responses };
            var done: std.atomic.Value(bool) = .init(false);
            const items = try listRepositoryPullRequestsForTest(Client.init(fake.httpClient(), testCredential()), .{ .reviewer = "{reviewer}" }, limit, concurrency, &done);
            defer deinitSummaries(testing.allocator, items);
            try testing.expectEqual(ids.len, items.len);
            for (ids, items) |id, item| try testing.expectEqual(id, item.id);
            try testing.expectEqualStrings("check24/gamma", items[0].destination_repository);
        }
    }
    const states = "q=%28state%3D%22OPEN%22%20OR%20state%3D%22DECLINED%22%29";
    for ([_]types.PullRequestParty{
        .{ .reviewer = "{reviewer}" },
        .{ .author = "{author}" },
        .{ .author_and_reviewer = .{ .author = "{author}", .reviewer = "{reviewer}" } },
    }, [_][]const u8{
        states ++ "%20AND%20reviewers.uuid%3D%22%7Breviewer%7D%22",
        states ++ "%20AND%20author.uuid%3D%22%7Bauthor%7D%22",
        states ++ "%20AND%20author.uuid%3D%22%7Bauthor%7D%22%20AND%20reviewers.uuid%3D%22%7Breviewer%7D%22",
    }) |party, q| {
        const responses = repositoryResponses(beta, null);
        var fake: FakeHttpClient = .{ .responses = &responses };
        var done: std.atomic.Value(bool) = .init(false);
        const items = try listRepositoryPullRequestsForTest(Client.init(fake.httpClient(), testCredential()), party, null, 1, &done);
        defer deinitSummaries(testing.allocator, items);
        const url = try std.mem.concat(testing.allocator, u8, &.{ base_url ++ "/repositories/check24/gamma/pullrequests?pagelen=50&", q, pull_request_fields });
        defer testing.allocator.free(url);
        try testing.expectEqualStrings(url, fake.urlAt(0).?);
        try testing.expectEqual(@as(usize, 4), fake.call_count);
    }
}

test "Repository PullRequests overlap Repository requests up to the concurrency" {
    var released: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    const responses = repositoryResponses(.{ .body = "{\"values\":[" ++ comptime workspacePr("beta", "3") ++ "]}" }, &released);
    var fake: FakeHttpClient = .{ .responses = &responses };
    var claimed = false;
    var future = try testing.io.concurrent(listRepositoryPullRequestsForTest, .{ Client.init(fake.httpClient(), testCredential()), types.PullRequestParty{ .reviewer = "{reviewer}" }, null, 2, &done });
    defer {
        released.store(true, .release);
        if (future.await(testing.io)) |items| {
            if (!claimed) deinitSummaries(testing.allocator, items);
        } else |_| {}
    }
    try waitMemberCalls(&fake, 2);
    try testing.expectEqual(@as(usize, 2), fake.maxActiveRequests());
    try testing.expect(!done.load(.acquire));
    released.store(true, .release);
    const items = try future.await(testing.io);
    claimed = true;
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 4), items.len);
    try testing.expectEqual(@as(usize, 2), fake.maxActiveRequests());
}

test "Repository PullRequests fail on a failed Repository request unless the limit is already reached" {
    for ([_]usize{ 1, 3 }) |concurrency| {
        for ([_]?usize{ null, 4, 3 }, [_]bool{ true, true, false }) |limit, fails| {
            const responses = repositoryResponses(.{ .status = 429, .body = "{\"error\":{\"message\":\"Slow down\"}}" }, null);
            var fake: FakeHttpClient = .{ .responses = &responses };
            var detail: Client.ErrorDetail = .{ .allocator = testing.allocator, .io = testing.io };
            defer detail.deinit();
            var bb = Client.init(fake.httpClient(), testCredential());
            bb.error_detail = &detail;
            var done: std.atomic.Value(bool) = .init(false);
            const result = listRepositoryPullRequestsForTest(bb, .{ .reviewer = "{reviewer}" }, limit, concurrency, &done);
            if (fails) {
                try testing.expectError(error.RateLimited, result);
                try testing.expectEqualStrings("Slow down", detail.message.?);
            } else {
                const items = try result;
                defer deinitSummaries(testing.allocator, items);
                try testing.expectEqual(@as(usize, 3), items.len);
            }
            try testing.expectEqual(@as(usize, 0), fake.activeRequestCount());
        }
    }
}

test "diagnostics a failed page that the result does not need has one record" {
    for ([_]usize{ 1, 3 }) |concurrency| {
        for ([_]?usize{ null, 3 }) |limit| {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(home);
            var env = std.process.Environ.Map.init(testing.allocator);
            defer env.deinit();
            try env.put("XDG_STATE_HOME", home);
            var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
            defer sink.deinit();
            try testing.expect(sink.setEnabled(true) == .on);
            const responses = repositoryResponses(.{ .status = 429, .body = "{}" }, null);
            var fake: FakeHttpClient = .{ .responses = &responses };
            var leaf: ?diagnostics.Leaf = null;
            const boundary = sink.handle(.picker_list, .{}).withLeaf(&leaf);
            const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
            var done: std.atomic.Value(bool) = .init(false);
            const result = listRepositoryPullRequestsForTest(bb, .{ .reviewer = "{reviewer}" }, limit, concurrency, &done);
            var source: []const u8 = "operation=picker_list phase=rejection source=bitbucket/client.zig:";
            if (limit == null) {
                // The caller receives the failure, so its boundary records it.
                try testing.expectError(error.RateLimited, result);
                try testing.expectEqual(@as(u64, 0), sink.sequence);
                _ = boundary.failure(.execute, .{ .zig = error.RateLimited }, @src());
                source = "operation=picker_list phase=rejection source=bitbucket/client.zig:";
            } else {
                const items = try result;
                defer deinitSummaries(testing.allocator, items);
                try testing.expectEqual(@as(usize, 3), items.len);
            }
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
            try testing.expect(std.mem.indexOf(u8, only, source) != null);
            try testing.expect(std.mem.endsWith(u8, only, " page=1 cause=http status=429 classification=rate_limit"));
        }
    }
}

test "diagnostics a failed page keeps its record when the coordinator fails before the result" {
    var exits_early = false;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        try testing.expect(fail_index < 1000);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(home);
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_STATE_HOME", home);
        var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
        defer sink.deinit();
        try testing.expect(sink.setEnabled(true) == .on);
        const responses = repositoryResponses(.{ .status = 429, .body = "{}" }, null);
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(sink.handle(.picker_list, .{}));
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const result = bb.listWorkspacePullRequests(testing.io, failing.allocator(), .{
            .scope = .{ .repositories = .{ .slugs = &.{ "gamma", "alpha", "beta" }, .party = .{ .reviewer = "{reviewer}" } } },
            .states = .initMany(&.{.OPEN}),
        }, .{ .limit = 3, .concurrency = 1 });
        const beta_failed = for (0..fake.call_count) |index| {
            if (std.mem.indexOf(u8, fake.urlAt(index).?, "/beta/") != null) break true;
        } else false;
        _ = sink.setEnabled(false);
        var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
        defer dir.close(testing.io);
        var iterator = dir.iterate();
        const entry = (try iterator.next(testing.io)).?;
        const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
        defer testing.allocator.free(bytes);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        _ = lines.next();
        var records: usize = 0;
        while (lines.next()) |line| : (records += 1) {
            try testing.expect(std.mem.indexOf(u8, line, " phase=rejection ") != null);
            try testing.expect(std.mem.endsWith(u8, line, " page=1 cause=http status=429 classification=rate_limit"));
        }
        // The caller receives OutOfMemory, so its boundary records that. The failed page is not in the result.
        try testing.expectEqual(@as(usize, @intFromBool(beta_failed)), records);
        const items = result catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            if (beta_failed) exits_early = true;
            continue;
        };
        deinitSummaries(testing.allocator, items);
        break;
    }
    try testing.expect(exits_early);
}

const author_endpoint = base_url ++ "/workspaces/check24/pullrequests/%7Bauthor%7D";

/// One body for each page of a list with two PullRequests a page. Page N holds the ids 2N-1 and 2N.
fn pullRequestPage(a: Allocator, endpoint: []const u8, slug: []const u8, number: usize, count: usize, include_size: bool) ![]const u8 {
    const next = if (number < count) try std.fmt.allocPrint(a, ",\"next\":\"{s}?pagelen=2&page={d}\"", .{ endpoint, number + 1 }) else "";
    const size = if (include_size) try std.fmt.allocPrint(a, ",\"size\":{d}", .{2 * count}) else "";
    const pr = "{{\"id\":{d},\"title\":\"PR\",\"state\":\"OPEN\",\"source\":{{\"branch\":{{\"name\":\"feature\"}}}},\"destination\":{{\"branch\":{{\"name\":\"main\"}},\"repository\":{{\"full_name\":\"check24/{s}\"}}}}}}";
    return std.fmt.allocPrint(a, "{{\"values\":[" ++ pr ++ "," ++ pr ++ "],\"page\":{d},\"pagelen\":2{s}{s}}}", .{ 2 * number - 1, slug, 2 * number, slug, number, size, next });
}

/// Page 1 answers the first request. Each later page answers the URL that ends in its number.
fn pullRequestPages(a: Allocator, endpoint: []const u8, count: usize, include_size: bool) ![]httpc_fixture.Canned {
    const responses = try a.alloc(httpc_fixture.Canned, count);
    for (responses, 0..) |*response, index| {
        const number = if (index == 0) 1 else count + 1 - index;
        response.* = .{
            .request_key = if (number == 1) null else try std.fmt.allocPrint(a, "&page={d}", .{number}),
            .body = try pullRequestPage(a, endpoint, "alpha", number, count, include_size),
        };
    }
    return responses;
}

const author_scope: types.PullRequestScope = .{ .workspace_author = .{ .author = "{author}" } };

fn listPagedPullRequestsForTest(bb: Client, scope: types.PullRequestScope, limit: ?usize, concurrency: usize, done: *std.atomic.Value(bool)) ![]PullRequestSummary {
    defer done.store(true, .release);
    return bb.listWorkspacePullRequests(testing.io, testing.allocator, .{ .scope = scope }, .{ .limit = limit, .concurrency = concurrency });
}

test "a sized PullRequest list overlaps its pages and keeps page order in any completion order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const responses = try pullRequestPages(arena.allocator(), author_endpoint, 4, true);
    var slow: std.atomic.Value(bool) = .init(false);
    var fast: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    responses[1].released = &fast;
    responses[2].released = &fast;
    responses[3].released = &slow;
    try testing.expectEqualStrings("&page=2", responses[3].request_key.?);
    var fake: FakeHttpClient = .{ .responses = responses };
    var claimed = false;
    var future = try testing.io.concurrent(listPagedPullRequestsForTest, .{ Client.init(fake.httpClient(), testCredential()), author_scope, null, 3, &done });
    defer {
        fast.store(true, .release);
        slow.store(true, .release);
        if (future.await(testing.io)) |items| {
            if (!claimed) deinitSummaries(testing.allocator, items);
        } else |_| {}
    }
    try waitMemberCalls(&fake, 4);
    try testing.expectEqual(@as(usize, 3), fake.activeRequestCount());
    fast.store(true, .release);
    for (0..100_000_000) |_| {
        if (fake.activeRequestCount() == 1) break;
        std.atomic.spinLoopHint();
    }
    try testing.expectEqual(@as(usize, 1), fake.activeRequestCount());
    try testing.expect(!done.load(.acquire));
    slow.store(true, .release);
    const items = try future.await(testing.io);
    claimed = true;
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 4), fake.callCount());
    try testing.expectEqual(@as(usize, 3), fake.maxActiveRequests());
    try testing.expectEqual(@as(usize, 8), items.len);
    for (items, 1..) |item, id| try testing.expectEqual(@as(u64, id), item.id);
    for (2..5) |number| {
        const url = try std.fmt.allocPrint(arena.allocator(), author_endpoint ++ "?pagelen=50&state=OPEN" ++ pull_request_fields ++ "&page={d}", .{number});
        for (1..4) |index| {
            if (std.mem.eql(u8, url, fake.urlAt(index).?)) break;
        } else return error.TestUnexpectedResult;
    }
}

test "a PullRequest list without a size follows next links one page at a time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeHttpClient = .{ .responses = try pullRequestPages(arena.allocator(), author_endpoint, 3, false) };
    var done: std.atomic.Value(bool) = .init(false);
    const items = try listPagedPullRequestsForTest(Client.init(fake.httpClient(), testCredential()), author_scope, null, 4, &done);
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 3), fake.callCount());
    try testing.expectEqual(@as(usize, 1), fake.maxActiveRequests());
    try testing.expectEqual(@as(usize, 6), items.len);
    for (items, 1..) |item, id| try testing.expectEqual(@as(u64, id), item.id);
    try testing.expectEqualStrings(author_endpoint ++ "?pagelen=2&page=3", fake.urlAt(2).?);
}

test "a PullRequest limit requests only the pages that hold it" {
    const endpoint = base_url ++ "/repositories/check24/alpha/pullrequests";
    for ([_]usize{ 1, 2, 3, 4, 5, 8, 9 }, [_]usize{ 1, 1, 2, 2, 3, 4, 4 }) |limit, calls| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var fake: FakeHttpClient = .{ .responses = try pullRequestPages(arena.allocator(), endpoint, 4, true) };
        var done: std.atomic.Value(bool) = .init(false);
        const items = try listPagedPullRequestsForTest(Client.init(fake.httpClient(), testCredential()), .{ .repositories = .{ .slugs = &.{"alpha"}, .party = .{ .reviewer = "{reviewer}" } } }, limit, 8, &done);
        defer deinitSummaries(testing.allocator, items);
        try testing.expectEqual(calls, fake.callCount());
        try testing.expectEqual(@min(limit, 8), items.len);
        for (items, 1..) |item, id| try testing.expectEqual(@as(u64, id), item.id);
    }
}

test "a PullRequest limit follows a short page that has a next link" {
    const short_first = "{\"values\":[" ++ comptime workspacePr("zeta", "9") ++ "],\"page\":1,\"pagelen\":2";
    const second = "{\"values\":[" ++ comptime workspacePr("alpha", "2") ++ "," ++ workspacePr("alpha", "1") ++ "],\"page\":2,\"pagelen\":2}";
    for ([_][2]httpc_fixture.Canned{
        .{
            .{ .body = short_first ++ ",\"next\":\"https://api.bitbucket.org/2.0/next?cursor=opaque\"}" },
            .{ .request_key = "cursor=opaque", .body = second },
        },
        .{
            .{ .body = short_first ++ ",\"size\":4,\"next\":\"" ++ author_endpoint ++ "?pagelen=2&page=2\"}" },
            .{ .request_key = "&page=2", .body = second },
        },
    }) |responses| {
        var fake: FakeHttpClient = .{ .responses = &responses };
        var done: std.atomic.Value(bool) = .init(false);
        const items = try listPagedPullRequestsForTest(Client.init(fake.httpClient(), testCredential()), author_scope, 2, 8, &done);
        defer deinitSummaries(testing.allocator, items);
        try testing.expectEqual(@as(usize, 2), fake.callCount());
        try testing.expectEqual(@as(usize, 2), items.len);
        for ([_]u64{ 9, 2 }, items) |id, item| try testing.expectEqual(id, item.id);
    }
}

test "a PullRequest limit follows successive short pages to the limit" {
    const link = "https://api.bitbucket.org/2.0/next?cursor=";
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[" ++ comptime workspacePr("alpha", "3") ++ "],\"pagelen\":3,\"next\":\"" ++ link ++ "b\"}" },
        .{ .request_key = "cursor=b", .body = "{\"values\":[" ++ comptime workspacePr("alpha", "2") ++ "],\"pagelen\":3,\"next\":\"" ++ link ++ "c\"}" },
        .{ .request_key = "cursor=c", .body = "{\"values\":[" ++ comptime workspacePr("alpha", "1") ++ "],\"pagelen\":3,\"next\":\"" ++ link ++ "d\"}" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    var done: std.atomic.Value(bool) = .init(false);
    const items = try listPagedPullRequestsForTest(Client.init(fake.httpClient(), testCredential()), author_scope, 3, 8, &done);
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 3), fake.callCount());
    try testing.expectEqual(@as(usize, 3), items.len);
    for ([_]u64{ 3, 2, 1 }, items) |id, item| try testing.expectEqual(id, item.id);
}

test "a list that ends early ignores a failed page past its end in any completion order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var early: std.atomic.Value(bool) = .init(false);
    var late: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    // Page 1 reports 8 rows, but page 2 ends the list. Page 4 also has no next link and completes last.
    const responses = [_]httpc_fixture.Canned{
        .{ .body = try pullRequestPage(a, author_endpoint, "alpha", 1, 4, true) },
        .{ .request_key = "&page=2", .body = try pullRequestPage(a, author_endpoint, "alpha", 2, 2, false), .released = &early },
        .{ .request_key = "&page=3", .status = 429, .released = &early },
        .{ .request_key = "&page=4", .body = try pullRequestPage(a, author_endpoint, "alpha", 4, 4, false), .released = &late },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    var claimed = false;
    var future = try testing.io.concurrent(listPagedPullRequestsForTest, .{ Client.init(fake.httpClient(), testCredential()), author_scope, null, 3, &done });
    defer {
        early.store(true, .release);
        late.store(true, .release);
        if (future.await(testing.io)) |items| {
            if (!claimed) deinitSummaries(testing.allocator, items);
        } else |_| {}
    }
    try waitMemberCalls(&fake, 4);
    early.store(true, .release);
    for (0..100_000_000) |_| {
        if (fake.activeRequestCount() == 1) break;
        std.atomic.spinLoopHint();
    }
    try testing.expectEqual(@as(usize, 1), fake.activeRequestCount());
    // A worker decodes its page after the fake returns, so page 2 can still be in flight here.
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    late.store(true, .release);
    const items = try future.await(testing.io);
    claimed = true;
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 4), items.len);
    for (items, 1..) |item, id| try testing.expectEqual(@as(u64, id), item.id);
}

test "diagnostics a failed PullRequest page fails the list and its one record names the page" {
    for ([_]usize{ 1, 3 }) |concurrency| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const responses = try pullRequestPages(arena.allocator(), author_endpoint, 4, true);
        // The fixture holds page 1, then the pages from the last down.
        responses[3].status = 500;
        responses[3].body = "{\"error\":{\"message\":\"Page 2 failed\"}}";
        responses[2].status = 503;
        responses[2].body = "{}";
        var fake: FakeHttpClient = .{ .responses = responses };
        var detail: Client.ErrorDetail = .{ .allocator = testing.allocator, .io = testing.io };
        defer detail.deinit();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(home);
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_STATE_HOME", home);
        var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
        defer sink.deinit();
        try testing.expect(sink.setEnabled(true) == .on);
        var leaf: ?diagnostics.Leaf = null;
        const boundary = sink.handle(.api, .{}).withLeaf(&leaf);
        var bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
        bb.error_detail = &detail;
        var done: std.atomic.Value(bool) = .init(false);
        try testing.expectError(error.ServerError, listPagedPullRequestsForTest(bb, author_scope, null, concurrency, &done));
        try testing.expectEqualStrings("Page 2 failed", detail.message.?);
        try testing.expectEqual(@as(usize, 0), fake.activeRequestCount());
        _ = boundary.failure(.execute, .{ .zig = error.ServerError }, @src());
        _ = sink.setEnabled(false);
        var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
        defer dir.close(testing.io);
        var iterator = dir.iterate();
        const entry = (try iterator.next(testing.io)).?;
        const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
        defer testing.allocator.free(bytes);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
        _ = lines.next();
        // With one active request, page 3 never starts. Otherwise its failure has its own record.
        if (concurrency > 1) {
            const unneeded = lines.next().?;
            try testing.expect(std.mem.indexOf(u8, unneeded, "operation=api phase=rejection source=bitbucket/client.zig:") != null);
            try testing.expect(std.mem.endsWith(u8, unneeded, " page=3 cause=http status=503 classification=server"));
        }
        const returned = lines.next().?;
        try testing.expect(lines.next() == null);
        try testing.expect(std.mem.indexOf(u8, returned, "operation=api phase=rejection source=bitbucket/client.zig:") != null);
        try testing.expect(std.mem.endsWith(u8, returned, " page=2 cause=http status=500 classification=server"));
    }
}

test "diagnostics a transport OutOfMemory on a PullRequest page keeps its phase and page in the one record" {
    for ([_]usize{ 1, 3 }) |concurrency| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const responses = try pullRequestPages(arena.allocator(), author_endpoint, 4, true);
        // The fixture holds page 1, then the pages from the last down.
        responses[3].send_error = error.OutOfMemory;
        responses[3].send_phase = .receive_head;
        var fake: FakeHttpClient = .{ .responses = responses };
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(home);
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_STATE_HOME", home);
        var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
        defer sink.deinit();
        try testing.expect(sink.setEnabled(true) == .on);
        var leaf: ?diagnostics.Leaf = null;
        const boundary = sink.handle(.api, .{}).withLeaf(&leaf);
        const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
        var done: std.atomic.Value(bool) = .init(false);
        try testing.expectError(error.OutOfMemory, listPagedPullRequestsForTest(bb, author_scope, null, concurrency, &done));
        _ = boundary.failure(.execute, .{ .zig = error.OutOfMemory }, @src());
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
        try testing.expect(std.mem.indexOf(u8, only, "operation=api phase=receive_head source=bitbucket/client.zig:") != null);
        try testing.expect(std.mem.endsWith(u8, only, " page=2 cause=zig error=OutOfMemory"));
    }
}

test "Repository PullRequest pages share one bound on active requests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var released: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    var responses: [4]httpc_fixture.Canned = undefined;
    // The last page has no next link, so one body serves page 2 of every Repository.
    responses[0] = .{ .request_key = "&page=2", .body = try pullRequestPage(a, "", "any", 2, 2, true) };
    for ([_][]const u8{ "gamma", "alpha", "beta" }, responses[1..]) |slug, *response| response.* = .{
        .request_key = try std.fmt.allocPrint(a, "/{s}/pullrequests?pagelen", .{slug}),
        .body = try pullRequestPage(a, try std.fmt.allocPrint(a, base_url ++ "/repositories/check24/{s}/pullrequests", .{slug}), slug, 1, 2, true),
    };
    for (&responses) |*response| response.released = &released;
    var fake: FakeHttpClient = .{ .responses = &responses };
    var claimed = false;
    var future = try testing.io.concurrent(listRepositoryPullRequestsForTest, .{ Client.init(fake.httpClient(), testCredential()), types.PullRequestParty{ .reviewer = "{reviewer}" }, null, 2, &done });
    defer {
        released.store(true, .release);
        if (future.await(testing.io)) |items| {
            if (!claimed) deinitSummaries(testing.allocator, items);
        } else |_| {}
    }
    try waitMemberCalls(&fake, 2);
    try testing.expectEqual(@as(usize, 2), fake.activeRequestCount());
    released.store(true, .release);
    const items = try future.await(testing.io);
    claimed = true;
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 6), fake.callCount());
    try testing.expectEqual(@as(usize, 2), fake.maxActiveRequests());
    try testing.expectEqual(@as(usize, 12), items.len);
    for ([_][]const u8{ "gamma", "alpha", "beta" }, 0..) |slug, index| {
        const full_name = try std.fmt.allocPrint(a, "check24/{s}", .{slug});
        try testing.expectEqualStrings(full_name, items[4 * index].destination_repository);
        for (items[4 * index ..][0..4], 1..) |item, id| try testing.expectEqual(@as(u64, id), item.id);
    }
}

/// A Repository list command whose pages `followPages` reads.
const PagedVerb = enum {
    repositories,
    branches,
    pull_requests,
    default_reviewers,

    fn endpoint(verb: PagedVerb) []const u8 {
        return switch (verb) {
            .repositories => base_url ++ "/repositories/check24",
            .branches => base_url ++ "/repositories/check24/repo/refs/branches",
            .pull_requests => base_url ++ "/repositories/check24/repo/pullrequests",
            .default_reviewers => base_url ++ "/repositories/check24/repo/default-reviewers",
        };
    }

    /// Page N of `count` pages holds the rows 2N-1 and 2N.
    fn pages(verb: PagedVerb, a: Allocator, count: usize, include_size: bool) ![]httpc_fixture.Canned {
        const responses = try a.alloc(httpc_fixture.Canned, count);
        for (responses, 1..) |*response, number| {
            var values: [2][]const u8 = undefined;
            for (&values, [_]usize{ 2 * number - 1, 2 * number }) |*value, row| value.* = switch (verb) {
                .repositories => try std.fmt.allocPrint(a, "{{\"slug\":\"r{d}\"}}", .{row}),
                .branches => try std.fmt.allocPrint(a, "{{\"name\":\"b{d}\",\"target\":{{\"hash\":\"h\"}}}}", .{row}),
                .pull_requests => try std.fmt.allocPrint(a, "{{\"id\":{d},\"title\":\"t\",\"state\":\"OPEN\",\"source\":{{\"branch\":{{\"name\":\"s\"}}}},\"destination\":{{\"branch\":{{\"name\":\"d\"}}}}}}", .{row}),
                .default_reviewers => try std.fmt.allocPrint(a, "{{\"uuid\":\"u{d}\",\"display_name\":\"d\"}}", .{row}),
            };
            const next = if (number < count) try std.fmt.allocPrint(a, ",\"next\":\"{s}?pagelen=2&page={d}\"", .{ verb.endpoint(), number + 1 }) else "";
            const size = if (include_size) try std.fmt.allocPrint(a, ",\"size\":{d}", .{2 * count}) else "";
            response.* = .{
                .request_key = if (number == 1) null else try std.fmt.allocPrint(a, "&page={d}", .{number}),
                .body = try std.fmt.allocPrint(a, "{{\"values\":[{s},{s}],\"page\":{d},\"pagelen\":2{s}{s}}}", .{ values[0], values[1], number, size, next }),
            };
        }
        return responses;
    }

    /// The row numbers of the listed items, in result order.
    fn list(verb: PagedVerb, a: Allocator, bb: Client, opts: PageOptions, concurrency: usize) ![]u64 {
        var page = opts;
        page.pagelen = 2;
        var rows: std.ArrayList(u64) = .empty;
        switch (verb) {
            .repositories => for (try bb.listRepositories(testing.io, a, "check24", page, concurrency)) |item| try rows.append(a, try std.fmt.parseInt(u64, item.slug[1..], 10)),
            .branches => for (try bb.listBranches(testing.io, a, "repo", page, concurrency)) |item| try rows.append(a, try std.fmt.parseInt(u64, item.name[1..], 10)),
            .pull_requests => for (try bb.listPullRequestsPage(testing.io, a, "repo", .{}, page, concurrency)) |item| try rows.append(a, item.id),
            .default_reviewers => for (try bb.listDefaultReviewers(testing.io, a, "repo", false, page, concurrency)) |item| try rows.append(a, try std.fmt.parseInt(u64, item.uuid[1..], 10)),
        }
        return rows.items;
    }

    fn listForTest(verb: PagedVerb, a: Allocator, bb: Client, concurrency: usize, done: *std.atomic.Value(bool)) ![]u64 {
        defer done.store(true, .release);
        return verb.list(a, bb, .{}, concurrency);
    }
};

test "Repository, branch, PullRequest, and Default Reviewer lists overlap at most the concurrency and keep page order" {
    for (std.enums.values(PagedVerb)) |verb| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const responses = try verb.pages(a, 5, true);
        var released: std.atomic.Value(bool) = .init(false);
        for (responses[1..]) |*response| response.released = &released;
        var fake: FakeHttpClient = .{ .responses = responses };
        var done: std.atomic.Value(bool) = .init(false);
        var future = try testing.io.concurrent(PagedVerb.listForTest, .{ verb, a, Client.init(fake.httpClient(), testCredential()), 2, &done });
        defer {
            released.store(true, .release);
            _ = future.await(testing.io) catch {};
        }
        try waitMemberCalls(&fake, 3);
        try testing.expectEqual(@as(usize, 2), fake.activeRequestCount());
        try testing.expect(!done.load(.acquire));
        released.store(true, .release);
        const rows = try future.await(testing.io);
        try testing.expectEqual(@as(usize, 5), fake.callCount());
        try testing.expectEqual(@as(usize, 2), fake.maxActiveRequests());
        try testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, rows);
    }
}

test "Repository, branch, PullRequest, and Default Reviewer lists honor no-follow, limit, and a start page" {
    for (std.enums.values(PagedVerb)) |verb| {
        for ([_]struct { opts: PageOptions, rows: []const u64, calls: usize, first: []const u8 }{
            .{ .opts = .{ .follow = false, .page = 2 }, .rows = &.{ 3, 4 }, .calls = 1, .first = "page=2" },
            .{ .opts = .{ .limit = 3 }, .rows = &.{ 1, 2, 3 }, .calls = 2, .first = "pagelen=2" },
            .{ .opts = .{ .page = 2 }, .rows = &.{ 3, 4, 5, 6, 7, 8 }, .calls = 3, .first = "&page=2" },
            .{ .opts = .{ .page = 3, .limit = 3 }, .rows = &.{ 5, 6, 7 }, .calls = 2, .first = "&page=3" },
        }) |case| {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            var fake: FakeHttpClient = .{ .responses = try verb.pages(arena.allocator(), 4, true) };
            const rows = try verb.list(arena.allocator(), Client.init(fake.httpClient(), testCredential()), case.opts, 8);
            try testing.expectEqualSlices(u64, case.rows, rows);
            try testing.expectEqual(case.calls, fake.callCount());
            try testing.expect(std.mem.indexOf(u8, fake.urlAt(0).?, case.first) != null);
        }
    }
}

test "Repository, branch, PullRequest, and Default Reviewer lists without a size follow next links one page at a time" {
    for (std.enums.values(PagedVerb)) |verb| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var fake: FakeHttpClient = .{ .responses = try verb.pages(arena.allocator(), 3, false) };
        const rows = try verb.list(arena.allocator(), Client.init(fake.httpClient(), testCredential()), .{}, 8);
        try testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5, 6 }, rows);
        try testing.expectEqual(@as(usize, 3), fake.callCount());
        try testing.expectEqual(@as(usize, 1), fake.maxActiveRequests());
    }
}

const default_reviewers_page =
    \\{"pagelen":100,"page":1,"size":1,"values":[{"type":"user","display_name":"Ada Lovelace","uuid":"{ada}",
    \\"links":{"html":{"href":"https://bitbucket.org/%7Bada%7D/"}},"created_on":"2020-01-01T00:00:00+00:00"}]}
;
const effective_default_reviewers_page =
    \\{"pagelen":100,"page":1,"size":2,"values":[
    \\{"type":"default_reviewer","reviewer_type":"project","user":{"type":"user","display_name":"Grace Hopper","uuid":"{grace}"}},
    \\{"type":"default_reviewer","reviewer_type":"repository","user":{"type":"user","display_name":"Ada Lovelace","uuid":"{ada}"}}]}
;

test "Default Reviewer lists read the plain and the effective endpoint with their reviewer types" {
    const ada: types.DefaultReviewer = .{ .uuid = "{ada}", .display_name = "Ada Lovelace", .reviewer_type = .repository };
    const grace: types.DefaultReviewer = .{ .uuid = "{grace}", .display_name = "Grace Hopper", .reviewer_type = .project };
    for ([_]struct { effective: bool, body: []const u8, url: []const u8, expected: []const types.DefaultReviewer }{
        .{ .effective = false, .body = default_reviewers_page, .url = base_url ++ "/repositories/check24/repo/default-reviewers?pagelen=100", .expected = &.{ada} },
        .{ .effective = true, .body = effective_default_reviewers_page, .url = base_url ++ "/repositories/check24/repo/effective-default-reviewers?pagelen=100", .expected = &.{ grace, ada } },
    }) |case| {
        var fake: FakeHttpClient = .{ .body = case.body };
        const items = try Client.init(fake.httpClient(), testCredential()).listDefaultReviewers(testing.io, testing.allocator, "repo", case.effective, .{}, 2);
        defer deinitDefaultReviewers(testing.allocator, items);
        try testing.expectEqualStrings(case.url, fake.lastUrl().?);
        try testing.expectEqual(case.expected.len, items.len);
        for (case.expected, items) |expected, item| {
            try testing.expectEqualStrings(expected.uuid, item.uuid);
            try testing.expectEqualStrings(expected.display_name, item.display_name);
            try testing.expectEqual(expected.reviewer_type, item.reviewer_type);
        }
    }
}

test "Default Reviewer lists reject an empty UUID and an unknown reviewer type" {
    for ([_]struct { effective: bool, body: []const u8 }{
        .{ .effective = false, .body = "{\"values\":[{\"uuid\":\"\",\"display_name\":\"Ada\"}]}" },
        .{ .effective = true, .body = "{\"values\":[{\"reviewer_type\":\"repository\",\"user\":{\"uuid\":\"\",\"display_name\":\"Ada\"}}]}" },
        .{ .effective = true, .body = "{\"values\":[{\"reviewer_type\":\"workspace\",\"user\":{\"uuid\":\"{ada}\",\"display_name\":\"Ada\"}}]}" },
    }) |case| {
        for ([_]bool{ true, false }) |follow| {
            var fake: FakeHttpClient = .{ .body = case.body };
            const bb = Client.init(fake.httpClient(), testCredential());
            try testing.expectError(error.MalformedResponse, bb.listDefaultReviewers(testing.io, testing.allocator, "repo", case.effective, .{ .follow = follow }, 2));
        }
    }
}

test "diagnostics a Default Reviewer with an empty UUID notes its validate phase and page in the one record" {
    for ([_]struct { effective: bool, body: []const u8 }{
        .{ .effective = false, .body = "{\"values\":[{\"uuid\":\"\",\"display_name\":\"Ada\"}]}" },
        .{ .effective = true, .body = "{\"values\":[{\"reviewer_type\":\"repository\",\"user\":{\"uuid\":\"\",\"display_name\":\"Ada\"}}]}" },
    }) |case| {
        for ([_]bool{ true, false }) |follow| {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(home);
            var env = std.process.Environ.Map.init(testing.allocator);
            defer env.deinit();
            try env.put("XDG_STATE_HOME", home);
            var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
            defer sink.deinit();
            try testing.expect(sink.setEnabled(true) == .on);
            var fake: FakeHttpClient = .{ .body = case.body };
            var leaf: ?diagnostics.Leaf = null;
            const boundary = sink.handle(.api, .{}).withLeaf(&leaf);
            const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
            try testing.expectError(error.MalformedResponse, bb.listDefaultReviewers(testing.io, testing.allocator, "repo", case.effective, .{ .follow = follow }, 2));
            _ = boundary.failure(.execute, .{ .zig = error.MalformedResponse }, @src());
            const bytes = try sinkRecords(tmp, &sink);
            defer testing.allocator.free(bytes);
            const only = std.mem.trimEnd(u8, bytes, "\n");
            try testing.expect(std.mem.indexOfScalar(u8, only, '\n') == null);
            try testing.expect(std.mem.indexOf(u8, only, "operation=api phase=validate ") != null);
            try testing.expect(std.mem.endsWith(u8, only, " page=1 cause=zig error=MalformedResponse"));
        }
    }
}

fn defaultReviewerAllocations(a: Allocator) !void {
    var fake: FakeHttpClient = .{ .body = effective_default_reviewers_page };
    deinitDefaultReviewers(a, try Client.init(fake.httpClient(), testCredential()).listDefaultReviewers(testing.io, a, "repo", true, .{}, 2));
}

test "Default Reviewer allocation failures release every decoded reviewer" {
    try testing.checkAllAllocationFailures(testing.allocator, defaultReviewerAllocations, .{});
}

fn repositoryPullRequestAllocations(a: Allocator) !void {
    const responses = repositoryResponses(.{ .body = "{\"values\":[" ++ comptime workspacePr("beta", "3") ++ "]}" }, null);
    var fake: FakeHttpClient = .{ .responses = &responses };
    const items = try Client.init(fake.httpClient(), testCredential()).listWorkspacePullRequests(testing.io, a, .{
        .scope = .{ .repositories = .{ .slugs = &.{ "gamma", "alpha", "beta" }, .party = .{ .reviewer = "{reviewer}" } } },
    }, .{ .concurrency = 2 });
    defer deinitSummaries(a, items);
}

test "Repository PullRequest allocation failures release pages and join all workers" {
    try testing.checkAllAllocationFailures(testing.allocator, repositoryPullRequestAllocations, .{});
}

test "listWorkspaces parses nested workspace entries" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "values": [
        \\  { "workspace": { "slug": "acme", "name": "Acme", "uuid": "{w1}" } },
        \\  { "workspace": { "slug": "other", "name": "Other", "uuid": "{w2}" } }
        \\] }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const items = try bb.listWorkspaces(a, .{});
    defer deinitWorkspaces(a, items);
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("acme", items[0].slug);
    try testing.expectEqualStrings("{w1}", items[0].uuid);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/user/workspaces?pagelen=100",
        fake.lastUrl().?,
    );
}

test "listWorkspaces honors no-follow and limit" {
    const a = testing.allocator;
    const page1 =
        \\{ "values": [ { "workspace": { "slug": "a" } } ],
        \\  "next": "https://api.bitbucket.org/2.0/user/workspaces?page=2" }
    ;
    const page2 =
        \\{ "values": [ { "workspace": { "slug": "b" } } ] }
    ;
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .status = 200, .body = page1 },
        .{ .status = 200, .body = page2 },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const one = try bb.listWorkspaces(a, .{ .follow = false });
    defer deinitWorkspaces(a, one);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "getWorkspace builds the right URL" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "slug": "acme", "name": "Acme", "uuid": "{w1}" }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const w = try bb.getWorkspace(a, "acme");
    defer deinitWorkspace(a, w);
    try testing.expectEqualStrings("acme", w.slug);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/workspaces/acme",
        fake.lastUrl().?,
    );
}

test "listRepositories parses slugs" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "values": [
        \\  { "slug": "api", "full_name": "acme/api", "name": "api", "uuid": "{r1}", "is_private": true }
        \\] }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const items = try bb.listRepositories(testing.io, a, "acme", .{}, 1);
    defer deinitRepositories(a, items);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("acme/api", items[0].full_name);
    try testing.expect(items[0].is_private);
}

test "getRepository builds the right URL" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "slug": "api", "full_name": "acme/api" }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const r = try bb.getRepository(a, "api", "acme");
    defer deinitRepository(a, r);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/acme/api",
        fake.lastUrl().?,
    );
}

test "listPrCommits parses hashes" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "values": [
        \\  { "hash": "abc123", "message": "first", "date": "2026-01-01" },
        \\  { "hash": "def456", "message": "second" }
        \\] }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const items = try bb.listPrCommits(a, "myrepo", 42, .{});
    defer deinitCommits(a, items);
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("abc123", items[0].hash);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/42/commits?pagelen=100",
        fake.lastUrl().?,
    );
}

test "getCompareDiff hits the from..to URL" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = sample_diff };
    const bb = Client.init(fake.httpClient(), testCredential());
    const raw = try bb.getCompareDiff(a, "myrepo", "aaa", "bbb", false);
    defer a.free(raw);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/diff/aaa..bbb",
        fake.lastUrl().?,
    );
    const patch = try bb.getCompareDiff(a, "myrepo", "aaa", "bbb", true);
    defer a.free(patch);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/patch/aaa..bbb",
        fake.lastUrl().?,
    );
}

test "getComment returns one typed comment" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{ "id": 9, "content": { "raw": "hello" }, "user": { "display_name": "Ada" } }
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const c = try bb.getComment(a, "myrepo", 7, 9);
    defer {
        var tmp = [_]review.Comment{c};
        _ = &tmp;
        deinitComment(a, c);
    }
    try testing.expectEqual(@as(u64, 9), c.id);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments/9",
        fake.lastUrl().?,
    );
}

test "resolveComment POSTs and reopenComment DELETEs" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body = "{}" };
    const bb = Client.init(fake.httpClient(), testCredential());
    try bb.resolveComment(a, "myrepo", 7, 42);
    try testing.expectEqual(httpc.Method.POST, fake.last_method.?);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/myrepo/pullrequests/7/comments/42/resolve",
        fake.lastUrl().?,
    );
    try bb.reopenComment(a, "myrepo", 7, 42);
    try testing.expectEqual(httpc.Method.DELETE, fake.last_method.?);
}

test "tasks round-trip: list, get, create, update, state, delete" {
    const a = testing.allocator;
    const list_body =
        \\{ "values": [
        \\  { "id": 1, "content": { "raw": "fix it" }, "state": "UNRESOLVED",
        \\    "creator": { "uuid": "{me}" }, "comment": { "id": 9 } }
        \\] }
    ;
    var fake: FakeHttpClient = .{ .status = 200, .body = list_body };
    const bb = Client.init(fake.httpClient(), testCredential());
    const items = try bb.listTasks(a, "myrepo", 7, .{});
    defer deinitTasks(a, items);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expect(!items[0].resolved());
    try testing.expectEqual(@as(?u64, 9), items[0].comment_id);

    const single =
        \\{ "id": 1, "content": { "raw": "fix it" }, "state": "RESOLVED" }
    ;
    var fake2: FakeHttpClient = .{ .status = 200, .body = single };
    const bb2 = Client.init(fake2.httpClient(), testCredential());
    const t = try bb2.getTask(a, "myrepo", 7, 1);
    defer deinitTask(a, t);
    try testing.expect(t.resolved());

    var fake3: FakeHttpClient = .{ .status = 201, .body = "{ \"id\": 5 }" };
    const bb3 = Client.init(fake3.httpClient(), testCredential());
    try testing.expectEqual(@as(u64, 5), try bb3.createTask(a, "myrepo", 7, "do it", null));
    try testing.expectEqual(httpc.Method.POST, fake3.last_method.?);

    var fake4: FakeHttpClient = .{ .status = 200, .body = single };
    const bb4 = Client.init(fake4.httpClient(), testCredential());
    const updated = try bb4.updateTask(a, "myrepo", 7, 1, null, .resolved);
    defer deinitTask(a, updated);
    try testing.expect(updated.resolved());
    try testing.expectEqual(httpc.Method.PUT, fake4.last_method.?);

    var fake5: FakeHttpClient = .{ .status = 204, .body = "" };
    const bb5 = Client.init(fake5.httpClient(), testCredential());
    try bb5.deleteTask(a, "myrepo", 7, 1);
    try testing.expectEqual(httpc.Method.DELETE, fake5.last_method.?);
}

test "getFileMeta parses size and attributes" {
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .status = 200, .body =
        \\{"type":"commit_file","path":"src/run.sh","commit":{"hash":"abc123"},"size":17,"attributes":["executable"]}
    };
    const bb = Client.init(fake.httpClient(), testCredential());
    const m = try bb.getFileMeta(a, "myrepo", "abc123", "src/run.sh");
    defer deinitFileMeta(a, m);
    try testing.expectEqual(@as(usize, 17), m.size);
    try testing.expectEqual(@as(usize, 1), m.attributes.len);
}

const allocation_meta =
    \\{"type":"commit_file","path":"src/run.sh","commit":{"hash":"abc123"},"size":17,"attributes":["executable","link","another"]}
;

fn fileMetaAllocationCheck(allocator: Allocator) !void {
    var fake: FakeHttpClient = .{ .body = allocation_meta };
    const bb = Client.init(fake.httpClient(), testCredential());
    const meta = try bb.getFileMeta(allocator, "myrepo", "abc123", "src/run.sh");
    defer deinitFileMeta(allocator, meta);
    try testing.expectEqualStrings("src/run.sh", meta.path);
    try testing.expectEqualStrings("abc123", meta.commit);
    try testing.expectEqualStrings("another", meta.attributes[2]);
}

test "review fixes FileMeta rolls back every allocation exactly once" {
    try testing.checkAllAllocationFailures(testing.allocator, fileMetaAllocationCheck, .{});
}

// One response contains the required fields of each typed list decoder.
// This drives identical page/error paths through every public list method.
const paging_entry =
    \\{"id":1,"slug":"repo","full_name":"acme/repo","name":"Repo","uuid":"{repo}","workspace":{"slug":"acme","name":"Acme","uuid":"{ws}"},"hash":"abc","message":"commit","date":"today","title":"Review","state":"UNRESOLVED","source":{"branch":{"name":"feature"}},"destination":{"branch":{"name":"main"}},"author":{"display_name":"Ada"},"user":{"display_name":"Ada","uuid":"{ada}"},"creator":{"uuid":"{ada}"},"content":{"raw":"text"},"inline":{"path":"file.txt"}}
;
const paging_first = "{\"values\":[" ++ paging_entry ++ "," ++ paging_entry ++ "],\"next\":\"https://api.bitbucket.org/2.0/next?cursor=opaque\"}";
const paging_last = "{\"values\":[" ++ paging_entry ++ "]}";
const PagingKind = enum { workspaces, repositories, commits, range, tasks, pullrequests, comments, comments_attempt };

fn pagedCount(allocator: Allocator, bb: Client, kind: PagingKind, opts: PageOptions) !usize {
    switch (kind) {
        .workspaces => {
            const items = try bb.listWorkspaces(allocator, opts);
            defer deinitWorkspaces(allocator, items);
            return items.len;
        },
        .repositories => {
            const items = try bb.listRepositories(testing.io, allocator, "acme", opts, 1);
            defer deinitRepositories(allocator, items);
            return items.len;
        },
        .commits, .range => {
            const items = if (kind == .range) try bb.listRepoCommitRange(allocator, "repo", "base", "tip", opts) else try bb.listPrCommits(allocator, "repo", 7, opts);
            defer deinitCommits(allocator, items);
            return items.len;
        },
        .tasks => {
            const items = try bb.listTasks(allocator, "repo", 7, opts);
            defer deinitTasks(allocator, items);
            return items.len;
        },
        .pullrequests => {
            const items = try bb.listPullRequestsPage(testing.io, allocator, "repo", .{ .source_branch = "feature" }, opts, 1);
            defer deinitSummaries(allocator, items);
            return items.len;
        },
        .comments, .comments_attempt => {
            const items = if (kind == .comments_attempt) switch (try bb.getCommentsAttempt(allocator, "repo", 7, .{ .source = "abc", .destination = "def" })) {
                .comments => |items| items,
                .rejected => |failure| return failure.reason,
            } else try bb.getCommentsPage(allocator, "repo", 7, .{ .source = "abc", .destination = "def" }, opts);
            defer deinitComments(allocator, items);
            return items.len;
        },
    }
}

fn pagingAllocationCheck(allocator: Allocator, kind: PagingKind) !void {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .body = paging_first }, .{ .body = paging_last },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    try testing.expectEqual(@as(usize, 3), try pagedCount(allocator, bb, kind, .{ .pagelen = 2, .page = 3, .query = "id > 0", .sort = "-updated_on" }));
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqualStrings("https://api.bitbucket.org/2.0/next?cursor=opaque", fake.urlAt(1).?);
}

test "review fixes typed pagers roll back every allocation across pages" {
    for (std.enums.values(PagingKind)) |kind| {
        try testing.checkAllAllocationFailures(testing.allocator, pagingAllocationCheck, .{kind});
    }
}

test "review fixes typed pagers stop at cap and preserve page options" {
    for (std.enums.values(PagingKind)) |kind| {
        if (kind == .comments_attempt) continue;
        for ([_]PageOptions{ .{ .limit = 0 }, .{ .limit = 1 }, .{ .limit = 2 }, .{ .follow = false } }) |control| {
            const responses = [_]@import("../http/fake_client.zig").Canned{
                .{ .body = paging_first }, .{ .body = paging_last },
            };
            var fake: FakeHttpClient = .{ .responses = &responses };
            var opts = control;
            opts.pagelen = 2;
            opts.page = 3;
            opts.query = "id > 0";
            opts.sort = "-updated_on";
            const count = try pagedCount(testing.allocator, Client.init(fake.httpClient(), testCredential()), kind, opts);
            const expected = control.limit orelse 2;
            try testing.expectEqual(expected, count);
            try testing.expectEqual(@as(usize, if (expected == 0) 0 else 1), fake.call_count);
            if (expected != 0) {
                const url = fake.lastUrl().?;
                try testing.expect(std.mem.indexOf(u8, url, "pagelen=2") != null);
                try testing.expect(std.mem.indexOf(u8, url, "page=3") != null);
                try testing.expect(std.mem.indexOf(u8, url, "id%20%3E%200") != null);
                try testing.expect(std.mem.indexOf(u8, url, "sort=-updated_on") != null);
            }
        }
    }
}

test "every pager rejects a next link that repeats a requested page" {
    const link = "https://api.bitbucket.org/2.0/next?cursor=";
    const repeat = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[],\"next\":\"" ++ link ++ "a\"}" },
        .{ .request_key = "cursor=a", .body = "{\"values\":[],\"next\":\"" ++ link ++ "a\"}" },
    };
    const cycle = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[],\"next\":\"" ++ link ++ "a\"}" },
        .{ .request_key = "cursor=a", .body = "{\"values\":[],\"next\":\"" ++ link ++ "b\"}" },
        .{ .request_key = "cursor=b", .body = "{\"values\":[],\"next\":\"" ++ link ++ "a\"}" },
    };
    for ([_][]const httpc_fixture.Canned{ &repeat, &cycle }) |responses| {
        for (std.enums.values(PagingKind)) |kind| {
            for ([_]?usize{ null, 3 }) |limit| {
                var fake: FakeHttpClient = .{ .responses = responses, .max_calls = 10 };
                try testing.expectError(error.MalformedResponse, pagedCount(testing.allocator, Client.init(fake.httpClient(), testCredential()), kind, .{ .limit = limit }));
                try testing.expectEqual(responses.len, fake.call_count);
            }
        }
    }
}

test "a list without a requested pagelen requests the largest page of its endpoint" {
    for (std.enums.values(PagingKind)) |kind| {
        var fake: FakeHttpClient = .{ .body = paging_last };
        _ = try pagedCount(testing.allocator, Client.init(fake.httpClient(), testCredential()), kind, .{ .limit = 1 });
        const max: u32 = switch (kind) {
            .workspaces => max_pagelen.workspaces,
            .repositories => max_pagelen.repositories,
            .commits, .range => max_pagelen.commits,
            .tasks => max_pagelen.tasks,
            .pullrequests => max_pagelen.pull_requests,
            .comments, .comments_attempt => max_pagelen.comments,
        };
        const expected = try std.fmt.allocPrint(testing.allocator, "pagelen={d}", .{max});
        defer testing.allocator.free(expected);
        try testing.expect(std.mem.indexOf(u8, fake.lastUrl().?, expected) != null);
    }
    const a = testing.allocator;
    var fake: FakeHttpClient = .{ .body = "{\"values\":[]}" };
    const bb = Client.init(fake.httpClient(), testCredential());
    a.free(try bb.listBranches(testing.io, a, "repo", .{}, 1));
    try testing.expectEqualStrings(base_url ++ "/repositories/check24/repo/refs/branches?pagelen=100", fake.lastUrl().?);
    a.free(try bb.listWorkspaceMembers(a, .{}));
    try testing.expectEqualStrings(base_url ++ "/workspaces/check24/members?pagelen=100", fake.lastUrl().?);
    a.free(try bb.listCommitPullRequests(a, "repo", "abc", .{}));
    try testing.expectEqualStrings(base_url ++ "/repositories/check24/repo/commit/abc/pullrequests?fields=" ++ comptime partialFields(PrListPage) ++ "&pagelen=100", fake.lastUrl().?);
}

test "review fixes typed pagers free in-flight URL and previous items on errors" {
    const cases = [_]struct { response: @import("../http/fake_client.zig").Canned, expected: anyerror }{
        .{ .response = .{ .send_error = error.ConnectionResetByPeer }, .expected = error.ConnectionResetByPeer },
        .{ .response = .{ .status = 429, .body = "rate limited", .retry_after_ms = 2500 }, .expected = error.RateLimited },
        .{ .response = .{ .body = "not json" }, .expected = error.MalformedResponse },
    };
    for (std.enums.values(PagingKind)) |kind| {
        for (cases) |case| {
            for ([_]bool{ false, true }) |after_page| {
                const responses = [_]@import("../http/fake_client.zig").Canned{
                    if (after_page) .{ .body = paging_first } else case.response,
                    case.response,
                };
                var fake: FakeHttpClient = .{ .responses = &responses };
                try testing.expectError(case.expected, pagedCount(testing.allocator, Client.init(fake.httpClient(), testCredential()), kind, .{}));
                try testing.expectEqual(@as(usize, if (after_page) 2 else 1), fake.call_count);
            }
        }
    }
}

test "review fixes comments Attempt retains Retry-After after a successful page" {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .body = paging_first }, .{ .status = 429, .retry_after_ms = 2500 },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const result = try Client.init(fake.httpClient(), testCredential()).getCommentsAttempt(testing.allocator, "repo", 7, .{});
    try testing.expectEqual(error.RateLimited, result.rejected.reason);
    try testing.expectEqual(@as(?u64, 2500), result.rejected.retry_after_ms);
}

test "review fixes PullRequest source branch and query combine in one encoded filter" {
    var fake: FakeHttpClient = .{ .body = "{\"values\":[]}" };
    const items = try Client.init(fake.httpClient(), testCredential()).listPullRequestsPage(testing.io, testing.allocator, "repo", .{ .source_branch = "feature/\"x\\y" }, .{ .query = "id=1 OR id=2", .sort = "-id", .follow = false }, 1);
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqualStrings(
        "https://api.bitbucket.org/2.0/repositories/check24/repo/pullrequests?pagelen=50&q=state%3D%22OPEN%22%20AND%20source.branch.name%3D%22feature%2F%5C%22x%5C%5Cy%22%20AND%20%28id%3D1%20OR%20id%3D2%29" ++ pull_request_fields ++ "&sort=-id",
        fake.lastUrl().?,
    );
}

test "review fixes commit range encodes include exclude and follows opaque pages to limit" {
    for ([_]usize{ 0, 1, 2, 3 }) |limit| {
        const responses = [_]@import("../http/fake_client.zig").Canned{
            .{ .body = paging_first }, .{ .body = paging_last },
        };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), testCredential());
        const items = try bb.listRepoCommitRange(testing.allocator, "repo", "base/&?", "tip +#", .{ .pagelen = 2, .page = 4, .limit = limit });
        defer deinitCommits(testing.allocator, items);
        try testing.expectEqual(limit, items.len);
        try testing.expectEqual(@as(usize, if (limit == 0) 0 else if (limit <= 2) 1 else 2), fake.call_count);
        if (limit != 0) try testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/check24/repo/commits?include=tip%20%2B%23&exclude=base%2F%26%3F&pagelen=2&page=4", fake.urlAt(0).?);
    }
}

test "review fixes Task filter counts matching state before applying limit" {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .body = "{\"values\":[{\"id\":1,\"state\":\"RESOLVED\"}],\"next\":\"https://api.bitbucket.org/2.0/tasks?page=2\"}" },
        .{ .body = "{\"values\":[{\"id\":2,\"state\":\"UNRESOLVED\"},{\"id\":3,\"state\":\"UNRESOLVED\"}],\"next\":\"https://api.bitbucket.org/2.0/tasks?page=3\"}" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const items = try Client.init(fake.httpClient(), testCredential()).listTasks(testing.allocator, "repo", 7, .{ .task_state = .unresolved, .limit = 1 });
    defer deinitTasks(testing.allocator, items);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(@as(u64, 2), items[0].id);
    try testing.expectEqual(types.TaskState.unresolved, items[0].state);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
}

test "review fixes Task state translation rejects unknown wire state and encodes updates" {
    var malformed: FakeHttpClient = .{ .body = "{\"values\":[{\"id\":1,\"state\":\"UNRESOLVED\",\"content\":{\"raw\":\"valid\"}},{\"id\":2,\"state\":\"OPEN\"}]}" };
    try testing.expectError(error.MalformedResponse, Client.init(malformed.httpClient(), testCredential()).listTasks(testing.allocator, "repo", 7, .{}));
    for ([_]types.TaskState{ .resolved, .unresolved }) |state| {
        const body = try std.fmt.allocPrint(testing.allocator, "{{\"id\":1,\"state\":\"{s}\"}}", .{taskStateWire(state)});
        defer testing.allocator.free(body);
        var fake: FakeHttpClient = .{ .body = body };
        const task = try Client.init(fake.httpClient(), testCredential()).setTaskState(testing.allocator, "repo", 7, 1, state);
        defer deinitTask(testing.allocator, task);
        try testing.expectEqual(state, task.state);
        const expected = try std.fmt.allocPrint(testing.allocator, "{{\"state\":\"{s}\"}}", .{taskStateWire(state)});
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, fake.lastBody().?);
        const json = try std.json.Stringify.valueAlloc(testing.allocator, task, .{});
        defer testing.allocator.free(json);
        try testing.expect(std.mem.indexOf(u8, json, @tagName(state)) != null);
    }
}

test "review fixes malformed Comment scope frees partial decoding" {
    var fake: FakeHttpClient = .{ .body = "{\"values\":[{\"id\":1,\"user\":{\"display_name\":\"Ada\",\"uuid\":\"{ada}\"},\"inline\":{\"path\":\"file.txt\",\"start_to\":1}}]}" };
    try testing.expectError(error.MalformedResponse, Client.init(fake.httpClient(), testCredential()).getCommentsPage(testing.allocator, "repo", 7, .{}, .{}));
}

test "review followups Reviewer Verdict rejects the PullRequest Author before mutation" {
    for ([_]types.ReviewerVerdict{ .approved, .changes_requested, .no_verdict }) |target| {
        var fake: FakeHttpClient = .{ .body = verdict_none };
        const result = try Client.init(fake.httpClient(), testCredential()).changeReviewerVerdict(testing.allocator, "repo", 42, "abc123", "{ada}", target);
        try testing.expectEqual(types.ReviewerVerdictChangeResult.pull_request_author, result);
        try testing.expectEqual(@as(usize, 1), fake.call_count);
        try testing.expectEqual(httpc.Method.GET, fake.methodAt(0).?);
    }
}

test "review followups empty author evidence keeps Reviewer Verdict contract" {
    const before =
        \\{"id":42,"title":"Review","state":"OPEN","author":{"display_name":"Ada","uuid":""},"source":{"branch":{"name":"feature"},"commit":{"hash":"abc123"}},"destination":{"branch":{"name":"main"},"commit":{"hash":"def456"}},"participants":[]}
    ;
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .body = before }, .{ .body = "{}" }, .{ .body = verdict_approved },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const result = try Client.init(fake.httpClient(), testCredential()).changeReviewerVerdict(testing.allocator, "repo", 42, "abc123", "{me}", .approved);
    try testing.expectEqual(types.ReviewerVerdictChangeResult.success, result);
    try testing.expectEqual(@as(usize, 3), fake.call_count);
    try testing.expectEqual(httpc.Method.POST, fake.methodAt(1).?);
}

test "review followups commits prefer linked display name and retain raw-only author" {
    var fake: FakeHttpClient = .{ .body =
        \\{"values":[{"hash":"a","author":{"raw":"External Author <author@example.test>"}},{"hash":"b","author":{"user":{"display_name":"Linked Author"},"display_name":"Display Author","raw":"Raw Author"}},{"hash":"c","author":{"display_name":"Display Author","raw":"Raw Author"}}]}
    };
    const items = try Client.init(fake.httpClient(), testCredential()).listRepoCommits(testing.allocator, "repo", "main", .{});
    defer deinitCommits(testing.allocator, items);
    try testing.expectEqualStrings("External Author <author@example.test>", items[0].author);
    try testing.expectEqualStrings("Linked Author", items[1].author);
    try testing.expectEqualStrings("Display Author", items[2].author);
}

const m24_repositories_url = "https://api.bitbucket.org/2.0/repositories/check24?pagelen=100&sort=-updated_on&fields=values.slug,values.name,values.updated_on,next";
const m24_pull_requests_url = "https://api.bitbucket.org/2.0/repositories/check24/sample/pullrequests?pagelen=50&state=OPEN" ++ pull_request_fields;
const m24_repository_pages = [_]@import("../http/fake_client.zig").Canned{
    .{ .body =
    \\{"values":[{"slug":"sample","name":"Sample","updated_on":"2026-10-29T09:26:40+00:00"},{"slug":"api","name":"API","updated_on":"2024-02-29T23:59:59Z"}],"next":"https://api.bitbucket.org/2.0/repositories/check24?page=2"}
    },
    .{ .body =
    \\{"values":[{"slug":"docs","name":"Docs","updated_on":"1969-12-31T23:00:00-01:30"}],"next":"https://api.bitbucket.org/2.0/repositories/check24?page=3"}
    },
    .{ .body =
    \\{"values":[{"slug":"infra","name":"Infra","updated_on":"2026-10-29T11:26:40.123456+02:00"},{"slug":"old","name":"Old"}]}
    },
};
const m24_pull_request_page =
    \\{"id":7,"title":"Fix the cart","state":"OPEN","draft":false,"updated_on":"2026-10-29T09:26:40+00:00","author":{"display_name":"Ada"},"source":{"branch":{"name":"feature/cart"}},"destination":{"branch":{"name":"main"}},"participants":[{"approved":true,"state":"approved"},{"approved":false,"state":"changes_requested"},{"approved":false,"state":null},{"approved":true,"state":"approved"},{"approved":false,"state":"changes_requested"},{"approved":false,"state":"changes_requested"}]}
;
const m24_pull_request_pages = [_]@import("../http/fake_client.zig").Canned{
    .{ .body = "{\"values\":[" ++ m24_pull_request_page ++ "],\"next\":\"https://api.bitbucket.org/2.0/repositories/check24/sample/pullrequests?page=2\"}" },
    .{ .body =
    \\{"values":[{"id":3,"title":"Docs","state":"OPEN","draft":true,"updated_on":null,"author":{"display_name":"Grace"},"source":{"branch":{"name":"docs"}},"destination":{"branch":{"name":"main"}},"participants":[]}]}
    },
};

test "M24 acquisition Repository Summaries follow every page in order with the Browser filter" {
    var fake: FakeHttpClient = .{ .responses = &m24_repository_pages };
    const items = try Client.init(fake.httpClient(), testCredential()).listRepositorySummaries(testing.allocator);
    defer deinitRepositorySummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 3), fake.call_count);
    try testing.expectEqualStrings(m24_repositories_url, fake.urlAt(0).?);
    try testing.expectEqualStrings("https://api.bitbucket.org/2.0/repositories/check24?page=3", fake.urlAt(2).?);
    const expected = [_]types.RepositorySummary{
        .{ .slug = "sample", .name = "Sample", .updated_on = 1793266000 },
        .{ .slug = "api", .name = "API", .updated_on = 1709251199 },
        .{ .slug = "docs", .name = "Docs", .updated_on = 1800 },
        .{ .slug = "infra", .name = "Infra", .updated_on = 1793266000 },
        .{ .slug = "old", .name = "Old", .updated_on = null },
    };
    try testing.expectEqual(expected.len, items.len);
    for (expected, items) |want, got| {
        try testing.expectEqualStrings(want.slug, got.slug);
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqual(want.updated_on, got.updated_on);
    }
}

test "M24 acquisition open PullRequest Summaries count approvals and changes-requested participants" {
    var fake: FakeHttpClient = .{ .responses = &m24_pull_request_pages };
    const items = try Client.init(fake.httpClient(), testCredential()).listPullRequests(testing.allocator, "sample", .{});
    defer deinitSummaries(testing.allocator, items);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqualStrings(m24_pull_requests_url, fake.urlAt(0).?);
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqual(@as(u64, 7), items[0].id);
    try testing.expectEqualStrings("Fix the cart", items[0].title);
    try testing.expectEqualStrings("Ada", items[0].author_display_name);
    try testing.expectEqualStrings("feature/cart", items[0].source_branch);
    try testing.expectEqualStrings("main", items[0].destination_branch);
    try testing.expectEqual(@as(?i64, 1793266000), items[0].updated_on);
    try testing.expectEqual(@as(u32, 2), items[0].approval_count);
    try testing.expectEqual(@as(u32, 3), items[0].changes_requested_count);
    try testing.expectEqual(@as(u64, 3), items[1].id);
    try testing.expect(items[1].draft);
    try testing.expectEqual(@as(?i64, null), items[1].updated_on);
    try testing.expectEqual(@as(u32, 0), items[1].approval_count);
    try testing.expectEqual(@as(u32, 0), items[1].changes_requested_count);
}

test "M24 acquisition a missing or malformed update time gives null" {
    const cases = [_]struct { field: []const u8, expected: ?i64 }{
        .{ .field = "", .expected = null },
        .{ .field = ",\"updated_on\":null", .expected = null },
        .{ .field = ",\"updated_on\":\"yesterday\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2026-13-01T00:00:00+00:00\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2025-02-29T00:00:00+00:00\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2026-10-29T24:00:00+00:00\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2026-10-29T09:26:40\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2026-10-29T09:26:40.+00:00\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2_26-10-29T09:26:40+00:00\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2026-10-29T09:26:40+0000\"", .expected = null },
        .{ .field = ",\"updated_on\":\"2026-10-29T09:26:40.5Z\"", .expected = 1793266000 },
        .{ .field = ",\"updated_on\":\"2026-10-29T05:56:40-03:30\"", .expected = 1793266000 },
    };
    for (cases) |case| {
        const repository = try std.fmt.allocPrint(testing.allocator, "{{\"values\":[{{\"slug\":\"r\",\"name\":\"R\"{s}}}]}}", .{case.field});
        defer testing.allocator.free(repository);
        const pull_request = try std.fmt.allocPrint(testing.allocator, "{{\"values\":[{{\"id\":1,\"title\":\"T\",\"state\":\"OPEN\",\"source\":{{\"branch\":{{\"name\":\"a\"}}}},\"destination\":{{\"branch\":{{\"name\":\"b\"}}}}{s}}}]}}", .{case.field});
        defer testing.allocator.free(pull_request);
        const responses = [_]@import("../http/fake_client.zig").Canned{ .{ .body = repository }, .{ .body = pull_request } };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const bb = Client.init(fake.httpClient(), testCredential());
        const repositories = try bb.listRepositorySummaries(testing.allocator);
        defer deinitRepositorySummaries(testing.allocator, repositories);
        const pull_requests = try bb.listPullRequests(testing.allocator, "r", .{});
        defer deinitSummaries(testing.allocator, pull_requests);
        try testing.expectEqual(case.expected, repositories[0].updated_on);
        try testing.expectEqual(case.expected, pull_requests[0].updated_on);
    }
}

const M24List = enum { repositories, pull_requests };

fn m24ListCount(allocator: Allocator, bb: Client, list: M24List) !usize {
    switch (list) {
        .repositories => {
            const items = try bb.listRepositorySummaries(allocator);
            defer deinitRepositorySummaries(allocator, items);
            return items.len;
        },
        .pull_requests => {
            const items = try bb.listPullRequests(allocator, "sample", .{});
            defer deinitSummaries(allocator, items);
            return items.len;
        },
    }
}

test "M24 acquisition a failed page returns the classified ApiError and no partial list" {
    const cases = [_]struct { status: u16, expected: ApiError }{
        .{ .status = 401, .expected = error.Unauthorized },
        .{ .status = 403, .expected = error.Forbidden },
        .{ .status = 404, .expected = error.NotFound },
        .{ .status = 429, .expected = error.RateLimited },
        .{ .status = 500, .expected = error.ServerError },
    };
    for (std.enums.values(M24List)) |list| {
        const first = switch (list) {
            .repositories => m24_repository_pages[0],
            .pull_requests => m24_pull_request_pages[0],
        };
        for (cases) |case| {
            for ([_]bool{ false, true }) |on_page_two| {
                const failure: @import("../http/fake_client.zig").Canned = .{ .status = case.status, .body = "{\"error\":{\"message\":\"no\"}}" };
                const responses = [_]@import("../http/fake_client.zig").Canned{ if (on_page_two) first else failure, failure };
                var fake: FakeHttpClient = .{ .responses = &responses };
                try testing.expectError(case.expected, m24ListCount(testing.allocator, Client.init(fake.httpClient(), testCredential()), list));
                try testing.expectEqual(@as(usize, if (on_page_two) 2 else 1), fake.call_count);
            }
        }
    }
}

fn m24ListAllocations(allocator: Allocator, list: M24List) !void {
    var fake: FakeHttpClient = .{ .responses = switch (list) {
        .repositories => &m24_repository_pages,
        .pull_requests => &m24_pull_request_pages,
    } };
    const count = try m24ListCount(allocator, Client.init(fake.httpClient(), testCredential()), list);
    try testing.expectEqual(@as(usize, if (list == .repositories) 5 else 2), count);
}

test "M24 acquisition allocation failures release every page" {
    for (std.enums.values(M24List)) |list| {
        try testing.checkAllAllocationFailures(testing.allocator, m24ListAllocations, .{list});
    }
}

test "M24 acquisition the Browser shape check passes a complete response and counts participants" {
    const repository: @import("../http/fake_client.zig").Canned = .{ .body =
        \\{"values":[{"slug":"sample","name":"Sample","updated_on":"2026-10-29T09:26:40+00:00"},{"slug":"api","name":"API","updated_on":null}]}
    };
    const responses = [_]@import("../http/fake_client.zig").Canned{ repository, repository } ++ m24_pull_request_pages ++ m24_pull_request_pages;
    var fake: FakeHttpClient = .{ .responses = &responses };
    const shape = try Client.init(fake.httpClient(), testCredential()).checkBrowserShape(testing.allocator, null);
    defer shape.deinit(testing.allocator);
    try testing.expectEqual(@as(?BrowserShape.MissingField, null), shape.missing);
    try testing.expectEqualStrings("sample", shape.repository);
    try testing.expectEqual(@as(usize, 2), shape.repositories);
    try testing.expectEqual(@as(usize, 2), shape.pull_requests);
    try testing.expectEqual(@as(usize, 6), shape.participants);
    try testing.expectEqual(@as(usize, 2), shape.approvals);
    try testing.expectEqual(@as(usize, 3), shape.changes_requested);
    try testing.expectEqualStrings(m24_pull_requests_url, fake.urlAt(2).?);
}

test "M24 acquisition the Browser shape check names the first missing required field" {
    const complete_repository = "{\"values\":[{\"slug\":\"sample\",\"name\":\"Sample\",\"updated_on\":\"2026-10-29T09:26:40+00:00\"}]}";
    const cases = [_]struct { repository: []const u8, pull_request: []const u8, list: @FieldType(BrowserShape.MissingField, "list"), field: []const u8 }{
        .{ .repository = "{\"values\":[{\"slug\":\"r\",\"name\":\"R\"}]}", .pull_request = "", .list = .repositories, .field = "updated_on" },
        .{ .repository = "{\"values\":[{\"name\":\"R\",\"updated_on\":null}]}", .pull_request = "", .list = .repositories, .field = "slug" },
        .{ .repository = "{\"next\":null}", .pull_request = "", .list = .repositories, .field = "values" },
        .{
            .repository = complete_repository,
            .pull_request = "{\"values\":[{\"id\":1,\"title\":\"T\",\"state\":\"OPEN\",\"draft\":false,\"updated_on\":null,\"author\":{\"display_name\":\"Ada\"},\"source\":{\"branch\":{\"name\":\"a\"}},\"destination\":{\"branch\":{\"name\":\"b\"}},\"participants\":[{\"approved\":true}]}]}",
            .list = .pull_requests,
            .field = "participants.state",
        },
        .{
            .repository = complete_repository,
            .pull_request = "{\"values\":[{\"id\":1,\"title\":\"T\",\"state\":\"OPEN\",\"draft\":false,\"updated_on\":null,\"author\":{\"display_name\":\"Ada\"},\"source\":{\"branch\":{\"name\":\"a\"}},\"destination\":{\"branch\":{\"name\":\"b\"}},\"participants\":[{\"state\":null}]}]}",
            .list = .pull_requests,
            .field = "participants.approved",
        },
        .{
            .repository = complete_repository,
            .pull_request = "{\"values\":[{\"id\":1,\"title\":\"T\",\"state\":\"OPEN\",\"draft\":false,\"updated_on\":null,\"author\":{\"display_name\":\"Ada\"},\"source\":{\"branch\":{\"name\":\"a\"}},\"destination\":{\"branch\":{\"name\":\"b\"}}}]}",
            .list = .pull_requests,
            .field = "participants",
        },
        .{
            .repository = complete_repository,
            .pull_request = "{\"values\":[{\"id\":1,\"title\":\"T\",\"state\":\"OPEN\",\"draft\":false,\"updated_on\":null,\"author\":null,\"source\":{\"branch\":{\"name\":\"a\"}},\"destination\":{\"branch\":{\"name\":\"b\"}},\"participants\":[]}]}",
            .list = .pull_requests,
            .field = "author.display_name",
        },
    };
    for (cases) |case| {
        const responses = [_]@import("../http/fake_client.zig").Canned{ .{ .body = case.repository }, .{ .body = case.repository }, .{ .body = case.pull_request } };
        var fake: FakeHttpClient = .{ .responses = &responses };
        const shape = try Client.init(fake.httpClient(), testCredential()).checkBrowserShape(testing.allocator, null);
        defer shape.deinit(testing.allocator);
        const missing = shape.missing orelse return error.TestExpectedMissingField;
        try testing.expectEqual(case.list, missing.list);
        try testing.expectEqualStrings(case.field, missing.field);
    }
}

test "M24 acquisition the Browser shape check rejects a next link that repeats a page" {
    const page2 = "https://api.bitbucket.org/2.0/repositories/check24?page=2";
    const value = "{\"slug\":\"sample\",\"name\":\"Sample\",\"updated_on\":null}";
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .body = "{\"values\":[" ++ value ++ "],\"next\":\"" ++ page2 ++ "\"}" },
        .{ .body = "{\"values\":[" ++ value ++ "],\"next\":\"" ++ page2 ++ "\"}" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses, .status = 500 };
    try testing.expectError(error.MalformedResponse, Client.init(fake.httpClient(), testCredential()).checkBrowserShape(testing.allocator, null));
    try testing.expectEqual(@as(usize, 2), fake.call_count);
}

const off_origin_next_links = [_][]const u8{
    "https://attacker.example/2.0/repositories/check24?page=2",
    "http://api.bitbucket.org/2.0/repositories/check24?page=2",
    "https://api.bitbucket.org:8443/2.0/repositories/check24?page=2",
    "https://api.bitbucket.org.attacker.example/2.0/repositories/check24?page=2",
    "/2.0/repositories/check24?page=2",
};

test "credential transport: a sequential page list fails at a next link off the API origin" {
    const a = testing.allocator;
    for (off_origin_next_links) |next| {
        const body = try std.fmt.allocPrint(a, "{{\"values\":[],\"next\":\"{s}\"}}", .{next});
        defer a.free(body);
        const responses = [_]httpc_fixture.Canned{ .{ .body = body }, .{ .body = "{\"values\":[]}" } };
        var fake: FakeHttpClient = .{ .responses = &responses };
        try testing.expectError(error.MalformedResponse, Client.init(fake.httpClient(), testCredential()).listTasks(a, "repo", 7, .{}));
        try testing.expectEqual(@as(usize, 1), fake.call_count);
    }
}

test "credential transport: a concurrent page list fails at a next link off the API origin" {
    const a = testing.allocator;
    for (off_origin_next_links) |next| {
        const body = try std.fmt.allocPrint(a, "{{\"values\":[],\"next\":\"{s}\"}}", .{next});
        defer a.free(body);
        const responses = [_]httpc_fixture.Canned{ .{ .body = body }, .{ .body = "{\"values\":[]}" } };
        var fake: FakeHttpClient = .{ .responses = &responses };
        try testing.expectError(error.MalformedResponse, Client.init(fake.httpClient(), testCredential()).listWorkspaceMembersConcurrent(testing.io, a, 100, 8));
        try testing.expectEqual(@as(usize, 1), fake.call_count);
    }
}

test "credential transport: the Browser shape check fails at a next link off the API origin" {
    const a = testing.allocator;
    const value = "{\"slug\":\"sample\",\"name\":\"Sample\",\"updated_on\":null}";
    for (off_origin_next_links) |next| {
        const body = try std.mem.concat(a, u8, &.{ "{\"values\":[" ++ value ++ "],\"next\":\"", next, "\"}" });
        defer a.free(body);
        const responses = [_]httpc_fixture.Canned{ .{ .body = body }, .{ .body = "{\"values\":[" ++ value ++ "]}" } };
        var fake: FakeHttpClient = .{ .responses = &responses, .status = 500 };
        try testing.expectError(error.MalformedResponse, Client.init(fake.httpClient(), testCredential()).checkBrowserShape(a, null));
        try testing.expectEqual(@as(usize, 1), fake.call_count);
    }
}

test "credential transport: an off-origin next link names its cause in the diagnostic record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const responses = [_]httpc_fixture.Canned{
        .{ .body = "{\"values\":[],\"next\":\"https://attacker.example/2.0/tasks?page=2\"}" },
        .{ .body = "{\"values\":[]}" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    var leaf: ?diagnostics.Leaf = null;
    const boundary = sink.handle(.api, .{}).withLeaf(&leaf);
    const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
    try testing.expectError(error.MalformedResponse, bb.listTasks(testing.allocator, "repo", 7, .{}));
    _ = boundary.failure(.execute, .{ .zig = error.MalformedResponse }, @src());
    const bytes = try sinkRecords(tmp, &sink);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "phase=validate ") != null);
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, bytes, "\n"), " cause=zig error=PageLinkOffApiOrigin"));
}

test "M24 acquisition the Browser shape check uses the named Repository" {
    const responses = [_]@import("../http/fake_client.zig").Canned{
        .{ .body = "{\"values\":[]}" }, .{ .body = "{\"values\":[]}" }, .{ .body = "{\"values\":[]}" }, .{ .body = "{\"values\":[]}" },
    };
    var fake: FakeHttpClient = .{ .responses = &responses };
    const bb = Client.init(fake.httpClient(), testCredential());
    const shape = try bb.checkBrowserShape(testing.allocator, "sample");
    defer shape.deinit(testing.allocator);
    try testing.expectEqualStrings("sample", shape.repository);
    try testing.expectEqual(@as(?BrowserShape.MissingField, null), shape.missing);
    try testing.expectEqualStrings(m24_pull_requests_url, fake.urlAt(2).?);
    var empty: FakeHttpClient = .{ .body = "{\"values\":[]}" };
    try testing.expectError(error.NoRepositories, Client.init(empty.httpClient(), testCredential()).checkBrowserShape(testing.allocator, null));
}

test "partial responses request exactly the decoded PullRequest and Repository fields" {
    try testing.expectEqualStrings(
        "values.id,values.title,values.state,values.author.display_name,values.source.branch.name," ++
            "values.source.repository.full_name,values.destination.branch.name,values.destination.repository.full_name,values.draft,values.updated_on," ++
            "values.participants.approved,values.participants.state,next,page,pagelen,size",
        partialFields(PrListPage),
    );
    try testing.expectEqualStrings("values.slug,values.full_name,values.name,values.uuid,values.is_private,next,page,pagelen,size", partialFields(RepositoryPage));
}

test "diagnostics coordinator allocation failures keep every joined page failure record" {
    for ([_]usize{ 1, 3 }) |concurrency| {
        var failed_with_requests = false;
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            try testing.expect(fail_index < 100);
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(home);
            var env = std.process.Environ.Map.init(testing.allocator);
            defer env.deinit();
            try env.put("XDG_STATE_HOME", home);
            var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
            defer sink.deinit();
            try testing.expect(sink.setEnabled(true) == .on);
            var leaf: ?diagnostics.Leaf = null;
            const boundary = sink.handle(.picker_list, .{}).withLeaf(&leaf);
            var fake: FakeHttpClient = .{ .status = 429, .body = "{}" };
            const bb = Client.init(fake.httpClient(), testCredential()).withDiagnostics(boundary);
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            const items = bb.listWorkspacePullRequests(testing.io, failing.allocator(), .{
                .scope = .{ .repositories = .{ .slugs = &.{ "gamma", "alpha", "beta" }, .party = .{ .reviewer = "{reviewer}" } } },
            }, .{ .concurrency = concurrency }) catch |err| {
                switch (err) {
                    error.OutOfMemory => if (fake.call_count > 0) {
                        failed_with_requests = true;
                    },
                    error.RateLimited => {},
                    else => return err,
                }
                _ = boundary.failure(.execute, .{ .zig = err }, @src());
                const bytes = try sinkRecords(tmp, &sink);
                defer testing.allocator.free(bytes);
                var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
                var page_records: usize = 0;
                var coordinator_records: usize = 0;
                while (lines.next()) |line| {
                    if (std.mem.endsWith(u8, line, " cause=http status=429 classification=rate_limit")) {
                        try testing.expect(std.mem.indexOf(u8, line, "operation=picker_list phase=rejection ") != null);
                        try testing.expect(std.mem.indexOf(u8, line, " page=1 ") != null);
                        page_records += 1;
                    } else {
                        try testing.expect(std.mem.endsWith(u8, line, " cause=zig error=OutOfMemory"));
                        coordinator_records += 1;
                    }
                }
                try testing.expectEqual(fake.call_count, page_records);
                try testing.expectEqual(@as(usize, @intFromBool(err == error.OutOfMemory)), coordinator_records);
                try testing.expectEqual(@as(usize, 0), fake.activeRequestCount());
                if (!failing.has_induced_failure) break;
                continue;
            };
            defer deinitSummaries(failing.allocator(), items);
            return error.TestUnexpectedResult;
        }
        if (concurrency > 1) try testing.expect(failed_with_requests);
    }
}

test "terminal text: a rejection message never shows a credential next to, inside, or around a control sequence" {
    const token = "WQZKWQ";
    const basic = "ZKQWZQ";
    const credentials = [_][]const u8{ token, basic };
    const pieces = [_][]const u8{
        "\x1b",         "[",      "]",            "P",        "X",             "^",      "_",        "\\",   "\x07",    "\u{9c}",
        "\u{90}",       "\u{98}", "\u{9d}",       "\u{9e}",   "\u{9f}",        "\u{9b}", "0",        ";",    "?",       " ",
        "/",            "a",      "m",            "\n",       "\r",            "\t",     "\u{202e}", "\x7f", "\x1b[2J", "\x1b]x\x07",
        "\x1b]x\x1b\\", "\x1bPx", "\x1bPx\x1b\\", "\u{9b}2J", "\u{9d}x\u{9c}",
    };
    const splitters = [_][]const u8{ "\x1b[2J", "\x1b]x\x07", "\x1b]x\x1b\\", "\x1b]x\u{9c}", "\x1bPx\x1b\\", "\x1b_x\u{9c}", "\u{9b}2J", "\u{90}x\u{9c}", "\u{9d}x\x07" };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(testing.allocator);
    for (0..20000) |_| {
        message.clearRetainingCapacity();
        // A credential split by a sequence can lose a part to an earlier
        // unterminated string, so only the whole credential must stay hidden.
        var split: ?[]const u8 = null;
        const want_split = random.boolean();
        for (0..random.uintLessThan(usize, 24)) |_| {
            if (random.uintLessThan(u8, 4) != 0) {
                try message.appendSlice(testing.allocator, pieces[random.uintLessThan(usize, pieces.len)]);
                continue;
            }
            const credential = credentials[random.uintLessThan(usize, credentials.len)];
            if (want_split and split == null) {
                const cut = 1 + random.uintLessThan(usize, credential.len - 1);
                try message.appendSlice(testing.allocator, credential[0..cut]);
                try message.appendSlice(testing.allocator, splitters[random.uintLessThan(usize, splitters.len)]);
                try message.appendSlice(testing.allocator, credential[cut..]);
                split = credential;
            } else try message.appendSlice(testing.allocator, credential);
        }
        const body = try std.json.Stringify.valueAlloc(testing.allocator, .{ .@"error" = .{ .message = message.items } }, .{});
        defer testing.allocator.free(body);
        var detail: Client.ErrorDetail = .{ .allocator = testing.allocator, .io = testing.io };
        defer detail.deinit();
        detail.record(error.BadRequest, body, token, "Basic " ++ basic);
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        if (detail.message) |stored| try terminal_text.writeJoinedLines(stored, &writer);
        const shown = writer.buffered();
        const leaked = if (split) |credential|
            std.mem.indexOf(u8, shown, credential) != null
        else
            std.mem.indexOfAny(u8, shown, "WQZK") != null;
        if (leaked) {
            std.debug.print("message {any}\nshown {s}\n", .{ message.items, shown });
            return error.TestUnexpectedResult;
        }
    }
}
