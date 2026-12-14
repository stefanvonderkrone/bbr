//! M33 re-highlight: a File that Storage admitted while its GrammarLibrary was not ready gets
//! its Spans in place when the GrammarLibrary becomes ready. The tests use a fake Highlighter
//! that reads a test-controlled ready set, so no GrammarLibrary takes part.

const std = @import("std");
const bbr = @import("bbr");
const presentation_mod = @import("presentation.zig");
const session_mod = @import("session.zig");
const file_enrichment = @import("file_enrichment.zig");
const BuiltInGrammar = @import("../highlight/grammar_match.zig").BuiltInGrammar;
const grammar_libraries = @import("../highlight/grammar_libraries.zig");

const Presentation = presentation_mod.Presentation;
const GrammarSet = bbr.highlight.GrammarSet;
const Span = bbr.highlight.Span;
const testing = std.testing;

fn grammars(list: []const BuiltInGrammar) GrammarSet {
    var set: GrammarSet = .initEmpty();
    for (list) |grammar| set.set(@intFromEnum(grammar));
    return set;
}

/// The host Grammar comes from the extension. A line "```<name>" injects the Grammar `<name>`
/// into the next line. A ready host gives a Span on line 1, and a ready injected Grammar gives a
/// Span on its line. Each Grammar that is not ready goes into `awaiting`.
const FakeHighlighter = struct {
    ready: GrammarSet = .initEmpty(),
    calls: usize = 0,
    passive_calls: usize = 0,

    fn highlighter(self: *FakeHighlighter) bbr.highlight.Highlighter {
        return .{ .ptr = self, .vtable = &.{ .highlight = highlight } };
    }

    fn highlight(ptr: *anyopaque, allocator: std.mem.Allocator, _: std.mem.Allocator, path: []const u8, content: []const u8, _: bbr.diagnostics.Handle, kind: bbr.highlight.RequestKind) anyerror!bbr.highlight.HighlightResult {
        const self: *FakeHighlighter = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (kind == .passive) self.passive_calls += 1;
        const host: BuiltInGrammar = if (std.mem.endsWith(u8, path, ".cpp"))
            .cpp
        else if (std.mem.endsWith(u8, path, ".md"))
            .markdown
        else
            return .{ .spans = &.{} };
        var awaiting: GrammarSet = .initEmpty();
        if (!self.ready.isSet(@intFromEnum(host))) {
            awaiting.set(@intFromEnum(host));
            return .{ .spans = &.{}, .awaiting = awaiting };
        }
        var spans: std.ArrayList(Span) = .empty;
        var lines = std.mem.splitScalar(u8, content, '\n');
        var number: u32 = 1;
        var injected: ?BuiltInGrammar = null;
        while (lines.next()) |line| : (number += 1) {
            if (injected) |grammar| {
                if (self.ready.isSet(@intFromEnum(grammar))) {
                    if (line.len > 0) try spans.append(allocator, .{ .line = number, .start = 0, .end = @intCast(line.len), .capture = .init(1, "function") });
                } else awaiting.set(@intFromEnum(grammar));
                injected = null;
            }
            if (number == 1 and line.len > 0) try spans.append(allocator, .{ .line = 1, .start = 0, .end = @intCast(@min(line.len, 3)), .capture = .init(0, "keyword") });
            if (std.mem.startsWith(u8, line, "```")) injected = std.meta.stringToEnum(BuiltInGrammar, line[3..]);
        }
        return .{ .spans = try spans.toOwnedSlice(allocator), .awaiting = awaiting };
    }
};

const TestFile = struct { path: []const u8, content: []const u8 };

const BlobSource = struct {
    files: []const TestFile,
    reads: usize = 0,

    fn source(self: *BlobSource) file_enrichment.BlobSource {
        return .{ .ptr = self, .read_fn = read };
    }

    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, _: []const u8, path: []const u8, _: bbr.diagnostics.Handle) anyerror![]u8 {
        const self: *BlobSource = @ptrCast(@alignCast(ptr));
        self.reads += 1;
        for (self.files) |file| if (std.mem.eql(u8, file.path, path)) return allocator.dupe(u8, file.content);
        return error.BlobNotFound;
    }
};

const key_repo = "repo";

fn reviewKey() !presentation_mod.OwnedReviewIdentity {
    return presentation_mod.OwnedReviewIdentity.init("workspace", key_repo, 1);
}

/// One modified File for each path, with `changed` changed Lines.
fn testSession(paths: []const []const u8, changed: usize) !*session_mod.Session {
    const session = try session_mod.create(testing.allocator);
    errdefer session.destroy();
    const a = session.arena.allocator();
    const pull_request: bbr.bitbucket.PullRequest = .{
        .id = 1,
        .title = "Re-highlight",
        .state = "OPEN",
        .author_display_name = "Reviewer",
        .source_branch = "feature",
        .destination_branch = "main",
        .source_commit = "source",
        .destination_commit = "destination",
    };
    session.source = .{ .remote = pull_request };
    session.header = .{
        .title = pull_request.title,
        .source_ref = pull_request.source_branch,
        .base_ref = pull_request.destination_branch,
        .source_commit = pull_request.source_commit,
        .base_commit = pull_request.destination_commit,
        .author = pull_request.author_display_name,
        .locator = key_repo,
        .source_label = "Bitbucket",
        .pull_request_id = pull_request.id,
    };
    var raw: std.ArrayList(u8) = .empty;
    for (paths) |path| {
        try raw.print(a, "diff --git a/{s} b/{s}\n--- a/{s}\n+++ b/{s}\n@@ -1,{d} +1,{d} @@\n", .{ path, path, path, path, changed, changed });
        for (0..changed) |line| try raw.print(a, "-old {d}\n", .{line});
        for (0..changed) |line| try raw.print(a, "+new {d}\n", .{line});
    }
    session.diff = try bbr.diff.parse(a, raw.items);
    try session.initializeEnrichment();
    return session;
}

const Harness = struct {
    state: Presentation,
    store: bbr.review.InMemoryStore,
    source: BlobSource,
    highlighter: FakeHighlighter = .{},

    /// `ready` is the ready set of the Presentation at startup and of the fake Highlighter.
    fn init(self: *Harness, files: []const TestFile, initial_ready: GrammarSet, dependencies: presentation_mod.Dependencies, viewport_rows: usize, changed: usize) !void {
        self.store = bbr.review.InMemoryStore.init(testing.allocator);
        errdefer self.store.deinit();
        self.source = .{ .files = files };
        self.highlighter = .{ .ready = initial_ready };
        var paths: [4][]const u8 = undefined;
        for (files, 0..) |file, index| paths[index] = file.path;
        var with_store = dependencies;
        with_store.reviews = self.store.store();
        self.state = try Presentation.init(testing.allocator, with_store, .{
            .initial = .{ .key = try reviewKey(), .session = try testSession(paths[0..files.len], changed) },
            .ready_grammars = initial_ready,
            .viewport_rows = viewport_rows,
        });
    }

    fn deinit(self: *Harness) void {
        self.state.deinit();
        self.store.deinit();
    }

    fn storage(self: *Harness) *file_enrichment.Storage {
        return &self.state.published.?.session.enrichment;
    }

    fn ready(self: *Harness, grammar: BuiltInGrammar) !void {
        self.highlighter.ready.set(@intFromEnum(grammar));
        try self.state.dispatch(.{ .grammar_library = .{ .grammar = grammar, .outcome = .ready } });
    }

    fn take(self: *Harness) !presentation_mod.OwnedCommand {
        return self.state.takeCommand() orelse error.MissingCommand;
    }

    fn fetch(self: *Harness, command_value: presentation_mod.OwnedCommand) !void {
        var command = command_value;
        defer command.deinit();
        if (command != .enrich_file or command.enrich_file.rehighlight != null) return error.ExpectedFileEnrichment;
        // Only the File that the reviewer opens asks with `open`. A re-highlight asks with `passive`.
        const result = try file_enrichment.enrichFrom(testing.allocator, self.source.source(), self.highlighter.highlighter().withRequestKind(.open), command.enrich_file.request());
        try self.state.dispatch(.{ .file_enrichment_completed = .{
            .command_id = command.enrich_file.command_id,
            .work_id = command.enrich_file.work_id,
            .session_epoch = command.enrich_file.session_epoch,
            .file_index = command.enrich_file.file_index,
            .outcome = .{ .completed = result },
        } });
    }

    /// The completion of the next command, which must be a re-highlight.
    fn rehighlight(self: *Harness) !presentation_mod.OwnedInput {
        var command = try self.take();
        defer command.deinit();
        if (command != .enrich_file or command.enrich_file.rehighlight == null) return error.ExpectedRehighlight;
        return presentation_mod.executeRehighlight(testing.allocator, &command.enrich_file, self.highlighter.highlighter(), .{});
    }

    fn build(self: *Harness) !void {
        const command = try self.take();
        if (command != .build_buffer_disclosure) {
            var other = command;
            other.deinit();
            return error.ExpectedBuild;
        }
        command.build_buffer_disclosure.build();
        try self.state.dispatch(.{ .buffer_disclosure_built = command.build_buffer_disclosure });
    }

    /// Runs every queued command: fetches, re-highlights, and builds. A File that queues work
    /// without an end fails the test instead of hanging it.
    fn settle(self: *Harness) !void {
        _ = try self.run(false);
    }

    /// `settle` with a focus check after each command, as the App does after each event.
    /// Returns the number of re-highlights that ran.
    fn settleWithFocusChecks(self: *Harness) !usize {
        return self.run(true);
    }

    fn run(self: *Harness, focus_checks: bool) !usize {
        var rehighlights: usize = 0;
        var budget: usize = 100;
        while (self.state.takeCommand()) |command_value| {
            var command = command_value;
            if (budget == 0) {
                command.deinit();
                return error.EndlessWork;
            }
            budget -= 1;
            switch (command) {
                .enrich_file => |*enrich| if (enrich.rehighlight != null) {
                    rehighlights += 1;
                    try self.state.dispatch(presentation_mod.executeRehighlight(testing.allocator, enrich, self.highlighter.highlighter(), .{}));
                    command.deinit();
                } else try self.fetch(command),
                .build_buffer_disclosure => |job| {
                    job.build();
                    try self.state.dispatch(.{ .buffer_disclosure_built = job });
                },
                else => {
                    command.deinit();
                    return error.UnexpectedCommand;
                },
            }
            if (focus_checks) try self.state.dispatch(.ensure_focused_enrichment);
        }
        return rehighlights;
    }

    fn queuedRehighlights(self: *const Harness) usize {
        var count: usize = 0;
        for (self.state.commands.items) |command| {
            if (command == .enrich_file and command.enrich_file.rehighlight != null) count += 1;
        }
        return count;
    }

    fn newSpans(self: *Harness, file_index: usize) ![]const Span {
        const side = self.storage().file(file_index).new;
        if (side != .content or side.content.highlighting != .ready) return error.NoContent;
        return side.content.highlighting.ready.spans;
    }
};

const cpp_files = [_]TestFile{.{ .path = "src/main.cpp", .content = "int main() {}\nreturn 0;\n" }};
const markdown_files = [_]TestFile{.{ .path = "README.md", .content = "# Title\n```cpp\nint x;\n```\n" }};

test "M33 rehighlight a focused File gets new Spans in place and never shows pending" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try testing.expectEqual(@as(usize, 0), (try h.newSpans(0)).len);
    const reads = h.source.reads;
    const visible = try testing.allocator.dupe(u8, h.storage().file(0).new.content.blob);
    defer testing.allocator.free(visible);

    try h.ready(.cpp);
    try testing.expectEqual(bbr.highlight.SideState.ready, h.storage().status(0).new);
    const completed = try h.rehighlight();
    try testing.expectEqual(bbr.highlight.SideState.ready, h.storage().status(0).new);
    try h.state.dispatch(completed);
    try testing.expectEqual(bbr.highlight.SideState.ready, h.storage().status(0).new);
    try h.settle();
    try testing.expectEqual(bbr.highlight.SideState.ready, h.storage().status(0).new);
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
    try testing.expectEqualStrings(visible, h.storage().file(0).new.content.blob);
    try testing.expectEqual(reads, h.source.reads);
    // Both sides of the modified File awaited the Grammar, and each re-highlight is passive.
    try testing.expectEqual(@as(usize, 4), h.highlighter.calls);
    try testing.expectEqual(@as(usize, 2), h.highlighter.passive_calls);
    try testing.expect(h.state.projection().action_error == null);
    // The published Frame borrows the new Spans.
    try testing.expectEqual(@as(usize, 1), h.state.published.?.disclosure_inputs.highlights[0].new.?.spans.len);
}

test "M33 rehighlight a Read Lease taken before keeps the old Spans and blob" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    var lease = h.storage().snapshot(0);
    defer lease.release();
    const old_blob = lease.view.new.content.blob;
    try h.ready(.cpp);
    try h.settle();
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
    try testing.expect(lease.view.new.content.blob.ptr == old_blob.ptr);
    try testing.expectEqualStrings(cpp_files[0].content, lease.view.new.content.blob);
    try testing.expectEqual(@as(usize, 0), lease.view.new.content.highlighting.ready.spans.len);
}

test "M33 rehighlight a Markdown host gets the Spans of an injected Grammar after its event" {
    var h: Harness = undefined;
    try h.init(&markdown_files, grammars(&.{.markdown}), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
    try h.ready(.python);
    try testing.expectEqual(@as(usize, 0), h.queuedRehighlights());
    try h.ready(.cpp);
    try h.settle();
    const spans = try h.newSpans(0);
    try testing.expectEqual(@as(usize, 2), spans.len);
    try testing.expectEqual(@as(u32, 3), spans[1].line);
}

test "M33 rehighlight an eviction during a re-highlight drops the Frame job with no message" {
    const files = [_]TestFile{
        .{ .path = "src/a.cpp", .content = "int a;\n" },
        .{ .path = "src/b.cpp", .content = "int b;\n" },
        .{ .path = "src/c.cpp", .content = "int c;\n" },
        .{ .path = "src/d.cpp", .content = "int d;\n" },
    };
    var h: Harness = undefined;
    try h.init(&files, .initEmpty(), .{ .reviews = undefined, .file_cache_enabled = false }, 4, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try testing.expect(h.storage().file(0).new == .content);
    try h.ready(.cpp);
    // The worker holds the re-highlight of File 0 while the reviewer scrolls away, and the
    // cache evicts File 0.
    var in_flight = try h.take();
    defer in_flight.deinit();
    try testing.expectEqual(@as(usize, 0), in_flight.enrich_file.file_index);
    try h.state.dispatch(.{ .action = .to_bottom });
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try testing.expect(h.storage().file(0).new == .pending);
    try h.state.dispatch(presentation_mod.executeRehighlight(testing.allocator, &in_flight.enrich_file, h.highlighter.highlighter(), .{}));
    try h.settle();
    try testing.expect(h.state.projection().action_error == null);
    try testing.expect(h.storage().file(0).new == .pending);
    try testing.expect(!h.storage().rehighlightInFlight(0));
    try testing.expect(h.state.published.?.disclosure_inputs.blobs[0].new == null);
}

test "M33 rehighlight a stale re-highlight of an evicted File leaves one re-highlight for the next event" {
    const files = [_]TestFile{
        .{ .path = "src/a.md", .content = "```cpp\nint a;\n```python\ny = 1;\n" },
        .{ .path = "src/b.c", .content = "int b;\n" },
        .{ .path = "src/c.c", .content = "int c;\n" },
        .{ .path = "src/d.c", .content = "int d;\n" },
    };
    var h: Harness = undefined;
    try h.init(&files, grammars(&.{.markdown}), .{ .reviews = undefined, .file_cache_enabled = false }, 4, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try h.ready(.cpp);
    var stale = try h.take();
    defer stale.deinit();
    try testing.expectEqual(@as(usize, 0), stale.enrich_file.file_index);
    try h.state.dispatch(.{ .action = .to_bottom });
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try testing.expect(h.storage().file(0).new == .pending);
    try h.state.dispatch(.{ .action = .to_top });
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try testing.expectEqual(@as(usize, 2), (try h.newSpans(0)).len);

    try h.ready(.python);
    try h.state.dispatch(presentation_mod.executeRehighlight(testing.allocator, &stale.enrich_file, h.highlighter.highlighter(), .{}));
    try h.state.dispatch(.ensure_focused_enrichment);
    try testing.expectEqual(@as(usize, 1), try h.settleWithFocusChecks());
    try testing.expect(h.state.projection().action_error == null);
    try testing.expectEqual(@as(usize, 3), (try h.newSpans(0)).len);
}

test "M33 rehighlight a Refresh during a re-highlight drops its result with no message" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try h.ready(.cpp);
    const completed = try h.rehighlight();
    try refresh(&h);
    try h.state.dispatch(completed);
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try testing.expect(h.state.projection().action_error == null);
    // The new Session read its File after the event, so it has Spans from its own Enrichment.
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
}

test "M33 rehighlight a batch whose first admission passes the cache budget keeps every re-highlight of the batch" {
    const files = [_]TestFile{
        .{ .path = "src/a.cpp", .content = "int a;\n" },
        .{ .path = "src/b.cpp", .content = "int b;\n" },
        .{ .path = "src/c.cpp", .content = "int c;\n" },
        .{ .path = "src/d.cpp", .content = "int d;\n" },
    };
    var h: Harness = undefined;
    try h.init(&files, .initEmpty(), .{ .reviews = undefined }, 4, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    for (1..files.len) |_| {
        try h.state.dispatch(.{ .action = .next_file });
        try h.state.dispatch(.ensure_focused_enrichment);
        try h.settle();
    }
    try h.state.dispatch(.{ .action = .to_top });
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    const storage = h.storage();
    try testing.expect(storage.focused.contains(0) and storage.focused.contains(1));

    try h.ready(.cpp);
    var big: BigHighlighter = .{ .ready = grammars(&.{.cpp}), .cpp_spans = 4096 };
    var completions: [2]presentation_mod.OwnedInput = undefined;
    for (&completions) |*completed| {
        var command = try h.take();
        defer command.deinit();
        if (command != .enrich_file or command.enrich_file.rehighlight == null) return error.ExpectedRehighlight;
        completed.* = presentation_mod.executeRehighlight(testing.allocator, &command.enrich_file, big.highlighter(), .{});
    }
    // The reviewer leaves Files 0 and 1 while their re-highlights run.
    try h.state.dispatch(.{ .action = .to_bottom });
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    var inactive_bytes: usize = 0;
    for (storage.files, 0..) |*file, index| {
        if (!storage.focused.contains(index)) inactive_bytes += file.retainedBytes();
    }
    try testing.expect(!storage.focused.contains(0) and !storage.focused.contains(1));
    try testing.expectEqual(storage.files[0].last_used, storage.files[1].last_used);
    // Files 0 and 1 fill the budget. The cache picks File 0 among equals, so the admission of
    // File 1 evicts File 0 before the admission of File 0 in the same batch.
    storage.configureCache(.{ .max_retained_bytes = inactive_bytes });
    if (completions[0].file_enrichment_completed.file_index == 0) std.mem.swap(presentation_mod.OwnedInput, &completions[0], &completions[1]);
    for (completions) |completed| try h.state.dispatch(completed);
    try h.settle();

    try testing.expect(h.state.projection().action_error == null);
    const inputs = h.state.published.?.disclosure_inputs;
    for (0..files.len) |index| {
        try testing.expect(!storage.rehighlightInFlight(index));
        try testing.expectEqual(storage.file(index).new == .content, inputs.blobs[index].new != null);
    }
}

/// Replaces the published Session with a new load of the same Review.
fn refresh(h: *Harness) !void {
    const before = h.state.published.?.epoch;
    try h.state.dispatch(.{ .action = .refresh });
    var load = try h.take();
    defer load.deinit();
    // Work that the old Session queued never completes here.
    while (load != .load_session) {
        load.deinit();
        load = try h.take();
    }
    try h.state.dispatch(.{ .session_loaded = .{
        .command_id = load.load_session.command_id,
        .intent = load.load_session.intent,
        .outcome = .{ .loaded = try testSession(&.{h.source.files[0].path}, 1) },
    } });
    while (true) {
        const index = for (h.state.commands.items, 0..) |command, index| {
            if (command == .prepare_session) break index;
        } else break;
        const candidate = h.state.commands.orderedRemove(index);
        try h.state.commands.insert(testing.allocator, 0, candidate);
        const job = (try h.take()).prepare_session;
        job.build();
        try h.state.dispatch(.{ .session_prepared = job });
    }
    if (h.state.published.?.epoch == before) return error.NoNewSession;
}

test "M33 rehighlight two readiness events and a focus check queue one re-highlight" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try h.ready(.cpp);
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.ready(.cpp);
    try testing.expectEqual(@as(usize, 1), h.queuedRehighlights());
    try h.settle();
    try h.state.dispatch(.ensure_focused_enrichment);
    try testing.expectEqual(@as(usize, 0), h.queuedRehighlights());
}

test "M33 rehighlight a canceled or failed re-highlight clears the mark and a later event queues again" {
    for ([_]enum { canceled, out_of_memory }{ .canceled, .out_of_memory }) |ending| {
        var h: Harness = undefined;
        try h.init(&markdown_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
        defer h.deinit();
        try h.state.dispatch(.ensure_focused_enrichment);
        try h.settle();
        try h.ready(.markdown);
        var command = try h.take();
        try testing.expect(command.enrich_file.rehighlight != null);
        try testing.expect(h.storage().rehighlightInFlight(0));
        switch (ending) {
            // A canceled worker delivers a launch failure.
            .canceled => {
                const input = try command.launchFailed(error.Canceled);
                try h.state.dispatch(input);
            },
            .out_of_memory => {
                var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
                try h.state.dispatch(presentation_mod.executeRehighlight(failing.allocator(), &command.enrich_file, h.highlighter.highlighter(), .{}));
                command.deinit();
            },
        }
        try testing.expect(!h.storage().rehighlightInFlight(0));
        try testing.expect(h.state.projection().action_error == null);
        try testing.expect(h.state.fatal_error == null);
        try testing.expectEqual(@as(usize, 0), (try h.newSpans(0)).len);
        try h.ready(.cpp);
        try testing.expectEqual(@as(usize, 1), h.queuedRehighlights());
        try h.settle();
        try testing.expectEqual(@as(usize, 2), (try h.newSpans(0)).len);
    }
}

test "M33 rehighlight a File that awaits only Grammars that are not ready is not queued" {
    var h: Harness = undefined;
    try h.init(&markdown_files, grammars(&.{.markdown}), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try h.ready(.python);
    try h.state.dispatch(.ensure_focused_enrichment);
    try testing.expectEqual(@as(usize, 0), h.queuedRehighlights());
    try testing.expectEqual(file_enrichment.EnrichmentNeed.none, h.storage().enrichmentNeed(0));
}

test "M33 rehighlight a Session made after the readiness event re-highlights" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    try refresh(&h);
    // The worker of the new Session read the GrammarLibrary before it was ready.
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.fetch(try h.take());
    try h.build();
    try testing.expectEqual(@as(usize, 1), h.queuedRehighlights());
    h.highlighter.ready.set(@intFromEnum(BuiltInGrammar.cpp));
    try h.settle();
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
}

test "M33 rehighlight an event before the admission still re-highlights after the admission" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    var enrich = try h.take();
    defer enrich.deinit();
    // The worker highlighted before the GrammarLibrary became ready.
    const result = try file_enrichment.enrichFrom(testing.allocator, h.source.source(), h.highlighter.highlighter(), enrich.enrich_file.request());
    try h.ready(.cpp);
    try testing.expectEqual(@as(usize, 0), h.queuedRehighlights());
    try h.state.dispatch(.{ .file_enrichment_completed = .{
        .command_id = enrich.enrich_file.command_id,
        .work_id = enrich.enrich_file.work_id,
        .session_epoch = enrich.enrich_file.session_epoch,
        .file_index = 0,
        .outcome = .{ .completed = result },
    } });
    try h.build();
    try testing.expectEqual(@as(usize, 1), h.queuedRehighlights());
    try h.settle();
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
}

test "M33 rehighlight a failed readiness event queues no re-highlight" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try h.state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .{ .failed = .{ .store = .store_noexec } } } });
    try testing.expect(h.state.takeCommand() == null);
    try testing.expectEqual(file_enrichment.EnrichmentNeed.none, h.storage().enrichmentNeed(0));
}

test "M33 rehighlight a readiness event without a File to highlight queues nothing" {
    // No published Review.
    {
        var store = bbr.review.InMemoryStore.init(testing.allocator);
        defer store.deinit();
        var state = try Presentation.init(testing.allocator, .{ .reviews = store.store() }, .{ .ready_grammars = .initEmpty() });
        defer state.deinit();
        try state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
        try testing.expect(state.takeCommand() == null);
        try testing.expect(state.projection().action_error == null);
    }
    // The File that awaited the Grammar was evicted before the event.
    const files = [_]TestFile{ cpp_files[0], .{ .path = "src/other.c", .content = "int other;\n" } };
    var h: Harness = undefined;
    try h.init(&files, .initEmpty(), .{ .reviews = undefined, .file_cache_enabled = false }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    h.storage().focus(.single(1));
    try testing.expect(h.storage().file(0).new == .pending);
    try h.state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    try testing.expectEqual(@as(usize, 0), h.queuedRehighlights());
    try testing.expect(h.state.projection().action_error == null);
}

test "M33 rehighlight open Review Search finishes only after the awaiting Files have their re-highlight" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try h.state.dispatch(.{ .action = .open_review_search });
    try h.settle();
    const acquired = h.state.published.?.review_search.acquired.?;
    try testing.expect(acquired[0]);
    try h.ready(.cpp);
    try testing.expect(!acquired[0]);
    try testing.expectEqual(@as(usize, 1), h.queuedRehighlights());
    try h.state.dispatch(try h.rehighlight());
    try testing.expect(!acquired[0]);
    try h.settle();
    try testing.expect(acquired[0]);
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
}

test "M33 rehighlight never changes the Composer text, the cursor, or the scroll" {
    var h: Harness = undefined;
    const files = [_]TestFile{.{ .path = "src/main.cpp", .content = "new 0\nnew 1\nnew 2\nnew 3\nnew 4\nnew 5\nnew 6\nnew 7\n" }};
    try h.init(&files, .initEmpty(), .{ .reviews = undefined }, 4, 8);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    for (0..10) |_| try h.state.dispatch(.{ .action = .down });
    try h.settle();
    try h.state.dispatch(.{ .action = .review_comment });
    try h.state.dispatch(.{ .composer = .{ .insert = try presentation_mod.TextChunk.init("typed text") } });
    const before = h.state.projection().review.?.navigation;
    try testing.expect(before.scroll > 0);
    const visible = try testing.allocator.dupe(u8, h.storage().file(0).new.content.blob);
    defer testing.allocator.free(visible);

    try h.ready(.cpp);
    try h.settle();
    try testing.expectEqual(@as(usize, 1), (try h.newSpans(0)).len);
    try testing.expectEqualStrings("typed text", h.state.projection().composer.?.body);
    const after = h.state.projection().review.?.navigation;
    try testing.expectEqual(before.cursor, after.cursor);
    try testing.expectEqual(before.scroll, after.scroll);
    try testing.expectEqualStrings(visible, h.storage().file(0).new.content.blob);
}

test "M33 rehighlight a readiness event keeps a mouse press" {
    var h: Harness = undefined;
    const files = [_]TestFile{.{ .path = "src/main.cpp", .content = "new 0\nnew 1\n" }};
    try h.init(&files, .initEmpty(), .{ .reviews = undefined }, 4, 8);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();
    try h.state.dispatch(.{ .mouse = .{ .col = 2, .row = 1, .button = .left, .type = .press } });
    try testing.expect(h.state.mouse_press != null);
    try h.ready(.cpp);
    try testing.expect(h.state.mouse_press != null);
}

test "M33 rehighlight a code block with an awaited Grammar gets Spans after the event" {
    var store = bbr.review.InMemoryStore.init(testing.allocator);
    defer store.deinit();
    const key = try reviewKey();
    try store.store().put(.{ .workspace = "workspace", .repository = key_repo, .pull_request_id = 1 }, .{ .local_id = 1, .kind = .comment, .scope = .review, .body = "```cpp\nint x = 1;\n```" });
    var state = try Presentation.init(testing.allocator, .{ .reviews = store.store() }, .{
        .initial = .{ .key = key, .session = try testSession(&.{"src/main.cpp"}, 1) },
        .ready_grammars = .initEmpty(),
        .viewport_rows = 30,
    });
    defer state.deinit();
    var highlighter: FakeHighlighter = .{};
    const first = (try nextCodeJob(&state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = first.execute(highlighter.highlighter()) });
    try testing.expectEqual(@as(usize, 0), state.projection().review.?.frame.code_highlights[0].spans.len);
    try testing.expect(try nextCodeJob(&state) == null);

    highlighter.ready = grammars(&.{.cpp});
    try state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    const second = (try nextCodeJob(&state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = second.execute(highlighter.highlighter()) });
    try testing.expectEqual(@as(usize, 1), state.projection().review.?.frame.code_highlights.len);
    try testing.expect(state.projection().review.?.frame.code_highlights[0].spans.len > 0);
    try testing.expect(try nextCodeJob(&state) == null);
}

test "M33 rehighlight a code block whose Highlighting runs during the event gets Spans after its completion" {
    const fixture = try codeState("```cpp\nint x = 1;\n```");
    defer freeCodeState(fixture);
    const state = fixture.state;
    var highlighter: FakeHighlighter = .{};
    const first = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    // The worker read the GrammarLibrary before it was ready.
    const completed = first.execute(highlighter.highlighter());
    try state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    try state.dispatch(.{ .code_highlight_completed = completed });
    try testing.expectEqual(@as(?usize, 0), blockSpans(state, 0));

    highlighter.ready = grammars(&.{.cpp});
    const second = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = second.execute(highlighter.highlighter()) });
    try testing.expect((blockSpans(state, 0) orelse 0) > 0);
    try testing.expect(try nextCodeJob(state) == null);
}

test "M33 rehighlight a code block whose re-highlight admission runs out of memory is retried with no other event" {
    const fixture = try codeState("```cpp\nint x = 1;\n```");
    defer freeCodeState(fixture);
    const state = fixture.state;
    var highlighter: FakeHighlighter = .{};
    const first = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = first.execute(highlighter.highlighter()) });
    try testing.expectEqual(@as(?usize, 0), blockSpans(state, 0));

    highlighter.ready = grammars(&.{.cpp});
    try state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    const second = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    const completed = second.execute(highlighter.highlighter());
    try testing.expect(completed.result.?.spans.len > 0);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const allocator = state.allocator;
    state.allocator = failing.allocator();
    const outcome = state.dispatch(.{ .code_highlight_completed = completed });
    state.allocator = allocator;
    try outcome;
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(@as(?usize, 0), blockSpans(state, 0));

    const third = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = third.execute(highlighter.highlighter()) });
    try testing.expect((blockSpans(state, 0) orelse 0) > 0);
}

test "M33 rehighlight a code block whose re-highlight cannot be queued is retried" {
    const fixture = try codeState("```cpp\nint x = 1;\n```");
    defer freeCodeState(fixture);
    const state = fixture.state;
    var highlighter: FakeHighlighter = .{};
    const first = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = first.execute(highlighter.highlighter()) });
    try testing.expectEqual(@as(?usize, 0), blockSpans(state, 0));

    try state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const allocator = state.allocator;
    state.allocator = failing.allocator();
    const none = try nextCodeJob(state);
    state.allocator = allocator;
    try testing.expect(none == null);
    try testing.expect(failing.has_induced_failure);
    try testing.expect(try nextCodeJob(state) == null);

    highlighter.ready = grammars(&.{.cpp});
    try state.dispatch(.ensure_focused_enrichment);
    const second = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = second.execute(highlighter.highlighter()) });
    try testing.expect((blockSpans(state, 0) orelse 0) > 0);
}

test "M33 rehighlight a code block whose re-highlight cannot launch waits for the next input and keeps its Spans" {
    const fixture = try codeState("```cpp\nint x = 1;\n```");
    defer freeCodeState(fixture);
    const state = fixture.state;
    var highlighter: FakeHighlighter = .{};
    const first = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = first.execute(highlighter.highlighter()) });

    try state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    var command = while (state.takeCommand()) |value| {
        if (value == .highlight_code) break value;
        var other = value;
        other.deinit();
    } else return error.MissingCodeJob;
    // The App could not start the worker, so it dispatches the launch failure in its command drain.
    try state.dispatch(try command.launchFailed(error.OutOfMemory));
    try testing.expect(try nextCodeJob(state) == null);
    try testing.expectEqual(@as(?usize, 0), blockSpans(state, 0));

    highlighter.ready = grammars(&.{.cpp});
    try state.dispatch(.ensure_focused_enrichment);
    const retry = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = retry.execute(highlighter.highlighter()) });
    try testing.expect((blockSpans(state, 0) orelse 0) > 0);
}

/// A `.cpp` block gets `cpp_spans` Spans on its first byte and awaits `cpp` until it is ready.
/// Then it gets one Span more.
/// Any other block gets one Span.
const BigHighlighter = struct {
    ready: GrammarSet = .initEmpty(),
    cpp_spans: usize,

    fn highlighter(self: *BigHighlighter) bbr.highlight.Highlighter {
        return .{ .ptr = self, .vtable = &.{ .highlight = highlight } };
    }

    fn highlight(ptr: *anyopaque, allocator: std.mem.Allocator, _: std.mem.Allocator, path: []const u8, _: []const u8, _: bbr.diagnostics.Handle, _: bbr.highlight.RequestKind) anyerror!bbr.highlight.HighlightResult {
        const self: *BigHighlighter = @ptrCast(@alignCast(ptr));
        const span: Span = .{ .line = 1, .start = 0, .end = 1, .capture = .init(0, "keyword") };
        if (!std.mem.endsWith(u8, path, ".cpp")) return .{ .spans = try allocator.dupe(Span, &.{span}) };
        const ready = self.ready.isSet(@intFromEnum(BuiltInGrammar.cpp));
        const spans = try allocator.alloc(Span, self.cpp_spans + @intFromBool(ready));
        @memset(spans, span);
        var awaiting: GrammarSet = .initEmpty();
        if (!ready) awaiting.set(@intFromEnum(BuiltInGrammar.cpp));
        return .{ .spans = spans, .awaiting = awaiting };
    }
};

fn codeState(body: []const u8) !struct { store: *bbr.review.InMemoryStore, state: *Presentation } {
    const store = try testing.allocator.create(bbr.review.InMemoryStore);
    errdefer testing.allocator.destroy(store);
    store.* = bbr.review.InMemoryStore.init(testing.allocator);
    errdefer store.deinit();
    try store.store().put(.{ .workspace = "workspace", .repository = key_repo, .pull_request_id = 1 }, .{ .local_id = 1, .kind = .comment, .scope = .review, .body = body });
    const state = try testing.allocator.create(Presentation);
    errdefer testing.allocator.destroy(state);
    state.* = try Presentation.init(testing.allocator, .{ .reviews = store.store() }, .{
        .initial = .{ .key = try reviewKey(), .session = try testSession(&.{"src/main.cpp"}, 1) },
        .ready_grammars = .initEmpty(),
        .viewport_rows = 30,
    });
    return .{ .store = store, .state = state };
}

fn freeCodeState(value: anytype) void {
    value.state.deinit();
    testing.allocator.destroy(value.state);
    value.store.deinit();
    testing.allocator.destroy(value.store);
}

fn blockSpans(state: *Presentation, block: usize) ?usize {
    for (state.projection().review.?.frame.code_highlights) |view| if (view.block == block) return view.spans.len;
    return null;
}

test "M33 rehighlight a code block whose old and new results together pass the budget keeps the new Spans and the other block" {
    const code_highlighting = @import("code_highlighting.zig");
    // Each result of the cpp block takes more than half of the budget.
    const cpp_spans = code_highlighting.budget_bytes * 6 / 10 / @sizeOf(code_highlighting.SourceSpan);
    const fixture = try codeState("```cpp\nint x = 1;\n```\n\n```python\ny = 2\n```");
    defer freeCodeState(fixture);
    const state = fixture.state;
    var highlighter: BigHighlighter = .{ .cpp_spans = cpp_spans };
    while (try nextCodeJob(state)) |job| try state.dispatch(.{ .code_highlight_completed = job.execute(highlighter.highlighter()) });
    try testing.expectEqual(@as(?usize, cpp_spans), blockSpans(state, 0));
    try testing.expectEqual(@as(?usize, 1), blockSpans(state, 2));

    highlighter.ready = grammars(&.{.cpp});
    try state.dispatch(.{ .grammar_library = .{ .grammar = .cpp, .outcome = .ready } });
    const job = (try nextCodeJob(state)) orelse return error.MissingCodeJob;
    try state.dispatch(.{ .code_highlight_completed = job.execute(highlighter.highlighter()) });
    try testing.expectEqual(@as(?usize, cpp_spans + 1), blockSpans(state, 0));
    try testing.expectEqual(@as(?usize, 1), blockSpans(state, 2));
    try testing.expect(try nextCodeJob(state) == null);
}

/// Skips File Enrichment, which the code block test does not need.
fn nextCodeJob(state: *Presentation) !?*@import("code_highlighting.zig").Analyze {
    while (state.takeCommand()) |value| {
        var command = value;
        if (command == .highlight_code) return command.highlight_code;
        command.deinit();
    }
    return null;
}

const test_folders: grammar_libraries.MessageFolders = .{
    .store = "/cache/bbr/grammar-libraries/test-target",
    .temp_store = "/tmp/bbr-grammar-libraries-1000",
};

fn failedEvent(failure: grammar_libraries.Failure) presentation_mod.OwnedInput {
    return .{ .grammar_library = .{ .grammar = .cpp, .outcome = .{ .failed = failure } } };
}

fn openFailed(detail: []const u8) grammar_libraries.Failure {
    var failure: grammar_libraries.Failure = .{ .store = .open_failed };
    failure.detail.set(.store, .init(detail));
    return failure;
}

test "M33 rehighlight ten failed events with one Failure show one message, and a new Failure shows a second" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined, .grammar_message_folders = test_folders }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(.ensure_focused_enrichment);
    try h.settle();

    try h.state.dispatch(failedEvent(openFailed("first text")));
    try testing.expectEqualStrings(
        "cpp highlighting unavailable: store /cache/bbr/grammar-libraries/test-target failed to load the GrammarLibrary (open_failed: first text)",
        h.state.projection().grammar_failure_message orelse return error.NoMessage,
    );
    try h.state.dispatch(.{ .action = .scroll_row_down });
    try testing.expect(h.state.projection().grammar_failure_message == null);
    for (0..9) |_| try h.state.dispatch(failedEvent(openFailed("first text")));
    try testing.expect(h.state.projection().grammar_failure_message == null);

    try h.state.dispatch(failedEvent(openFailed("second text")));
    const second = h.state.projection().grammar_failure_message orelse return error.NoMessage;
    try testing.expect(std.mem.endsWith(u8, second, "(open_failed: second text)"));
    try h.state.dispatch(.{ .action = .scroll_row_down });
    try h.state.dispatch(failedEvent(.{ .store = .store_noexec }));
    try testing.expect(h.state.projection().grammar_failure_message != null);
    try testing.expect(h.state.takeCommand() == null);
    try testing.expectEqual(@as(usize, 0), h.queuedRehighlights());
}

test "M33 rehighlight a failed message drops the control bytes of a dlerror text" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined, .grammar_message_folders = test_folders }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(failedEvent(openFailed("/x/\x1b[31mlib\x07.dylib\x1b]0;title\x07\n: no")));
    const message = h.state.projection().grammar_failure_message orelse return error.NoMessage;
    for (message) |byte| try testing.expect(byte >= 0x20 and byte != 0x7f);
    try testing.expect(std.mem.indexOf(u8, message, "/x/lib.dylib: no") != null);
}

test "M33 rehighlight teardown with a shown failure message leaks nothing" {
    var h: Harness = undefined;
    try h.init(&cpp_files, .initEmpty(), .{ .reviews = undefined, .grammar_message_folders = test_folders }, 30, 1);
    defer h.deinit();
    try h.state.dispatch(failedEvent(.{ .store = .store_io, .memory = .memory_denied, .temp_store = .temp_store_foreign, .foreign = .{ .owner = 1001 } }));
    try testing.expect(h.state.projection().grammar_failure_message != null);
}
