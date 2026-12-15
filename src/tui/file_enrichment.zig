//! File Enrichment owns the old/new full-file content and Highlighting attached
//! lazily to a File during a Session. See ADR-0010.

const std = @import("std");
const bbr = @import("bbr");
const terminal_text = @import("terminal_text.zig");

const Allocator = std.mem.Allocator;

pub const BlobSource = struct {
    ptr: *anyopaque,
    read_fn: *const fn (*anyopaque, Allocator, []const u8, []const u8, bbr.diagnostics.Handle) anyerror![]u8,

    /// `diagnostic` names the File side that asks for the blob, so each attempt record keeps it.
    pub fn read(self: BlobSource, allocator: Allocator, commit: []const u8, path: []const u8, diagnostic: bbr.diagnostics.Handle) ![]u8 {
        return self.read_fn(self.ptr, allocator, commit, path, diagnostic);
    }
};

pub const RemoteBlobSource = struct {
    client: bbr.bitbucket.Client,
    repo: []const u8,
    retry_io: ?std.Io = null,

    pub fn source(self: *RemoteBlobSource) BlobSource {
        return .{ .ptr = self, .read_fn = read };
    }

    fn read(ptr: *anyopaque, allocator: Allocator, commit: []const u8, path: []const u8, request: bbr.diagnostics.Handle) anyerror![]u8 {
        const self: *RemoteBlobSource = @ptrCast(@alignCast(ptr));
        // The request names the slot, because the sides of one File read concurrently through one source.
        const diagnostic = (if (request.sink != null) request else self.client.diagnostic).withLeaf(request.leaf);
        const io = self.retry_io orelse return self.client.withDiagnostics(diagnostic).getFileBlob(allocator, self.repo, commit, path);
        if (try self.firstAttempt(io, allocator, commit, path, diagnostic)) |bytes| return bytes;
        return switch (try self.attemptClient(diagnostic, 2).getFileBlobAttempt(allocator, self.repo, commit, path)) {
            .content => |bytes| bytes,
            .rejected => |failure| failure.reason,
        };
    }

    /// Returns null when the second attempt retries the read. The first failure is
    /// recorded here, because no caller sees it.
    fn firstAttempt(self: *RemoteBlobSource, io: std.Io, allocator: Allocator, commit: []const u8, path: []const u8, diagnostic: bbr.diagnostics.Handle) !?[]u8 {
        const client = self.attemptClient(diagnostic, 1);
        const response = client.getFileBlobAttempt(allocator, self.repo, commit, path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory, error.InvalidPath => return err,
            else => {
                _ = client.diagnostic.failure(.read, .{ .zig = err }, @src());
                io.sleep(std.Io.Duration.fromMilliseconds(100), .awake) catch |sleep_err| switch (sleep_err) {
                    error.Canceled => return error.Canceled,
                };
                return null;
            },
        };
        switch (response) {
            .content => |bytes| return bytes,
            .rejected => |failure| {
                const delay_ms: i64 = switch (failure.reason) {
                    error.RateLimited => rateLimitRetryMs(failure.retry_after_ms),
                    error.ServerError => 100,
                    else => return failure.reason,
                };
                _ = client.diagnostic.failure(.rejection, .{ .zig = failure.reason }, @src());
                io.sleep(std.Io.Duration.fromMilliseconds(delay_ms), .awake) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                };
                return null;
            },
        }
    }

    fn attemptClient(self: *RemoteBlobSource, diagnostic: bbr.diagnostics.Handle, attempt: u32) bbr.bitbucket.Client {
        var context = diagnostic.context;
        context.attempt = attempt;
        return self.client.withDiagnostics(diagnostic.forContext(.file_enrichment, context));
    }
};

fn rateLimitRetryMs(retry_after_ms: ?u64) i64 {
    return @intCast(@min(retry_after_ms orelse 1000, 5000));
}

pub const GitBlobSource = struct {
    client: bbr.git.GitClient,

    pub fn source(self: *GitBlobSource) BlobSource {
        return .{ .ptr = self, .read_fn = read };
    }

    fn read(ptr: *anyopaque, allocator: Allocator, commit: []const u8, path: []const u8, diagnostic: bbr.diagnostics.Handle) anyerror![]u8 {
        const self: *GitBlobSource = @ptrCast(@alignCast(ptr));
        return self.client.blob(allocator, commit, path, diagnostic);
    }
};

pub const Request = struct {
    diagnostic: bbr.diagnostics.Handle = .{},
    repo: []const u8,
    status: bbr.diff.FileStatus,
    source_commit: []const u8,
    destination_commit: []const u8,
    old_path: []const u8,
    new_path: []const u8,
    max_file_bytes: usize,
    content: bbr.diff.FileContent = .{ .old = .{ .text = null }, .new = .{ .text = null } },
};

pub const HighlightingView = union(enum) {
    ready: bbr.highlight.HighlightResult,
    skipped_too_large,
    failed: anyerror,
};

pub const ContentView = struct {
    blob: []const u8,
    highlighting: HighlightingView,
};

pub const SideView = union(enum) {
    pending,
    absent,
    binary: ?usize,
    unavailable: bbr.diff.FileContentStatus,
    fetch_failed: anyerror,
    content: ContentView,
};

pub const FileView = struct {
    old: SideView,
    new: SideView,
};

pub const SideErrors = struct { old: ?anyerror = null, new: ?anyerror = null };

pub const Projection = struct {
    blobs: []const bbr.diff.FileBlob,
    highlights: []const bbr.highlight.FileHighlights,
    content_statuses: []const bbr.diff.FileContent,
};

const OwnedSide = struct {
    references: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    /// The authored bytes that the highlighter read. ADR-0019 keeps only the visible text in
    /// `blob`, and the arena holds both, so a re-highlight reads them with no fetch.
    authored: []const u8,
    blob: []const u8,
    highlighting: HighlightingView,
    /// The BuiltInGrammars whose GrammarLibrary was not ready for this Highlighting.
    awaiting: bbr.highlight.GrammarSet,
    retained_bytes: usize,

    fn destroy(self: *OwnedSide) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        const backing = self.arena.child_allocator;
        self.arena.deinit();
        backing.destroy(self);
    }

    fn view(self: *const OwnedSide) ContentView {
        return .{ .blob = self.blob, .highlighting = self.highlighting };
    }
};

/// The contents of both versions remain immutable even after Session destruction.
/// Release does not access Storage or Session.
pub const ReadLease = struct {
    view: FileView,
    old: ?*OwnedSide,
    new: ?*OwnedSide,

    pub fn retain(self: ReadLease) ReadLease {
        if (self.old) |side| _ = side.references.fetchAdd(1, .acq_rel);
        if (self.new) |side| _ = side.references.fetchAdd(1, .acq_rel);
        return self;
    }

    pub fn retainProjected(self: ReadLease, blob: bbr.diff.FileBlob) ReadLease {
        var lease = self;
        if (blob.old == null) {
            lease.old = null;
            if (lease.view.old == .content) lease.view.old = .pending;
        }
        if (blob.new == null) {
            lease.new = null;
            if (lease.view.new == .content) lease.view.new = .pending;
        }
        return lease.retain();
    }

    pub fn release(self: *ReadLease) void {
        if (self.old) |side| side.destroy();
        if (self.new) |side| side.destroy();
        self.* = undefined;
    }
};

const SideResult = union(enum) {
    absent,
    binary: ?usize,
    unavailable: bbr.diff.FileContentStatus,
    fetch_failed: anyerror,
    owned: *OwnedSide,
    transferred,

    fn deinit(self: *SideResult) void {
        if (self.* == .owned) self.owned.destroy();
        self.* = .transferred;
    }
};

pub const Result = struct {
    old: SideResult,
    new: SideResult,
    /// Set for the result of a re-highlight. Null for a File Enrichment.
    rehighlight: ?ReplacedSides = null,

    pub fn deinit(self: *Result) void {
        self.old.deinit();
        self.new.deinit();
        if (self.rehighlight) |*replaced| replaced.release();
    }

    pub fn view(self: *const Result) FileView {
        return .{ .old = resultSideView(self.old), .new = resultSideView(self.new) };
    }

    pub fn retainedBytes(self: *const Result) usize {
        return resultSideBytes(self.old) +| resultSideBytes(self.new);
    }

    pub fn snapshot(self: *const Result) ReadLease {
        return (ReadLease{
            .view = self.view(),
            .old = if (self.old == .owned) self.old.owned else null,
            .new = if (self.new == .owned) self.new.owned else null,
        }).retain();
    }
};

/// The stored content sides that a re-highlight replaces, each with a reference. A null side
/// keeps its stored side. Admission checks that each side is still the stored side.
pub const ReplacedSides = struct {
    old: ?*OwnedSide = null,
    new: ?*OwnedSide = null,

    fn release(self: *ReplacedSides) void {
        if (self.old) |side| side.destroy();
        if (self.new) |side| side.destroy();
        self.* = .{};
    }
};

/// What a re-highlight reads: the stored sides of one File. Each content side holds a reference,
/// so the request reads its authored bytes after an eviction too.
pub const RehighlightSource = struct {
    old: SideResult,
    new: SideResult,

    pub fn release(self: *RehighlightSource) void {
        self.old.deinit();
        self.new.deinit();
    }
};

/// Highlights again each content side of `source` that awaited a GrammarLibrary. It reads the
/// retained authored bytes and never fetches. The result takes the references of `source`.
pub fn rehighlight(backing: Allocator, highlighter: bbr.highlight.Highlighter, source: *RehighlightSource, old_path: []const u8, new_path: []const u8, diagnostic: bbr.diagnostics.Handle) error{OutOfMemory}!Result {
    var result: Result = .{ .old = .absent, .new = .absent, .rehighlight = .{} };
    errdefer result.deinit();
    inline for (.{ "old", "new" }, .{ old_path, new_path }) |name, path| {
        const side = &@field(source, name);
        if (side.* == .owned and side.owned.awaiting.count() != 0) {
            const fresh = try highlightAuthored(backing, highlighter, side.owned.authored, path, sideDiagnostic(diagnostic, @field(Side, name)));
            @field(result.rehighlight.?, name) = side.owned;
            @field(result, name) = .{ .owned = fresh };
        } else @field(result, name) = side.*;
        side.* = .transferred;
    }
    return result;
}

fn highlightAuthored(backing: Allocator, highlighter: bbr.highlight.Highlighter, authored: []const u8, path: []const u8, diagnostic: bbr.diagnostics.Handle) error{OutOfMemory}!*OwnedSide {
    const side = try backing.create(OwnedSide);
    errdefer backing.destroy(side);
    side.references = .init(1);
    side.arena = std.heap.ArenaAllocator.init(backing);
    errdefer side.arena.deinit();
    side.authored = try side.arena.allocator().dupe(u8, authored);
    try highlightSide(backing, side, highlighter, 0, path, diagnostic);
    return side;
}

fn resultSideView(side: SideResult) SideView {
    return switch (side) {
        .absent => .absent,
        .binary => |size| .{ .binary = size },
        .unavailable => |status| .{ .unavailable = status },
        .fetch_failed => |err| .{ .fetch_failed = err },
        .owned => |owned| .{ .content = owned.view() },
        .transferred => unreachable,
    };
}

fn resultSideBytes(side: SideResult) usize {
    return if (side == .owned) side.owned.retained_bytes else 0;
}

pub fn enrich(backing: Allocator, bb: bbr.bitbucket.Client, highlighter: bbr.highlight.Highlighter, req: Request) error{ OutOfMemory, Canceled }!Result {
    var remote: RemoteBlobSource = .{ .client = bb, .repo = req.repo };
    return enrichFrom(backing, remote.source(), highlighter, req);
}

/// Fetch both present remote sides at the same time. Each side retains its own
/// outcome and owned arena, as in the sequential path.
pub fn enrichConcurrent(io: std.Io, backing: Allocator, bb: bbr.bitbucket.Client, highlighter: bbr.highlight.Highlighter, req: Request) error{ OutOfMemory, Canceled }!Result {
    var remote: RemoteBlobSource = .{ .client = bb, .repo = req.repo, .retry_io = io };
    return enrichFromConcurrent(io, backing, remote.source(), highlighter, req);
}

pub fn enrichFromConcurrent(io: std.Io, backing: Allocator, source: BlobSource, highlighter: bbr.highlight.Highlighter, req: Request) error{ OutOfMemory, Canceled }!Result {
    if (req.status == .added or req.status == .removed)
        return enrichFrom(backing, source, highlighter, req);

    // Each side task notes into its own slot, and the join moves the slot of the failure that
    // it returns to the caller's slot.
    var task_req = req;
    task_req.diagnostic = req.diagnostic.withLeaf(null);
    var old_slot: ?bbr.diagnostic.Leaf = null;
    var new_slot: ?bbr.diagnostic.Leaf = null;
    var old_future = bbr.diagnostics.concurrent(io, enrichSideTask, .{ backing, source, highlighter, task_req, .old, &old_slot }) catch |err| {
        _ = req.diagnostic.failure(.launch, .{ .zig = err }, @src());
        return enrichFrom(backing, source, highlighter, req);
    };
    var new_future = bbr.diagnostics.concurrent(io, enrichSideTask, .{ backing, source, highlighter, task_req, .new, &new_slot }) catch |launch_error| {
        _ = req.diagnostic.failure(.launch, .{ .zig = launch_error }, @src());
        const old = old_future.await(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => {
                req.diagnostic.adopt(&old_slot);
                return error.OutOfMemory;
            },
        };
        return .{
            .old = old,
            .new = enrichRequestSide(backing, source, highlighter, req, .new, req.diagnostic) catch |err| {
                var cleanup = old;
                cleanup.deinit();
                return err;
            },
        };
    };
    const old = if (old_future.await(io)) |value| value else |err| {
        const cancellation_propagates = switch (err) {
            error.Canceled => true,
            error.OutOfMemory => false,
        };
        const remaining = if (cancellation_propagates) new_future.cancel(io) else new_future.await(io);
        if (remaining) |value| {
            var cleanup = value;
            cleanup.deinit();
        } else |remaining_error| switch (remaining_error) {
            error.Canceled => {
                switch (err) {
                    error.Canceled => {},
                    error.OutOfMemory => {
                        _ = sideDiagnostic(req.diagnostic.withLeaf(&old_slot), .old).failure(.execute, .{ .zig = err }, @src());
                    },
                }
                return error.Canceled;
            },
            error.OutOfMemory => {
                _ = sideDiagnostic(req.diagnostic.withLeaf(&new_slot), .new).failure(.execute, .{ .zig = remaining_error }, @src());
            },
        }
        req.diagnostic.adopt(&old_slot);
        return err;
    };
    errdefer {
        var cleanup = old;
        cleanup.deinit();
    }
    const new = new_future.await(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => {
            req.diagnostic.adopt(&new_slot);
            return error.OutOfMemory;
        },
    };
    return .{ .old = old, .new = new };
}

pub fn enrichFrom(backing: Allocator, source: BlobSource, highlighter: bbr.highlight.Highlighter, req: Request) error{ OutOfMemory, Canceled }!Result {
    var result: Result = .{ .old = .absent, .new = .absent };
    errdefer result.deinit();
    if (req.status != .added) result.old = try enrichRequestSide(backing, source, highlighter, req, .old, req.diagnostic);
    if (req.status != .removed) result.new = try enrichRequestSide(backing, source, highlighter, req, .new, req.diagnostic);
    return result;
}

const Side = @typeInfo(@FieldType(bbr.diagnostic.Context, "side")).optional.child;

fn enrichSideTask(backing: Allocator, source: BlobSource, highlighter: bbr.highlight.Highlighter, req: Request, side: Side, task_slot: *?bbr.diagnostic.Leaf) error{ OutOfMemory, Canceled }!SideResult {
    return enrichRequestSide(backing, source, highlighter, req, side, req.diagnostic.withLeaf(task_slot));
}

fn enrichRequestSide(backing: Allocator, source: BlobSource, highlighter: bbr.highlight.Highlighter, req: Request, side: Side, diagnostic: bbr.diagnostics.Handle) error{ OutOfMemory, Canceled }!SideResult {
    const commit, const path, const known = switch (side) {
        .old => .{ req.destination_commit, req.old_path, req.content.old },
        .new => .{ req.source_commit, req.new_path, req.content.new },
    };
    return enrichExpectedSide(backing, source, highlighter, req.max_file_bytes, commit, path, known, sideDiagnostic(diagnostic, side));
}

fn sideDiagnostic(handle: bbr.diagnostics.Handle, side: Side) bbr.diagnostics.Handle {
    var context = handle.context;
    context.side = side;
    return handle.forContext(.file_enrichment, context);
}

fn enrichExpectedSide(backing: Allocator, source: BlobSource, highlighter: bbr.highlight.Highlighter, max_file_bytes: usize, commit: []const u8, path: []const u8, known: ?bbr.diff.FileContentStatus, diagnostic: bbr.diagnostics.Handle) error{ OutOfMemory, Canceled }!SideResult {
    const status: bbr.diff.FileContentStatus = known orelse .{ .text = null };
    return switch (status) {
        .binary => |size| .{ .binary = size },
        .unavailable => .{ .unavailable = status },
        .text => enrichSide(backing, source, highlighter, max_file_bytes, commit, path, diagnostic),
    };
}

fn enrichSide(backing: Allocator, source: BlobSource, highlighter: bbr.highlight.Highlighter, max_file_bytes: usize, commit: []const u8, path: []const u8, diagnostic: bbr.diagnostics.Handle) error{ OutOfMemory, Canceled }!SideResult {
    const side = try backing.create(OwnedSide);
    errdefer backing.destroy(side);
    side.references = .init(1);
    side.arena = std.heap.ArenaAllocator.init(backing);
    errdefer side.arena.deinit();
    const allocator = side.arena.allocator();

    side.blob = source.read(allocator, commit, path, diagnostic) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => {
            side.destroy();
            return .{ .unavailable = .{ .unavailable = .{ .reason = .invalid_path } } };
        },
        else => {
            _ = diagnostic.failure(.read, .{ .zig = err }, @src());
            side.destroy();
            return .{ .fetch_failed = err };
        },
    };
    if (!std.unicode.utf8ValidateSlice(side.blob)) {
        const byte_size = side.blob.len;
        side.destroy();
        return .{ .unavailable = .{ .unavailable = .{ .reason = .invalid_utf8, .byte_size = byte_size } } };
    }
    side.authored = side.blob;
    try highlightSide(backing, side, highlighter, max_file_bytes, path, diagnostic);
    return .{ .owned = side };
}

/// Highlights `side.authored` and keeps its visible text in `side.blob`.
fn highlightSide(backing: Allocator, side: *OwnedSide, highlighter: bbr.highlight.Highlighter, max_file_bytes: usize, path: []const u8, diagnostic: bbr.diagnostics.Handle) error{OutOfMemory}!void {
    const allocator = side.arena.allocator();
    side.awaiting = .initEmpty();
    if (max_file_bytes != 0 and side.authored.len > max_file_bytes) {
        side.blob = (try sanitizeBlob(allocator, side.authored, &.{})).blob;
        side.highlighting = .skipped_too_large;
        side.retained_bytes = retainedBytes(side);
        return;
    }
    var scratch = std.heap.ArenaAllocator.init(backing);
    defer scratch.deinit();
    const highlights = highlighter.withDiagnostics(diagnostic.forContext(.highlighting, diagnostic.context)).highlightWithScratch(allocator, scratch.allocator(), path, side.authored) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            _ = diagnostic.forContext(.highlighting, diagnostic.context).failure(.execute, .{ .zig = err }, @src());
            side.blob = (try sanitizeBlob(allocator, side.authored, &.{})).blob;
            side.highlighting = .{ .failed = err };
            side.retained_bytes = retainedBytes(side);
            return;
        },
    };
    const visible = try sanitizeBlob(allocator, side.authored, @constCast(highlights.spans));
    side.blob = visible.blob;
    side.highlighting = .{ .ready = .{ .spans = visible.spans } };
    side.awaiting = highlights.awaiting;
    side.retained_bytes = retainedBytes(side);
}

const VisibleBlob = struct { blob: []const u8, spans: []const bbr.highlight.Span };

/// File content enters the TUI here. The highlighter reads the authored
/// bytes. Each line then keeps only its visible text, and each span moves to
/// the visible columns of its line. A line is filtered alone, so a Hidden Run
/// never joins two lines, and the visible line equals the visible diff Line.
/// `spans` must be sorted by line. Content with nothing to filter stays as is.
pub fn sanitizeBlob(allocator: Allocator, blob: []const u8, spans: []bbr.highlight.Span) Allocator.Error!VisibleBlob {
    var out: ?std.ArrayList(u8) = null;
    var kept: usize = 0;
    var next_span: usize = 0;
    var start: usize = 0;
    var number: u32 = 1;
    while (true) : (number += 1) {
        const end = std.mem.indexOfScalarPos(u8, blob, start, '\n') orelse blob.len;
        const line = try terminal_text.sanitize(allocator, blob[start..end]);
        defer line.deinit(allocator);
        if (!line.unchanged() and out == null) {
            out = try .initCapacity(allocator, blob.len);
            out.?.appendSliceAssumeCapacity(blob[0..start]);
        }
        while (next_span < spans.len and spans[next_span].line <= number) : (next_span += 1) {
            var span = spans[next_span];
            if (span.line == number) {
                span.start = @intCast(line.toVisible(span.start));
                span.end = @intCast(line.toVisible(span.end));
            }
            if (span.start == span.end) continue;
            spans[kept] = span;
            kept += 1;
        }
        if (out) |*text| {
            try text.appendSlice(allocator, line.visible);
            if (end < blob.len) try text.append(allocator, '\n');
        }
        if (end == blob.len) break;
        start = end + 1;
    }
    while (next_span < spans.len) : (next_span += 1) {
        spans[kept] = spans[next_span];
        kept += 1;
    }
    return .{ .blob = if (out) |*text| try text.toOwnedSlice(allocator) else blob, .spans = spans[0..kept] };
}

fn retainedBytes(side: *const OwnedSide) usize {
    // ArenaAllocator.queryCapacity excludes its internal linked-list nodes but
    // includes every allocation the owned side keeps alive: blob, Highlight
    // output. Highlighter scratch has already been released.
    return side.arena.queryCapacity();
}

const StoredSide = union(enum) {
    pending,
    absent,
    binary: ?usize,
    unavailable: bbr.diff.FileContentStatus,
    fetch_failed: anyerror,
    content: *OwnedSide,

    fn deinit(self: *StoredSide) void {
        if (self.* == .content) self.content.destroy();
        self.* = .pending;
    }

    fn view(self: StoredSide) SideView {
        return switch (self) {
            .pending => .pending,
            .absent => .absent,
            .binary => |size| .{ .binary = size },
            .unavailable => |status| .{ .unavailable = status },
            .fetch_failed => |err| .{ .fetch_failed = err },
            .content => |content| .{ .content = content.view() },
        };
    }
};

const StoredFile = struct {
    old: StoredSide = .pending,
    new: StoredSide = .pending,
    last_used: u64 = 0,
    leases: usize = 0,
    /// The retained bytes of the File at its last admission. An eviction
    /// keeps them, so Storage knows the size of the Review once each File
    /// was admitted. Null until then.
    known_bytes: ?usize = null,
    /// A re-highlight request for this File is queued or in flight.
    rehighlighting: bool = false,

    fn deinit(self: *StoredFile) void {
        self.old.deinit();
        self.new.deinit();
    }

    pub fn retainedBytes(self: *const StoredFile) usize {
        var total: usize = 0;
        if (self.old == .content) total +|= self.old.content.retained_bytes;
        if (self.new == .content) total +|= self.new.content.retained_bytes;
        return total;
    }
};

/// The File indices `first` to `end`, `end` exclusive. The cache never
/// evicts a File in the focused range.
pub const FileRange = struct {
    first: usize = 0,
    end: usize = 0,

    pub fn single(file_idx: usize) FileRange {
        return .{ .first = file_idx, .end = file_idx + 1 };
    }

    pub fn contains(self: FileRange, file_idx: usize) bool {
        return file_idx >= self.first and file_idx < self.end;
    }

    pub fn isEmpty(self: FileRange) bool {
        return self.first >= self.end;
    }
};

pub const CachePolicy = struct {
    enabled: bool = true,
    max_retained_bytes: usize = std.math.maxInt(usize),
};

pub const CacheEntry = struct {
    retained_bytes: usize,
    last_used: u64,
    leases: usize,
    failed_old: bool,
    failed_new: bool,
};

// Workers copy cache policy evidence without reading mutable Storage records.
// Presentation rejects the Frame if the Storage revision changed after handoff.
const AtomicCacheEntry = struct {
    retained_bytes: std.atomic.Value(usize) = .init(0),
    last_used: std.atomic.Value(u64) = .init(0),
    leases: std.atomic.Value(usize) = .init(0),
    failed_old: std.atomic.Value(bool) = .init(false),
    failed_new: std.atomic.Value(bool) = .init(false),

    fn store(self: *AtomicCacheEntry, file: StoredFile) void {
        self.retained_bytes.store(file.retainedBytes(), .release);
        self.last_used.store(file.last_used, .release);
        self.leases.store(file.leases, .release);
        self.failed_old.store(file.old == .fetch_failed, .release);
        self.failed_new.store(file.new == .fetch_failed, .release);
    }

    fn load(self: *const AtomicCacheEntry) CacheEntry {
        return .{
            .retained_bytes = self.retained_bytes.load(.acquire),
            .last_used = self.last_used.load(.acquire),
            .leases = self.leases.load(.acquire),
            .failed_old = self.failed_old.load(.acquire),
            .failed_new = self.failed_new.load(.acquire),
        };
    }
};

/// Project a completed result and the cache victims into private Frame inputs.
/// The caller keeps the result and all source content alive until publication.
pub fn previewAdmission(file_idx: usize, result: *const Result, policy: CachePolicy, focused: FileRange, entries: []CacheEntry, projection: Projection) void {
    projectView(file_idx, result.view(), projection);
    entries[file_idx].retained_bytes = result.retainedBytes();
    entries[file_idx].failed_old = result.old == .fetch_failed;
    entries[file_idx].failed_new = result.new == .fetch_failed;
    previewCacheEnforcement(policy, focused, entries, projection);
}

pub fn previewCacheEnforcement(policy: CachePolicy, focused: FileRange, entries: []CacheEntry, projection: Projection) void {
    const budget = if (!policy.enabled) 0 else if (policy.max_retained_bytes == 0) std.math.maxInt(usize) else policy.max_retained_bytes;
    while (true) {
        var total: usize = 0;
        var victim: ?usize = null;
        for (entries, 0..) |entry, index| {
            if (focused.contains(index) or entry.leases > 0) continue;
            total +|= entry.retained_bytes;
            if (entry.retained_bytes > 0 and (victim == null or entry.last_used < entries[victim.?].last_used)) victim = index;
        }
        if (total <= budget or victim == null) break;
        entries[victim.?].retained_bytes = 0;
        // An evicted File returns to its original side statuses on the next
        // projection. Only acquired text can be evicted here.
        clearText(victim.?, entries[victim.?], projection);
    }
}

fn clearText(index: usize, entry: CacheEntry, projection: Projection) void {
    const blobs: []bbr.diff.FileBlob = @constCast(projection.blobs);
    const highlights: []bbr.highlight.FileHighlights = @constCast(projection.highlights);
    const statuses: []bbr.diff.FileContent = @constCast(projection.content_statuses);
    if (blobs[index].old != null) {
        blobs[index].old = null;
        highlights[index].old = null;
        statuses[index].old = .{ .text = null };
    }
    if (blobs[index].new != null) {
        blobs[index].new = null;
        highlights[index].new = null;
        statuses[index].new = .{ .text = null };
    }
    if (entry.failed_old) statuses[index].old = .{ .text = null };
    if (entry.failed_new) statuses[index].new = .{ .text = null };
}

pub fn projectView(index: usize, view: FileView, projection: Projection) void {
    const blobs: []bbr.diff.FileBlob = @constCast(projection.blobs);
    const highlights: []bbr.highlight.FileHighlights = @constCast(projection.highlights);
    const statuses: []bbr.diff.FileContent = @constCast(projection.content_statuses);
    inline for (.{ "old", "new" }) |side| {
        switch (@field(view, side)) {
            .pending => @field(statuses[index], side) = .{ .text = null },
            .absent => @field(statuses[index], side) = null,
            .binary => |size| @field(statuses[index], side) = .{ .binary = size },
            .unavailable => |status| @field(statuses[index], side) = status,
            .fetch_failed => |err| @field(statuses[index], side) = .{ .unavailable = .{ .reason = .{ .acquisition_failed = err } } },
            .content => |content| {
                @field(blobs[index], side) = content.blob;
                @field(statuses[index], side) = .{ .text = content.blob.len };
                @field(highlights[index], side) = if (content.highlighting == .ready) content.highlighting.ready else null;
            },
        }
    }
}

pub const Storage = struct {
    allocator: Allocator,
    files: []StoredFile,
    blobs: []bbr.diff.FileBlob,
    highlights: []bbr.highlight.FileHighlights,
    content_statuses: []bbr.diff.FileContent,
    statuses: []bbr.highlight.FileHighlightStatus,
    errors: []SideErrors,
    cache_entries: []AtomicCacheEntry,
    cache: CachePolicy = .{},
    focused: FileRange = .{},
    recency: u64 = 0,
    retired: std.ArrayList(RetiredFile) = .empty,
    revision: u64 = 0,
    /// Every BuiltInGrammar that is ready in this process. Each readiness event `ready` adds to it.
    ready_grammars: bbr.highlight.GrammarSet,

    pub fn cacheEntries(self: *const Storage, allocator: Allocator) ![]CacheEntry {
        const entries = try allocator.alloc(CacheEntry, self.files.len);
        for (self.cache_entries, entries) |*stored, *entry| entry.* = stored.load();
        return entries;
    }

    pub fn init(allocator: Allocator, diff_files: []const bbr.diff.File, ready: bbr.highlight.GrammarSet) !Storage {
        const files = try allocator.alloc(StoredFile, diff_files.len);
        errdefer allocator.free(files);
        for (diff_files, 0..) |diff_file, i| {
            files[i] = .{
                .old = initialStoredSide(diff_file, .old),
                .new = initialStoredSide(diff_file, .new),
            };
            if (files[i].old != .pending and files[i].new != .pending) files[i].known_bytes = 0;
        }
        const blobs = try allocator.alloc(bbr.diff.FileBlob, diff_files.len);
        errdefer allocator.free(blobs);
        @memset(blobs, .{});
        const highlights = try allocator.alloc(bbr.highlight.FileHighlights, diff_files.len);
        errdefer allocator.free(highlights);
        @memset(highlights, .{});
        const content_statuses = try allocator.alloc(bbr.diff.FileContent, diff_files.len);
        errdefer allocator.free(content_statuses);
        for (diff_files, 0..) |diff_file, i| {
            content_statuses[i] = .{
                .old = if (diff_file.status == .added) null else diff_file.content.old,
                .new = if (diff_file.status == .removed) null else diff_file.content.new,
            };
        }
        const statuses = try allocator.alloc(bbr.highlight.FileHighlightStatus, diff_files.len);
        errdefer allocator.free(statuses);
        for (diff_files, 0..) |_, i| {
            statuses[i] = .{
                .old = initialHighlightState(files[i].old),
                .new = initialHighlightState(files[i].new),
            };
        }
        const errors = try allocator.alloc(SideErrors, diff_files.len);
        errdefer allocator.free(errors);
        @memset(errors, .{});
        const cache_entries = try allocator.alloc(AtomicCacheEntry, diff_files.len);
        errdefer allocator.free(cache_entries);
        @memset(cache_entries, .{});
        var storage: Storage = .{
            .allocator = allocator,
            .files = files,
            .blobs = blobs,
            .highlights = highlights,
            .content_statuses = content_statuses,
            .statuses = statuses,
            .errors = errors,
            .cache_entries = cache_entries,
            .ready_grammars = ready,
        };
        errdefer storage.retired.deinit(allocator);
        try storage.retired.ensureTotalCapacity(allocator, diff_files.len);
        return storage;
    }

    pub fn deinit(self: *Storage) void {
        for (self.retired.items) |*retired| retired.file.deinit();
        self.retired.deinit(self.allocator);
        for (self.files) |*stored_file| stored_file.deinit();
        self.allocator.free(self.files);
        self.allocator.free(self.blobs);
        self.allocator.free(self.highlights);
        self.allocator.free(self.content_statuses);
        self.allocator.free(self.statuses);
        self.allocator.free(self.errors);
        self.allocator.free(self.cache_entries);
        self.* = undefined;
    }

    pub const AdmissionError = error{ AlreadyTransferred, AlreadyAdmitted, FileOutOfRange, Stale };

    pub fn admit(self: *Storage, file_idx: usize, result: *Result) AdmissionError!void {
        _ = try self.stageAdmission(file_idx, result);
        self.commitCacheUpdate();
    }

    /// A re-highlight result is `Stale` when a side that it read is no longer the stored side,
    /// for example after an eviction.
    pub fn checkAdmission(self: *const Storage, file_idx: usize, result: *const Result) AdmissionError!void {
        if (file_idx >= self.files.len) return error.FileOutOfRange;
        if (result.old == .transferred or result.new == .transferred) return error.AlreadyTransferred;
        const stored = &self.files[file_idx];
        if (result.rehighlight) |replaced| {
            inline for (.{ "old", "new" }) |name| {
                const read: ?*OwnedSide = @field(replaced, name) orelse if (@field(result, name) == .owned) @field(result, name).owned else null;
                if (read) |side| {
                    const current = @field(stored, name);
                    if (current != .content or current.content != side) return error.Stale;
                }
            }
            return;
        }
        if ((stored.old != .pending and stored.old != .absent and stored.old != .binary and stored.old != .unavailable) or
            (stored.new != .pending and stored.new != .absent and stored.new != .binary and stored.new != .unavailable)) return error.AlreadyAdmitted;
    }

    pub fn stageAdmission(self: *Storage, file_idx: usize, result: *Result) AdmissionError!bool {
        if (result.rehighlight != null) return self.stageRehighlight(file_idx, result);
        std.debug.assert(self.retired.items.len == 0);
        try self.checkAdmission(file_idx, result);
        const stored = &self.files[file_idx];
        stored.old = transfer(&result.old);
        stored.new = transfer(&result.new);
        stored.known_bytes = stored.retainedBytes();
        self.projectSide(file_idx, .old);
        self.projectSide(file_idx, .new);
        self.revision +%= 1;
        return self.stageCacheEnforcement();
    }

    /// Swaps in the new sides of a re-highlight. A Read Lease keeps an old side, because `destroy`
    /// only drops the reference of the Storage.
    pub fn stageRehighlight(self: *Storage, file_idx: usize, result: *Result) AdmissionError!bool {
        std.debug.assert(self.retired.items.len == 0);
        try self.checkAdmission(file_idx, result);
        const stored = &self.files[file_idx];
        const replaced = result.rehighlight.?;
        inline for (.{ "old", "new" }) |name| if (@field(replaced, name) != null) {
            @field(stored, name).content.destroy();
            @field(stored, name) = transfer(&@field(result, name));
        };
        stored.rehighlighting = false;
        stored.known_bytes = stored.retainedBytes();
        self.projectSide(file_idx, .old);
        self.projectSide(file_idx, .new);
        self.revision +%= 1;
        return self.stageCacheEnforcement();
    }

    /// Marks the File as re-highlighting and retains each stored side for the request.
    pub fn startRehighlight(self: *Storage, file_idx: usize) RehighlightSource {
        std.debug.assert(self.enrichmentNeed(file_idx) == .rehighlight);
        const stored = &self.files[file_idx];
        stored.rehighlighting = true;
        return .{ .old = retainedSide(stored.old), .new = retainedSide(stored.new) };
    }

    pub fn configureCache(self: *Storage, policy: CachePolicy) void {
        self.revision +%= 1;
        self.cache = policy;
        _ = self.stageCacheEnforcement();
        self.commitCacheUpdate();
    }

    pub fn focus(self: *Storage, range: FileRange) void {
        _ = self.stageFocus(range);
        self.commitCacheUpdate();
    }

    pub fn stageFocus(self: *Storage, range: FileRange) bool {
        std.debug.assert(self.retired.items.len == 0);
        self.markFocused(range);
        return self.stageCacheEnforcement();
    }

    pub fn rollbackFocus(self: *Storage, previous: FileRange) void {
        self.rollbackCacheUpdate();
        self.focused = previous;
    }

    /// The destination Frame already uses these Files. Releasing search holds
    /// enforces the inactive cache budget after focus moves.
    pub fn focusAdmitted(self: *Storage, range: FileRange) void {
        std.debug.assert(self.retired.items.len == 0);
        if (std.meta.eql(self.focused, range)) return;
        self.markFocused(range);
    }

    fn markFocused(self: *Storage, range: FileRange) void {
        std.debug.assert(range.isEmpty() or range.end <= self.files.len);
        self.recency +|= 1;
        for (range.first..@max(range.first, range.end)) |file_idx| {
            self.files[file_idx].last_used = self.recency;
            self.cache_entries[file_idx].store(self.files[file_idx]);
        }
        self.focused = range;
        self.revision +%= 1;
    }

    pub fn commitCacheUpdate(self: *Storage) void {
        for (self.retired.items) |*retired| retired.file.deinit();
        self.retired.clearRetainingCapacity();
    }

    pub fn rollbackCacheUpdate(self: *Storage) void {
        while (self.retired.pop()) |retired| {
            std.debug.assert(self.files[retired.index].retainedBytes() == 0);
            self.files[retired.index] = retired.file;
            self.projectSide(retired.index, .old);
            self.projectSide(retired.index, .new);
        }
    }

    pub fn file(self: *const Storage, file_idx: usize) FileView {
        std.debug.assert(file_idx < self.files.len);
        return .{ .old = self.files[file_idx].old.view(), .new = self.files[file_idx].new.view() };
    }

    pub fn lease(self: *Storage, file_idx: usize) ReadLease {
        std.debug.assert(file_idx < self.files.len);
        const result = self.snapshot(file_idx);
        self.files[file_idx].leases += 1;
        self.cache_entries[file_idx].store(self.files[file_idx]);
        self.revision +%= 1;
        return result;
    }

    /// Retain immutable File content without changing cache policy. The caller
    /// can release this lease after the Session itself is replaced.
    pub fn snapshot(self: *const Storage, file_idx: usize) ReadLease {
        std.debug.assert(file_idx < self.files.len);
        const stored = &self.files[file_idx];
        const old = if (stored.old == .content) stored.old.content else null;
        const new = if (stored.new == .content) stored.new.content else null;
        if (old) |side| _ = side.references.fetchAdd(1, .acq_rel);
        if (new) |side| _ = side.references.fetchAdd(1, .acq_rel);
        return .{ .view = self.file(file_idx), .old = old, .new = new };
    }

    pub fn hold(self: *Storage, file_idx: usize) void {
        std.debug.assert(file_idx < self.files.len);
        self.files[file_idx].leases += 1;
        self.cache_entries[file_idx].store(self.files[file_idx]);
        self.revision +%= 1;
    }

    /// Keeps a File of an admission batch out of cache enforcement until every admission of the
    /// batch ends. Unlike a scan hold, it never outlives the batch. `finishLease` ends it.
    pub fn holdAdmission(self: *Storage, file_idx: usize) void {
        self.hold(file_idx);
    }

    /// Call on the Presentation thread before releasing the final borrowed content.
    pub fn finishLease(self: *Storage, file_idx: usize) bool {
        self.finishLeaseDeferred(file_idx);
        return self.stageCacheEnforcement();
    }

    /// Release cache protection without changing content borrowed by the Frame.
    /// Presentation stages enforcement on its Frame worker before eviction.
    pub fn finishLeaseDeferred(self: *Storage, file_idx: usize) void {
        std.debug.assert(self.files[file_idx].leases > 0);
        self.files[file_idx].leases -= 1;
        self.cache_entries[file_idx].store(self.files[file_idx]);
        self.revision +%= 1;
    }

    pub fn requiresCacheEnforcement(self: *const Storage, focused: FileRange) bool {
        return self.cachePressure(focused) != .within_budget;
    }

    /// Far over the budget means that the inactive Files exceed the budget by
    /// more than the larger of the budget and the floor. One cache update
    /// from there frees more than that excess. So the full Buffer build that
    /// publishes it pays for itself, also when the budget is smaller than
    /// one File. The floor is `far_over_budget_floor`. When Storage knows
    /// the bytes of every File, the floor is at most an eighth of them, so
    /// a small Review evicts too.
    pub const CachePressure = enum { within_budget, over_budget, far_over_budget };
    pub const far_over_budget_floor = 4 * 1024 * 1024;

    pub fn cachePressure(self: *const Storage, focused: FileRange) CachePressure {
        const budget = if (!self.cache.enabled) 0 else if (self.cache.max_retained_bytes == 0) std.math.maxInt(usize) else self.cache.max_retained_bytes;
        var total: usize = 0;
        var review_bytes: ?usize = 0;
        for (self.files, 0..) |*stored, index| {
            if (review_bytes) |bytes| review_bytes = if (stored.known_bytes) |known| bytes +| known else null;
            if (focused.contains(index) or stored.leases > 0) continue;
            total +|= stored.retainedBytes();
        }
        const floor = if (review_bytes) |bytes| @min(far_over_budget_floor, bytes / 8) else far_over_budget_floor;
        if (total > budget +| @max(budget, floor)) return .far_over_budget;
        if (total > budget) return .over_budget;
        return .within_budget;
    }

    pub fn len(self: *const Storage) usize {
        return self.files.len;
    }

    pub fn retainedBytes(self: *const Storage) usize {
        var total: usize = 0;
        for (self.files) |*stored_file| total +|= stored_file.retainedBytes();
        return total;
    }

    pub fn status(self: *const Storage, file_idx: usize) bbr.highlight.FileHighlightStatus {
        std.debug.assert(file_idx < self.statuses.len);
        return self.statuses[file_idx];
    }

    pub fn sideErrors(self: *const Storage, file_idx: usize) SideErrors {
        std.debug.assert(file_idx < self.errors.len);
        return self.errors[file_idx];
    }

    pub fn markLoading(self: *Storage, file_idx: usize) void {
        std.debug.assert(file_idx < self.statuses.len);
        if (self.statuses[file_idx].old == .pending) self.statuses[file_idx].old = .loading;
        if (self.statuses[file_idx].new == .pending) self.statuses[file_idx].new = .loading;
    }

    pub fn resetLoading(self: *Storage, file_idx: usize) void {
        std.debug.assert(file_idx < self.statuses.len);
        if (self.statuses[file_idx].old == .loading) self.statuses[file_idx].old = .pending;
        if (self.statuses[file_idx].new == .loading) self.statuses[file_idx].new = .pending;
    }

    /// Ends a re-highlight request of the File that Storage did not admit: canceled, discarded,
    /// failed, or dropped as stale.
    pub fn endRehighlight(self: *Storage, file_idx: usize) void {
        std.debug.assert(file_idx < self.files.len);
        self.files[file_idx].rehighlighting = false;
    }

    /// A re-highlight request of the File is queued or in flight.
    pub fn rehighlightInFlight(self: *const Storage, file_idx: usize) bool {
        std.debug.assert(file_idx < self.files.len);
        return self.files[file_idx].rehighlighting;
    }

    pub fn enrichmentNeed(self: *const Storage, file_idx: usize) EnrichmentNeed {
        std.debug.assert(file_idx < self.statuses.len);
        const file_status = self.statuses[file_idx];
        if (file_status.old == .pending or file_status.new == .pending) return .enrich;
        const stored = &self.files[file_idx];
        if (stored.rehighlighting) return .none;
        if (self.awaitsReady(stored.old) or self.awaitsReady(stored.new)) return .rehighlight;
        return .none;
    }

    fn awaitsReady(self: *const Storage, side: StoredSide) bool {
        return side == .content and side.content.awaiting.intersectWith(self.ready_grammars).count() != 0;
    }

    pub fn isTerminal(self: *const Storage, file_idx: usize) bool {
        std.debug.assert(file_idx < self.statuses.len);
        const file_status = self.statuses[file_idx];
        return sideIsTerminal(file_status.old) and sideIsTerminal(file_status.new);
    }

    pub fn projection(self: *const Storage) Projection {
        return .{ .blobs = self.blobs, .highlights = self.highlights, .content_statuses = self.content_statuses };
    }

    fn projectSide(self: *Storage, file_idx: usize, comptime which: enum { old, new }) void {
        self.cache_entries[file_idx].store(self.files[file_idx]);
        const stored = @field(self.files[file_idx], @tagName(which));
        const blob_slot = &@field(self.blobs[file_idx], @tagName(which));
        const highlight_slot = &@field(self.highlights[file_idx], @tagName(which));
        const content_status_slot = &@field(self.content_statuses[file_idx], @tagName(which));
        const status_slot = &@field(self.statuses[file_idx], @tagName(which));
        const error_slot = &@field(self.errors[file_idx], @tagName(which));
        blob_slot.* = null;
        highlight_slot.* = null;
        error_slot.* = null;
        switch (stored) {
            .pending => {
                content_status_slot.* = .{ .text = null };
                status_slot.* = .pending;
            },
            .absent => {
                content_status_slot.* = null;
                status_slot.* = .absent;
            },
            .binary => |size| {
                content_status_slot.* = .{ .binary = size };
                status_slot.* = .absent;
            },
            .unavailable => |known_status| {
                content_status_slot.* = known_status;
                status_slot.* = .absent;
            },
            .fetch_failed => |err| {
                content_status_slot.* = .{ .unavailable = .{ .reason = .{ .acquisition_failed = err } } };
                status_slot.* = .fetch_failed;
                error_slot.* = err;
            },
            .content => |content| {
                blob_slot.* = content.blob;
                content_status_slot.* = .{ .text = content.blob.len };
                switch (content.highlighting) {
                    .ready => |ready| {
                        highlight_slot.* = ready;
                        status_slot.* = .ready;
                    },
                    .skipped_too_large => status_slot.* = .skipped_too_large,
                    .failed => |err| {
                        status_slot.* = .highlight_failed;
                        error_slot.* = err;
                    },
                }
            },
        }
    }

    fn stageCacheEnforcement(self: *Storage) bool {
        const budget = if (!self.cache.enabled)
            0
        else if (self.cache.max_retained_bytes == 0)
            std.math.maxInt(usize)
        else
            self.cache.max_retained_bytes;
        var changed = false;
        while (self.inactiveRetainedBytes() > budget) {
            const victim = self.leastRecentlyUsedInactive() orelse break;
            self.stageCacheVictims(&.{victim});
            changed = true;
        }
        return changed;
    }

    /// The worker chose these victims against the checked cache revision.
    pub fn stageCacheVictims(self: *Storage, victims: []const usize) void {
        for (victims) |victim| {
            std.debug.assert(self.files[victim].leases == 0 and !self.focused.contains(victim));
            self.retired.appendAssumeCapacity(.{ .index = victim, .file = self.files[victim] });
            // The File keeps its other fields. A re-highlight in flight still owns `rehighlighting`.
            self.files[victim].old = retainedTerminalSide(self.files[victim].old);
            self.files[victim].new = retainedTerminalSide(self.files[victim].new);
            self.projectSide(victim, .old);
            self.projectSide(victim, .new);
            self.revision +%= 1;
        }
    }

    fn inactiveRetainedBytes(self: *const Storage) usize {
        var total: usize = 0;
        for (self.files, 0..) |*stored_file, file_idx| {
            if (self.focused.contains(file_idx)) continue;
            if (stored_file.leases > 0) continue;
            total +|= stored_file.retainedBytes();
        }
        return total;
    }

    fn leastRecentlyUsedInactive(self: *const Storage) ?usize {
        var victim: ?usize = null;
        for (self.files, 0..) |*stored_file, file_idx| {
            if (self.focused.contains(file_idx)) continue;
            if (stored_file.leases > 0) continue;
            if (stored_file.retainedBytes() == 0) continue;
            if (victim == null or stored_file.last_used < self.files[victim.?].last_used) victim = file_idx;
        }
        return victim;
    }
};

const RetiredFile = struct {
    index: usize,
    file: StoredFile,
};

pub const EnrichmentNeed = enum { none, enrich, rehighlight };

fn sideIsTerminal(state: bbr.highlight.SideState) bool {
    return switch (state) {
        .pending, .loading => false,
        .absent, .ready, .skipped_too_large, .fetch_failed, .highlight_failed => true,
    };
}

fn transfer(side: *SideResult) StoredSide {
    const stored: StoredSide = switch (side.*) {
        .absent => .absent,
        .binary => |size| .{ .binary = size },
        .unavailable => |status| .{ .unavailable = status },
        .fetch_failed => |err| .{ .fetch_failed = err },
        .owned => |owned| .{ .content = owned },
        .transferred => unreachable,
    };
    side.* = .transferred;
    return stored;
}

fn initialStoredSide(file: bbr.diff.File, comptime which: enum { old, new }) StoredSide {
    if (which == .old and file.status == .added or which == .new and file.status == .removed) return .absent;
    const status = @field(file.content, @tagName(which)) orelse return .pending;
    return switch (status) {
        .binary => |size| .{ .binary = size },
        .text => .pending,
        .unavailable => .{ .unavailable = status },
    };
}

fn initialHighlightState(side: StoredSide) bbr.highlight.SideState {
    return switch (side) {
        .absent, .binary, .unavailable => .absent,
        .pending => .pending,
        .fetch_failed => .fetch_failed,
        .content => .ready,
    };
}

fn retainedSide(side: StoredSide) SideResult {
    return switch (side) {
        .pending => unreachable,
        .absent => .absent,
        .binary => |size| .{ .binary = size },
        .unavailable => |status| .{ .unavailable = status },
        .fetch_failed => |err| .{ .fetch_failed = err },
        .content => |content| owned: {
            _ = content.references.fetchAdd(1, .acq_rel);
            break :owned .{ .owned = content };
        },
    };
}

fn retainedTerminalSide(side: StoredSide) StoredSide {
    return switch (side) {
        .absent => .absent,
        .binary => |size| .{ .binary = size },
        .unavailable => |status| .{ .unavailable = status },
        else => .pending,
    };
}

const testing = std.testing;

test "File content enters the TUI line by line with spans on visible columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capture = bbr.highlight.Capture.init(0, "keyword");
    // An OSC that runs past its LF hides only its introducer, so each line keeps its own text.
    var spans = [_]bbr.highlight.Span{
        .{ .line = 1, .start = 0, .end = 3, .capture = capture },
        .{ .line = 1, .start = 2, .end = 4, .capture = capture },
        .{ .line = 1, .start = 4, .end = 6, .capture = capture },
        .{ .line = 2, .start = 1, .end = 2, .capture = capture },
        .{ .line = 3, .start = 0, .end = 4, .capture = capture },
    };
    const visible = try sanitizeBlob(a, "a\x1b[1mb\r\n\x1b]0;x\ny\x07\nkeep\n", &spans);
    try testing.expectEqualStrings("ab\n]0;x\ny\nkeep\n", visible.blob);
    // A span inside the CSI sequence has no visible column left, so it goes.
    try testing.expectEqualSlices(bbr.highlight.Span, &.{
        .{ .line = 1, .start = 0, .end = 1, .capture = capture },
        .{ .line = 1, .start = 1, .end = 2, .capture = capture },
        .{ .line = 2, .start = 0, .end = 1, .capture = capture },
        .{ .line = 3, .start = 0, .end = 1, .capture = capture },
    }, visible.spans);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const blob = "plain\n\tcode \xe2\x80\x9cq\xe2\x80\x9d\n";
    var plain_spans = [_]bbr.highlight.Span{.{ .line = 2, .start = 1, .end = 5, .capture = capture }};
    const plain = try sanitizeBlob(failing.allocator(), blob, &plain_spans);
    try testing.expect(plain.blob.ptr == blob.ptr);
    try testing.expectEqualSlices(bbr.highlight.Span, &plain_spans, plain.spans);
}

test "remote File Enrichment bounds rate-limit retry delays" {
    try testing.expectEqual(@as(i64, 1000), rateLimitRetryMs(null));
    try testing.expectEqual(@as(i64, 1), rateLimitRetryMs(1));
    try testing.expectEqual(@as(i64, 5000), rateLimitRetryMs(5000));
    try testing.expectEqual(@as(i64, 5000), rateLimitRetryMs(5001));
    try testing.expectEqual(@as(i64, 5000), rateLimitRetryMs(std.math.maxInt(u64)));
}

test "File read lease pins both versions across budget enforcement and Session storage destruction" {
    var files = [_]bbr.diff.File{
        .{ .old_path = "/dev/null", .new_path = "a.zig", .status = .added, .hunks = &.{} },
        .{ .old_path = "/dev/null", .new_path = "b.zig", .status = .added, .hunks = &.{} },
    };
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    var first = try ownedAddedResult(testing.allocator, "first");
    defer first.deinit();
    try storage.admit(0, &first);
    var lease = storage.lease(0);
    storage.configureCache(.{ .max_retained_bytes = 1 });
    try testing.expectEqualStrings("first", storage.file(0).new.content.blob);
    var second = try ownedAddedResult(testing.allocator, "second");
    defer second.deinit();
    try storage.admit(1, &second);
    try testing.expectEqualStrings("first", lease.view.new.content.blob);
    storage.deinit();
    try testing.expectEqualStrings("first", lease.view.new.content.blob);
    lease.release();
}

test "File read lease release restores inactive cache budget while focused File stays protected" {
    const files = test_files;
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    storage.focus(.single(1));
    var first = try ownedAddedResult(testing.allocator, "first");
    defer first.deinit();
    try storage.admit(0, &first);
    var lease = storage.lease(0);
    var second = try ownedAddedResult(testing.allocator, "second");
    defer second.deinit();
    try storage.admit(1, &second);
    storage.configureCache(.{ .max_retained_bytes = 1 });
    try testing.expect(storage.file(0).new == .content);
    try testing.expect(storage.file(1).new == .content);
    _ = storage.finishLease(0);
    storage.commitCacheUpdate();
    try testing.expect(storage.file(0).new == .pending);
    try testing.expect(storage.file(1).new == .content);
    try testing.expectEqualStrings("first", lease.view.new.content.blob);
    lease.release();
}

test "File snapshot survives cache eviction without a Storage lease" {
    const files = test_files;
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    var first = try ownedAddedResult(testing.allocator, "first");
    defer first.deinit();
    try storage.admit(0, &first);
    var snapshot = storage.snapshot(0);
    storage.configureCache(.{ .max_retained_bytes = 1 });
    try testing.expect(storage.file(0).new == .pending);
    try testing.expectEqualStrings("first", snapshot.view.new.content.blob);
    storage.deinit();
    try testing.expectEqualStrings("first", snapshot.view.new.content.blob);
    snapshot.release();
}

test "remote File Enrichment retries transient source failures once in the File slot" {
    for ([_]u16{ 429, 503, 0 }) |status| {
        const responses = [_]bbr.http.Canned{
            .{ .status = status, .retry_after_ms = 1, .body = "try later", .send_error = if (status == 0) error.ConnectionReset else null },
            .{ .status = 200, .body = "needle\n" },
        };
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
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        const client = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" }).withDiagnostics(sink.handle(.file_enrichment, .{}));
        var plain: bbr.highlight.PlainHighlighter = .{};
        var result = try enrichConcurrent(testing.io, testing.allocator, client, plain.highlighter(), .{
            .repo = "repo",
            .status = .added,
            .source_commit = "source",
            .destination_commit = "base",
            .old_path = "/dev/null",
            .new_path = "a.zig",
            .max_file_bytes = 0,
        });
        defer result.deinit();
        try testing.expectEqualStrings("needle\n", result.new.owned.blob);
        try testing.expectEqual(@as(usize, 2), fake.callCount());
        // The retry hides the first failure from every caller, so it has its own record.
        try testing.expectEqual(@as(u64, 1), sink.sequence);
    }
    const refused = [_]bbr.http.Canned{.{ .status = 401, .body = "unauthorized" }};
    var fake: bbr.http.FakeHttpClient = .{ .responses = &refused };
    const client = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var plain: bbr.highlight.PlainHighlighter = .{};
    var result = try enrichConcurrent(testing.io, testing.allocator, client, plain.highlighter(), .{
        .repo = "repo",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "base",
        .old_path = "/dev/null",
        .new_path = "a.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();
    try testing.expectEqual(error.Unauthorized, result.new.fetch_failed);
    try testing.expectEqual(@as(usize, 1), fake.callCount());
}

fn oneTestFile(status: bbr.diff.FileStatus) [1]bbr.diff.File {
    return .{.{ .old_path = "src/main.ts", .new_path = "src/main.ts", .status = status, .hunks = &.{} }};
}

const test_files = [_]bbr.diff.File{
    .{ .old_path = "/dev/null", .new_path = "a.zig", .status = .added, .hunks = &.{} },
    .{ .old_path = "/dev/null", .new_path = "b.zig", .status = .added, .hunks = &.{} },
    .{ .old_path = "/dev/null", .new_path = "c.zig", .status = .added, .hunks = &.{} },
};

fn ownedAddedResult(backing: Allocator, blob: []const u8) !Result {
    const side = try backing.create(OwnedSide);
    errdefer backing.destroy(side);
    side.references = .init(1);
    side.arena = std.heap.ArenaAllocator.init(backing);
    errdefer side.arena.deinit();
    side.blob = try side.arena.allocator().dupe(u8, blob);
    side.authored = side.blob;
    side.awaiting = .initEmpty();
    side.highlighting = .{ .ready = .{ .spans = &.{} } };
    side.retained_bytes = side.blob.len;
    return .{ .old = .absent, .new = .{ .owned = side } };
}

const ScriptedHighlighter = struct {
    calls: usize = 0,
    scratch_bytes: usize = 0,

    fn highlighter(self: *ScriptedHighlighter) bbr.highlight.Highlighter {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: bbr.highlight.Highlighter.VTable = .{ .highlight = highlight };

    fn highlight(ptr: *anyopaque, allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator, _: []const u8, _: []const u8, _: bbr.diagnostics.Handle, _: bbr.highlight.RequestKind) anyerror!bbr.highlight.HighlightResult {
        const self: *ScriptedHighlighter = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        const scratch = try scratch_allocator.alloc(u8, self.scratch_bytes);
        std.mem.doNotOptimizeAway(scratch);
        const spans = try allocator.alloc(bbr.highlight.Span, 1);
        spans[0] = .{
            .line = 1,
            .start = 0,
            .end = 5,
            .capture = bbr.highlight.Capture.init(0, "keyword"),
        };
        return .{ .spans = spans };
    }
};

const FailingHighlighter = struct {
    fn highlighter(self: *FailingHighlighter) bbr.highlight.Highlighter {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: bbr.highlight.Highlighter.VTable = .{ .highlight = highlight };

    fn highlight(_: *anyopaque, _: std.mem.Allocator, _: std.mem.Allocator, _: []const u8, _: []const u8, _: bbr.diagnostics.Handle, _: bbr.highlight.RequestKind) anyerror!bbr.highlight.HighlightResult {
        return error.InvalidCapture;
    }
};

const CountingBlobSource = struct {
    calls: usize = 0,

    fn source(self: *CountingBlobSource) BlobSource {
        return .{ .ptr = self, .read_fn = read };
    }

    fn read(ptr: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: bbr.diagnostics.Handle) anyerror![]u8 {
        const self: *CountingBlobSource = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        return error.UnexpectedRead;
    }
};

const ExpectedBlob = struct { commit: []const u8, path: []const u8, bytes: []const u8 };

const ExpectedBlobSource = struct {
    expected: []const ExpectedBlob,
    calls: usize = 0,

    fn source(self: *ExpectedBlobSource) BlobSource {
        return .{ .ptr = self, .read_fn = read };
    }

    fn read(ptr: *anyopaque, allocator: Allocator, commit: []const u8, path: []const u8, _: bbr.diagnostics.Handle) anyerror![]u8 {
        const self: *ExpectedBlobSource = @ptrCast(@alignCast(ptr));
        if (self.calls >= self.expected.len) return error.UnexpectedRead;
        const expected = self.expected[self.calls];
        self.calls += 1;
        if (!std.mem.eql(u8, expected.commit, commit)) return error.UnexpectedCommit;
        if (!std.mem.eql(u8, expected.path, path)) return error.UnexpectedPath;
        return allocator.dupe(u8, expected.bytes);
    }
};

const OverlapBlobSource = struct {
    calls: std.atomic.Value(usize) = .init(0),
    active: std.atomic.Value(usize) = .init(0),
    max_active: std.atomic.Value(usize) = .init(0),

    fn source(self: *OverlapBlobSource) BlobSource {
        return .{ .ptr = self, .read_fn = read };
    }

    fn read(ptr: *anyopaque, allocator: Allocator, commit: []const u8, _: []const u8, _: bbr.diagnostics.Handle) anyerror![]u8 {
        const self: *OverlapBlobSource = @ptrCast(@alignCast(ptr));
        _ = self.calls.fetchAdd(1, .acq_rel);
        const active = self.active.fetchAdd(1, .acq_rel) + 1;
        defer _ = self.active.fetchSub(1, .acq_rel);
        if (active == 2) self.max_active.store(2, .release);
        if (std.mem.eql(u8, commit, "destination")) {
            while (self.calls.load(.acquire) < 2) std.atomic.spinLoopHint();
        }
        return allocator.dupe(u8, if (std.mem.eql(u8, commit, "destination")) "old\n" else "new\n");
    }
};

test "an added File transfers its enriched new side into Session storage" {
    const responses = [_]bbr.http.Canned{.{ .status = 200, .body = "const answer = 42;\n" }};
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var scripted = ScriptedHighlighter{};

    var result = try enrich(testing.allocator, bb, scripted.highlighter(), .{
        .repo = "repo",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "/dev/null",
        .new_path = "src/main.ts",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = oneTestFile(.added);
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);

    const projected = storage.file(0);
    try testing.expect(projected.old == .absent);
    try testing.expectEqualStrings("const answer = 42;\n", projected.new.content.blob);
    try testing.expectEqual(@as(usize, 1), projected.new.content.highlighting.ready.spans.len);
    try testing.expectEqual(bbr.highlight.CaptureRole.keyword, projected.new.content.highlighting.ready.spans[0].capture.role);
    try testing.expectError(error.AlreadyTransferred, storage.admit(0, &result));
}

test "File Enrichment releases Highlighter scratch before it retains a side" {
    const responses = [_]bbr.http.Canned{.{ .status = 200, .body = "const answer = 42;\n" }};
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var scripted: ScriptedHighlighter = .{ .scratch_bytes = 1024 * 1024 };

    var result = try enrich(testing.allocator, bb, scripted.highlighter(), .{
        .repo = "repo",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "/dev/null",
        .new_path = "src/main.ts",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    try testing.expect(result.new.owned.retained_bytes < scripted.scratch_bytes);
    try testing.expectEqualStrings("const answer = 42;\n", result.new.owned.blob);
    try testing.expectEqual(@as(usize, 1), result.new.owned.highlighting.ready.spans.len);
}

test "local Git blob source uses the same File Enrichment pipeline" {
    const added_fixtures = [_]bbr.git.FakeGitClient.BlobFixture{.{
        .commit = "source",
        .path = "src/local.zig",
        .outcome = .{ .content = "const local = true;\n" },
    }};
    var fake_git: bbr.git.FakeGitClient = .{ .blob_fixtures = &added_fixtures };
    var source: GitBlobSource = .{ .client = fake_git.gitClient() };
    var plain: bbr.highlight.PlainHighlighter = .{};
    var result = try enrichFrom(testing.allocator, source.source(), plain.highlighter(), .{
        .repo = "",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "/dev/null",
        .new_path = "src/local.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = [_]bbr.diff.File{.{ .old_path = "/dev/null", .new_path = "src/local.zig", .status = .added, .hunks = &.{} }};
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);
    try testing.expectEqualStrings("const local = true;\n", storage.file(0).new.content.blob);
    try testing.expectEqual(@as(usize, 1), fake_git.blob_calls);

    const removed_fixtures = [_]bbr.git.FakeGitClient.BlobFixture{.{
        .commit = "destination",
        .path = "src/removed.zig",
        .outcome = .{ .content = "removed\n" },
    }};
    var removed_git: bbr.git.FakeGitClient = .{ .blob_fixtures = &removed_fixtures };
    var removed_source: GitBlobSource = .{ .client = removed_git.gitClient() };
    var removed = try enrichFrom(testing.allocator, removed_source.source(), plain.highlighter(), .{
        .repo = "",
        .status = .removed,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "src/removed.zig",
        .new_path = "/dev/null",
        .max_file_bytes = 0,
    });
    defer removed.deinit();
    try testing.expectEqualStrings("removed\n", removed.old.owned.blob);
    try testing.expect(removed.new == .absent);
    try testing.expectEqual(@as(usize, 1), removed_git.blob_calls);

    const removed_files = [_]bbr.diff.File{.{ .old_path = "src/removed.zig", .new_path = "/dev/null", .status = .removed, .hunks = &.{} }};
    var removed_storage = try Storage.init(testing.allocator, &removed_files, .initFull());
    defer removed_storage.deinit();
    try removed_storage.admit(0, &removed);
    try testing.expectEqual(@as(?usize, "removed\n".len), removed_storage.projection().content_statuses[0].old.?.text);
}

test "empty local Git content is text with a zero byte size" {
    const fixtures = [_]bbr.git.FakeGitClient.BlobFixture{.{
        .commit = "source",
        .path = "empty.txt",
        .outcome = .{ .content = "" },
    }};
    var fake_git: bbr.git.FakeGitClient = .{ .blob_fixtures = &fixtures };
    var source: GitBlobSource = .{ .client = fake_git.gitClient() };
    var plain: bbr.highlight.PlainHighlighter = .{};
    var result = try enrichFrom(testing.allocator, source.source(), plain.highlighter(), .{
        .repo = "",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "base",
        .old_path = "/dev/null",
        .new_path = "empty.txt",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = [_]bbr.diff.File{.{ .old_path = "/dev/null", .new_path = "empty.txt", .status = .added, .hunks = &.{} }};
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);
    try testing.expectEqual(@as(?usize, 0), storage.projection().content_statuses[0].new.?.text);
    try testing.expectEqual(@as(usize, 0), storage.file(0).new.content.blob.len);
}

test "local Git content keeps each side independent and uses exact commits and paths" {
    const invalid = [_]u8{ 0xff, 0x80, 0x00 };
    const fixtures = [_]bbr.git.FakeGitClient.BlobFixture{
        .{ .commit = "base", .path = "src/old name.zig", .outcome = .{ .content = invalid[0..] } },
        .{ .commit = "source", .path = "src/new name.zig", .outcome = .{ .content = "const current = true;\n" } },
    };
    var fake_git: bbr.git.FakeGitClient = .{ .blob_fixtures = &fixtures };
    var source: GitBlobSource = .{ .client = fake_git.gitClient() };
    var scripted = ScriptedHighlighter{};
    var result = try enrichFrom(testing.allocator, source.source(), scripted.highlighter(), .{
        .repo = "",
        .status = .renamed,
        .source_commit = "source",
        .destination_commit = "base",
        .old_path = "src/old name.zig",
        .new_path = "src/new name.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = [_]bbr.diff.File{.{
        .old_path = "src/old name.zig",
        .new_path = "src/new name.zig",
        .status = .renamed,
        .hunks = &.{},
    }};
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);

    const content = storage.projection().content_statuses[0];
    try testing.expect(content.old.? == .unavailable);
    try testing.expect(content.old.?.unavailable.reason == .invalid_utf8);
    try testing.expectEqual(@as(?usize, invalid.len), content.old.?.unavailable.byte_size);
    try testing.expectEqual(@as(?usize, "const current = true;\n".len), content.new.?.text);
    try testing.expectEqualStrings("const current = true;\n", storage.file(0).new.content.blob);
    try testing.expectEqual(@as(usize, 1), scripted.calls);
    try testing.expectEqual(@as(usize, 2), fake_git.blob_calls);
}

test "diagnostics local acquisition and Highlighting failures retain their own File sides" {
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
    const fixtures = [_]bbr.git.FakeGitClient.BlobFixture{
        .{ .commit = "base", .path = "src/main.zig", .outcome = .{ .failure = error.BlobNotFound } },
        .{ .commit = "source", .path = "src/main.zig", .outcome = .{ .content = "readable\n" } },
    };
    var fake_git: bbr.git.FakeGitClient = .{ .blob_fixtures = &fixtures };
    var source: GitBlobSource = .{ .client = fake_git.gitClient() };
    var failing = FailingHighlighter{};
    var result = try enrichFrom(testing.allocator, source.source(), failing.highlighter(), .{
        .diagnostic = sink.handle(.file_enrichment, .{ .command_id = 17, .session_epoch = 19, .file_index = 23 }),
        .repo = "",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "base",
        .old_path = "src/main.zig",
        .new_path = "src/main.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = oneTestFile(.modified);
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);

    const content = storage.projection().content_statuses[0];
    try testing.expect(content.old.? == .unavailable);
    try testing.expect(content.old.?.unavailable.reason == .acquisition_failed);
    try testing.expectEqual(error.BlobNotFound, content.old.?.unavailable.reason.acquisition_failed);
    try testing.expectEqual(@as(?usize, "readable\n".len), content.new.?.text);
    try testing.expectEqualStrings("readable\n", storage.file(0).new.content.blob);
    try testing.expect(storage.file(0).new.content.highlighting == .failed);
    _ = sink.setEnabled(false);
    var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
    defer testing.allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var fetch_recorded = false;
    var highlight_recorded = false;
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "BlobNotFound") != null) {
            fetch_recorded = true;
            try testing.expect(std.mem.indexOf(u8, line, "side=old") != null);
        }
        if (std.mem.indexOf(u8, line, "InvalidCapture") != null) {
            highlight_recorded = true;
            try testing.expect(std.mem.indexOf(u8, line, "side=new") != null);
        }
        if (std.mem.indexOf(u8, line, "BlobNotFound") != null or std.mem.indexOf(u8, line, "InvalidCapture") != null) {
            for ([_][]const u8{ "command_id=17", "session_epoch=19", "file_index=23" }) |needle|
                try testing.expect(std.mem.indexOf(u8, line, needle) != null);
        }
    }
    try testing.expect(fetch_recorded and highlight_recorded);
    try testing.expect(std.mem.indexOf(u8, bytes, "src/main.zig") == null);
}

test "fetched content remains usable when Highlighting fails" {
    const responses = [_]bbr.http.Canned{.{ .status = 200, .body = "const answer = 42;\n" }};
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var failing = FailingHighlighter{};

    var result = try enrich(testing.allocator, bb, failing.highlighter(), .{
        .repo = "repo",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "/dev/null",
        .new_path = "src/main.ts",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = oneTestFile(.added);
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);

    const projected = storage.file(0);
    try testing.expectEqualStrings("const answer = 42;\n", projected.new.content.blob);
    try testing.expect(projected.new.content.highlighting == .failed);
    try testing.expectEqual(error.InvalidCapture, projected.new.content.highlighting.failed);
}

test "a failed old-side fetch does not suppress the enriched new side" {
    const responses = [_]bbr.http.Canned{
        .{ .status = 404, .body = "" },
        .{ .status = 200, .body = "const current = true;\n" },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var scripted = ScriptedHighlighter{};

    var result = try enrich(testing.allocator, bb, scripted.highlighter(), .{
        .repo = "repo",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "src/main.ts",
        .new_path = "src/main.ts",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = oneTestFile(.modified);
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);

    const projected = storage.file(0);
    try testing.expect(projected.old == .fetch_failed);
    try testing.expectEqual(error.NotFound, projected.old.fetch_failed);
    try testing.expectEqualStrings("const current = true;\n", projected.new.content.blob);
    try testing.expect(projected.new.content.highlighting == .ready);
}

test "File Enrichment requests each present side from its exact commit and path" {
    const expected = [_]ExpectedBlob{
        .{ .commit = "destination", .path = "src/old name.zig", .bytes = "old\n" },
        .{ .commit = "source", .path = "src/new name.zig", .bytes = "new\n" },
    };
    var source: ExpectedBlobSource = .{ .expected = &expected };
    var plain: bbr.highlight.PlainHighlighter = .{};
    var result = try enrichFrom(testing.allocator, source.source(), plain.highlighter(), .{
        .repo = "",
        .status = .renamed,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "src/old name.zig",
        .new_path = "src/new name.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();
    try testing.expectEqual(@as(usize, 2), source.calls);
    try testing.expectEqualStrings("old\n", result.old.owned.blob);
    try testing.expectEqualStrings("new\n", result.new.owned.blob);
}

test "remote File Enrichment overlaps at most two present sides" {
    var source: OverlapBlobSource = .{};
    var plain: bbr.highlight.PlainHighlighter = .{};
    var result = try enrichFromConcurrent(testing.io, std.heap.page_allocator, source.source(), plain.highlighter(), .{
        .repo = "repo",
        .status = .renamed,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "old.zig",
        .new_path = "new.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    try testing.expectEqual(@as(usize, 2), source.calls.load(.acquire));
    try testing.expect(source.max_active.load(.acquire) <= 2);
    try testing.expectEqualStrings("old\n", result.old.owned.blob);
    try testing.expectEqualStrings("new\n", result.new.owned.blob);
}

test "File Enrichment does not request absent sides" {
    const added_expected = [_]ExpectedBlob{.{ .commit = "source", .path = "new.zig", .bytes = "new" }};
    var added_source: ExpectedBlobSource = .{ .expected = &added_expected };
    var plain: bbr.highlight.PlainHighlighter = .{};
    var added = try enrichFrom(testing.allocator, added_source.source(), plain.highlighter(), .{
        .repo = "",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "/dev/null",
        .new_path = "new.zig",
        .max_file_bytes = 0,
    });
    defer added.deinit();
    try testing.expect(added.old == .absent);
    try testing.expectEqual(@as(usize, 1), added_source.calls);

    const removed_expected = [_]ExpectedBlob{.{ .commit = "destination", .path = "old.zig", .bytes = "old" }};
    var removed_source: ExpectedBlobSource = .{ .expected = &removed_expected };
    var removed = try enrichFrom(testing.allocator, removed_source.source(), plain.highlighter(), .{
        .repo = "",
        .status = .removed,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "old.zig",
        .new_path = "/dev/null",
        .max_file_bytes = 0,
    });
    defer removed.deinit();
    try testing.expect(removed.new == .absent);
    try testing.expectEqual(@as(usize, 1), removed_source.calls);
}

test "invalid UTF-8 makes only its side unavailable with exact byte size" {
    const invalid = [_]u8{ 0xff, 0x80, 0x00 };
    const expected = [_]ExpectedBlob{
        .{ .commit = "destination", .path = "old.zig", .bytes = invalid[0..] },
        .{ .commit = "source", .path = "new.zig", .bytes = "" },
    };
    var source: ExpectedBlobSource = .{ .expected = &expected };
    var scripted = ScriptedHighlighter{};
    var result = try enrichFrom(testing.allocator, source.source(), scripted.highlighter(), .{
        .repo = "",
        .status = .renamed,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "old.zig",
        .new_path = "new.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();
    try testing.expect(result.old == .unavailable);
    try testing.expect(result.old.unavailable.unavailable.reason == .invalid_utf8);
    try testing.expectEqual(@as(?usize, 3), result.old.unavailable.unavailable.byte_size);
    try testing.expectEqual(@as(usize, 0), result.new.owned.blob.len);
    try testing.expectEqual(@as(usize, 1), scripted.calls);
}

test "invalid remote paths become typed unavailable sides" {
    var fake: bbr.http.FakeHttpClient = .{ .body = "must not be read" };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var plain: bbr.highlight.PlainHighlighter = .{};
    var result = try enrich(testing.allocator, bb, plain.highlighter(), .{
        .repo = "repo",
        .status = .renamed,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "../old.zig",
        .new_path = "new.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();
    try testing.expect(result.old == .unavailable);
    try testing.expect(result.old.unavailable.unavailable.reason == .invalid_path);
    try testing.expectEqualStrings("must not be read", result.new.owned.blob);
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "each classified ApiError stays on its failed side" {
    const cases = [_]struct { status: u16, expected: anyerror }{
        .{ .status = 400, .expected = error.BadRequest },
        .{ .status = 401, .expected = error.Unauthorized },
        .{ .status = 403, .expected = error.Forbidden },
        .{ .status = 404, .expected = error.NotFound },
        .{ .status = 409, .expected = error.Conflict },
        .{ .status = 429, .expected = error.RateLimited },
        .{ .status = 503, .expected = error.ServerError },
        .{ .status = 302, .expected = error.UnexpectedStatus },
    };
    for (cases) |case| {
        const responses = [_]bbr.http.Canned{
            .{ .status = case.status, .body = "failure" },
            .{ .status = 200, .body = "new" },
        };
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
        var plain: bbr.highlight.PlainHighlighter = .{};
        var result = try enrich(testing.allocator, bb, plain.highlighter(), .{
            .repo = "repo",
            .status = .modified,
            .source_commit = "source",
            .destination_commit = "destination",
            .old_path = "file.zig",
            .new_path = "file.zig",
            .max_file_bytes = 0,
        });
        defer result.deinit();
        try testing.expect(result.old == .fetch_failed);
        try testing.expectEqual(case.expected, result.old.fetch_failed);
        try testing.expectEqualStrings("new", result.new.owned.blob);
    }
}

test "a retried remote blob read records its first attempt with the File side" {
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
    const responses = [_]bbr.http.Canned{
        .{ .status = 503, .body = "failure" },
        .{ .status = 200, .body = "new" },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var remote: RemoteBlobSource = .{ .client = bb, .repo = "repo", .retry_io = testing.io };
    const handle = sideDiagnostic(sink.handle(.file_enrichment, .{ .command_id = 17 }), .new);
    const blob = try remote.source().read(testing.allocator, "source", "file.zig", handle);
    defer testing.allocator.free(blob);
    try testing.expectEqualStrings("new", blob);
    _ = sink.setEnabled(false);
    var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
    defer testing.allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    var records: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        records += 1;
        for ([_][]const u8{ "command_id=17", "side=new", "attempt=1" }) |needle|
            try testing.expect(std.mem.indexOf(u8, line, needle) != null);
    }
    try testing.expect(records > 0);
}

test "diagnostics a transport OutOfMemory on one File side keeps its phase in the boundary record" {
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
    const responses = [_]bbr.http.Canned{
        .{ .request_key = "/destination/", .send_error = error.OutOfMemory, .send_phase = .receive_body },
        .{ .request_key = "/source/", .status = 200, .body = "new" },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var leaf: ?bbr.diagnostic.Leaf = null;
    const boundary = sink.handle(.file_enrichment, .{ .command_id = 5 }).withLeaf(&leaf);
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" }).withDiagnostics(boundary);
    var plain: bbr.highlight.PlainHighlighter = .{};
    try testing.expectError(error.OutOfMemory, enrichConcurrent(testing.io, testing.allocator, bb, plain.highlighter(), .{
        .repo = "repo",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "file.zig",
        .new_path = "file.zig",
        .max_file_bytes = 0,
        .diagnostic = boundary,
    }));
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
    try testing.expect(std.mem.indexOf(u8, only, "operation=file_enrichment phase=receive_body source=tui/file_enrichment.zig:") != null);
    try testing.expect(std.mem.endsWith(u8, only, "cause=zig error=OutOfMemory"));
}

test "diagnostics a second File side that fails with OutOfMemory has its own record" {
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
    const responses = [_]bbr.http.Canned{
        .{ .request_key = "/destination/", .send_error = error.OutOfMemory, .send_phase = .receive_body },
        .{ .request_key = "/source/", .send_error = error.OutOfMemory, .send_phase = .send_body },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    var leaf: ?bbr.diagnostic.Leaf = null;
    const boundary = sink.handle(.file_enrichment, .{ .command_id = 6 }).withLeaf(&leaf);
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" }).withDiagnostics(boundary);
    var plain: bbr.highlight.PlainHighlighter = .{};
    try testing.expectError(error.OutOfMemory, enrichConcurrent(testing.io, testing.allocator, bb, plain.highlighter(), .{
        .repo = "repo",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "file.zig",
        .new_path = "file.zig",
        .max_file_bytes = 0,
        .diagnostic = boundary,
    }));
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
    const dropped = lines.next() orelse return error.TestUnexpectedResult;
    const returned = lines.next() orelse return error.TestUnexpectedResult;
    try testing.expect(lines.next() == null);
    try testing.expect(std.mem.indexOf(u8, dropped, "operation=file_enrichment phase=send_body ") != null);
    try testing.expect(std.mem.indexOf(u8, dropped, "side=new") != null);
    try testing.expect(std.mem.endsWith(u8, dropped, "cause=zig error=OutOfMemory"));
    try testing.expect(std.mem.indexOf(u8, returned, "operation=file_enrichment phase=receive_body ") != null);
    try testing.expect(std.mem.endsWith(u8, returned, "cause=zig error=OutOfMemory"));
}

test "diagnostics a failed local blob read keeps the git termination in the record of its File side" {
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
    // The file system root is not inside a Git worktree, so git show exits with 128.
    var git = bbr.git.ShellGitClient.init(testing.allocator, testing.io, &env);
    git.cwd = .{ .path = "/" };
    var source: GitBlobSource = .{ .client = git.gitClient() };
    var leaf: ?bbr.diagnostic.Leaf = null;
    var plain: bbr.highlight.PlainHighlighter = .{};
    var result = try enrichFrom(testing.allocator, source.source(), plain.highlighter(), .{
        .repo = "repo",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "file.zig",
        .new_path = "file.zig",
        .max_file_bytes = 0,
        .diagnostic = sink.handle(.file_enrichment, .{ .command_id = 9 }).withLeaf(&leaf),
    });
    defer result.deinit();
    try testing.expectEqual(error.BlobNotFound, result.old.fetch_failed);
    try testing.expectEqual(error.BlobNotFound, result.new.fetch_failed);
    _ = sink.setEnabled(false);
    var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
    defer testing.allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    _ = lines.next();
    for ([_][]const u8{ "side=old", "side=new" }) |side| {
        const line = lines.next().?;
        try testing.expect(std.mem.indexOf(u8, line, "operation=file_enrichment phase=execute ") != null);
        try testing.expect(std.mem.indexOf(u8, line, side) != null);
        try testing.expect(std.mem.endsWith(u8, line, "cause=git termination=exited code=128 error=BlobNotFound"));
    }
    try testing.expect(lines.next() == null);
}

fn readRemoteBlob(remote: *RemoteBlobSource) anyerror![]u8 {
    return remote.source().read(testing.allocator, "source", "file.zig", .{});
}

test "diagnostics a canceled first blob attempt returns without a retry" {
    const responses = [_]bbr.http.Canned{
        .{ .send_error = error.Canceled },
        .{ .status = 200, .body = "must-not-be-read" },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var remote: RemoteBlobSource = .{ .client = bb, .repo = "repo", .retry_io = testing.io };
    const result = readRemoteBlob(&remote);
    if (result) |bytes| {
        testing.allocator.free(bytes);
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expectError(error.Canceled, result);
    try testing.expectEqual(@as(usize, 1), fake.callCount());
}

test "diagnostics File Enrichment propagates a canceled side in sequential and concurrent reads" {
    for ([_]bool{ false, true }) |concurrent| {
        for ([_]bbr.diff.FileStatus{ .modified, .added, .removed }) |status| {
            var fake: bbr.http.FakeHttpClient = .{ .send_error = error.Canceled };
            const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
            var plain: bbr.highlight.PlainHighlighter = .{};
            const request: Request = .{
                .repo = "repo",
                .status = status,
                .source_commit = "source",
                .destination_commit = "destination",
                .old_path = "file.zig",
                .new_path = "file.zig",
                .max_file_bytes = 0,
            };
            var result = if (concurrent)
                enrichConcurrent(testing.io, testing.allocator, bb, plain.highlighter(), request)
            else
                enrich(testing.allocator, bb, plain.highlighter(), request);
            if (result) |*value| {
                value.deinit();
                return error.TestUnexpectedResult;
            } else |_| {}
            try testing.expectError(error.Canceled, result);
        }
    }
}

test "diagnostics File Enrichment propagates child cancellation and records the displaced side failure once" {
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
    const boundary = sink.handle(.file_enrichment, .{ .command_id = 10 }).withLeaf(&leaf);
    const responses = [_]bbr.http.Canned{
        .{ .request_key = "/destination/", .send_error = error.OutOfMemory },
        .{ .request_key = "/source/", .send_error = error.Canceled },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" }).withDiagnostics(boundary);
    var plain: bbr.highlight.PlainHighlighter = .{};
    try testing.expectError(error.Canceled, enrichConcurrent(testing.io, testing.allocator, bb, plain.highlighter(), .{
        .repo = "repo",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "file.zig",
        .new_path = "file.zig",
        .max_file_bytes = 0,
        .diagnostic = boundary,
    }));
    try testing.expect(leaf == null);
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
    try testing.expect(std.mem.indexOf(u8, only, "side=old") != null);
    try testing.expect(std.mem.endsWith(u8, only, "cause=zig error=OutOfMemory"));
}

test "diagnostics File Enrichment propagates worker cancellation while it joins the remaining side" {
    const Source = struct {
        io: std.Io,
        started: std.Io.Event = .unset,
        stopped: std.atomic.Value(bool) = .init(false),

        fn read(ptr: *anyopaque, _: Allocator, commit: []const u8, _: []const u8, _: bbr.diagnostics.Handle) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, commit, "destination")) return error.OutOfMemory;
            defer self.stopped.store(true, .release);
            self.started.set(self.io);
            var never: std.Io.Event = .unset;
            try never.wait(self.io);
            unreachable;
        }
    };
    var source: Source = .{ .io = testing.io };
    var plain: bbr.highlight.PlainHighlighter = .{};
    const request: Request = .{
        .repo = "repo",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "file.zig",
        .new_path = "file.zig",
        .max_file_bytes = 0,
    };
    var future = try testing.io.concurrent(enrichFromConcurrent, .{
        testing.io,
        testing.allocator,
        BlobSource{ .ptr = &source, .read_fn = Source.read },
        plain.highlighter(),
        request,
    });
    defer if (future.cancel(testing.io)) |value| {
        var result = value;
        result.deinit();
    } else |_| {};
    try source.started.wait(testing.io);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    try testing.expect(source.stopped.load(.acquire));
}

/// A retry wait that only a cancel ends, so the test does not race the retry delay.
fn sleepUntilCanceled(userdata: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
    var never: std.Io.Event = .unset;
    return never.wait(.{ .userdata = userdata, .vtable = testing.io.vtable });
}

test "a canceled remote blob retry returns error.Canceled and does not send the second request" {
    var retry_vtable = testing.io.vtable.*;
    retry_vtable.sleep = sleepUntilCanceled;
    const retry_io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &retry_vtable };
    const first_attempts = [_]bbr.http.Canned{
        .{ .status = 503, .body = "failure" },
        .{ .send_error = error.ConnectionResetByPeer, .send_phase = .receive_head },
    };
    for (first_attempts) |first_attempt| {
        const responses = [_]bbr.http.Canned{ first_attempt, .{ .status = 200, .body = "should-not-be-read" } };
        var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
        const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
        var remote: RemoteBlobSource = .{ .client = bb, .repo = "repo", .retry_io = retry_io };
        var future = try testing.io.concurrent(readRemoteBlob, .{&remote});
        var waits: usize = 0;
        while (fake.callCount() == 0) : (waits += 1) {
            if (waits == 2000) return error.TestUnexpectedResult;
            try testing.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake);
        }
        try testing.expectError(error.Canceled, future.cancel(testing.io));
        try testing.expectEqual(@as(usize, 1), fake.callCount());
    }
}

test "File Content Status is independent per expected side and from Highlighting" {
    const responses = [_]bbr.http.Canned{
        .{ .status = 404, .body = "" },
        .{ .status = 200, .body = "const current = true;\n" },
    };
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var failing = FailingHighlighter{};
    var result = try enrich(testing.allocator, bb, failing.highlighter(), .{
        .repo = "repo",
        .status = .modified,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "src/main.ts",
        .new_path = "src/main.ts",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = oneTestFile(.modified);
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);

    const content = storage.projection().content_statuses[0];
    try testing.expect(content.old.? == .unavailable);
    try testing.expect(content.old.?.unavailable.byte_size == null);
    try testing.expect(content.old.?.unavailable.reason == .acquisition_failed);
    try testing.expectEqual(error.NotFound, content.old.?.unavailable.reason.acquisition_failed);
    try testing.expect(content.new.? == .text);
    try testing.expectEqual(@as(?usize, "const current = true;\n".len), content.new.?.text);
    try testing.expect(storage.file(0).new.content.highlighting == .failed);
}

test "remote and local RawDiff binary sides skip File Enrichment reads and Highlighting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const diff = try bbr.diff.parse(arena.allocator(), "diff --git a/image.bin b/image.bin\n" ++
        "GIT binary patch\n" ++
        "literal 4\nencoded\n" ++
        "\n" ++
        "literal 3\nencoded\n");
    const file = diff.files[0];

    var storage = try Storage.init(testing.allocator, diff.files, .initFull());
    defer storage.deinit();
    try testing.expectEqual(EnrichmentNeed.none, storage.enrichmentNeed(0));
    try testing.expect(storage.file(0).old == .binary);
    try testing.expect(storage.file(0).new == .binary);
    try testing.expectEqual(@as(?usize, 3), storage.projection().content_statuses[0].old.?.binary);
    try testing.expectEqual(@as(?usize, 4), storage.projection().content_statuses[0].new.?.binary);

    var fake: bbr.http.FakeHttpClient = .{ .body = "must not be read" };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var scripted = ScriptedHighlighter{};
    const req: Request = .{
        .repo = "repo",
        .status = file.status,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = file.old_path,
        .new_path = file.new_path,
        .max_file_bytes = 0,
        .content = file.content,
    };
    var remote_result = try enrich(testing.allocator, bb, scripted.highlighter(), req);
    defer remote_result.deinit();
    var local_source = CountingBlobSource{};
    var local_result = try enrichFrom(testing.allocator, local_source.source(), scripted.highlighter(), req);
    defer local_result.deinit();
    try testing.expectEqual(@as(?usize, 3), remote_result.old.binary);
    try testing.expectEqual(@as(?usize, 4), remote_result.new.binary);
    try testing.expectEqual(@as(?usize, 3), local_result.old.binary);
    try testing.expectEqual(@as(?usize, 4), local_result.new.binary);
    try testing.expectEqual(@as(usize, 0), fake.call_count);
    try testing.expectEqual(@as(usize, 0), local_source.calls);
    try testing.expectEqual(@as(usize, 0), scripted.calls);

    var unavailable_result = try enrich(testing.allocator, bb, scripted.highlighter(), .{
        .repo = req.repo,
        .status = req.status,
        .source_commit = req.source_commit,
        .destination_commit = req.destination_commit,
        .old_path = req.old_path,
        .new_path = req.new_path,
        .max_file_bytes = req.max_file_bytes,
        .content = .{
            .old = .{ .unavailable = .{ .reason = .invalid_utf8, .byte_size = 3 } },
            .new = req.content.new,
        },
    });
    defer unavailable_result.deinit();
    try testing.expect(unavailable_result.old == .unavailable);
    try testing.expectEqual(@as(usize, 0), fake.call_count);
    try testing.expectEqual(@as(usize, 0), scripted.calls);
}

fn exerciseAddedFileOwnership(allocator: Allocator) !void {
    const responses = [_]bbr.http.Canned{.{ .status = 200, .body = "const answer = 42;\n" }};
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var scripted = ScriptedHighlighter{};

    var result = try enrich(allocator, bb, scripted.highlighter(), .{
        .repo = "repo",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "/dev/null",
        .new_path = "src/main.ts",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    const files = oneTestFile(.added);
    var storage = try Storage.init(allocator, &files, .initFull());
    defer storage.deinit();
    try storage.admit(0, &result);
}

test "File Enrichment reclaims ownership at every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAddedFileOwnership, .{});
}

test "File content cache evicts the least-recently-focused whole File and refetches it on revisit" {
    var storage = try Storage.init(testing.allocator, test_files[0..3], .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = true, .max_retained_bytes = 10 });

    storage.focus(.single(0));
    var first = try ownedAddedResult(testing.allocator, "aaaaaa");
    defer first.deinit();
    try storage.admit(0, &first);

    storage.focus(.single(1));
    var second = try ownedAddedResult(testing.allocator, "bbbbbb");
    defer second.deinit();
    try storage.admit(1, &second);

    storage.focus(.single(2));
    try testing.expect(storage.file(0).new == .pending);
    try testing.expectEqual(EnrichmentNeed.enrich, storage.enrichmentNeed(0));
    try testing.expectEqualStrings("bbbbbb", storage.file(1).new.content.blob);

    storage.focus(.single(0));
    var revisited = try ownedAddedResult(testing.allocator, "AAAAAA");
    defer revisited.deinit();
    try storage.admit(0, &revisited);
    try testing.expectEqualStrings("AAAAAA", storage.file(0).new.content.blob);
}

test "File Enrichment preview matches an evicted result with a failed side" {
    const files = [_]bbr.diff.File{
        oneTestFile(.modified)[0],
        oneTestFile(.added)[0],
    };
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = false });
    storage.focus(.single(1));
    var result = try ownedAddedResult(testing.allocator, "content");
    defer result.deinit();
    result.old = .{ .fetch_failed = error.NotFound };

    const original = storage.projection();
    const blobs = try testing.allocator.dupe(bbr.diff.FileBlob, original.blobs);
    defer testing.allocator.free(blobs);
    const highlights = try testing.allocator.dupe(bbr.highlight.FileHighlights, original.highlights);
    defer testing.allocator.free(highlights);
    const statuses = try testing.allocator.dupe(bbr.diff.FileContent, original.content_statuses);
    defer testing.allocator.free(statuses);
    const entries = try storage.cacheEntries(testing.allocator);
    defer testing.allocator.free(entries);
    previewAdmission(0, &result, storage.cache, storage.focused, entries, .{
        .blobs = blobs,
        .highlights = highlights,
        .content_statuses = statuses,
    });
    try storage.admit(0, &result);
    try testing.expect(std.meta.eql(statuses[0], storage.content_statuses[0]));
    try testing.expect(std.meta.eql(blobs[0], storage.blobs[0]));
    try testing.expect(storage.status(0).old == .pending);
}

test "File content cache budget includes Highlight Spans" {
    const responses = [_]bbr.http.Canned{.{ .status = 200, .body = "const" }};
    var fake: bbr.http.FakeHttpClient = .{ .responses = &responses };
    const bb = bbr.bitbucket.Client.init(fake.httpClient(), .{ .username = "u", .token = "t", .workspace = "ws" });
    var scripted = ScriptedHighlighter{};
    var result = try enrich(testing.allocator, bb, scripted.highlighter(), .{
        .repo = "repo",
        .status = .added,
        .source_commit = "source",
        .destination_commit = "destination",
        .old_path = "/dev/null",
        .new_path = "a.zig",
        .max_file_bytes = 0,
    });
    defer result.deinit();

    var storage = try Storage.init(testing.allocator, test_files[0..2], .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = true, .max_retained_bytes = "const".len });
    storage.focus(.single(0));
    try storage.admit(0, &result);
    try testing.expectEqual(bbr.highlight.CaptureRole.keyword, storage.file(0).new.content.highlighting.ready.spans[0].capture.role);

    storage.focus(.single(1));
    try testing.expect(storage.file(0).new == .pending);
}

test "File cache pressure is far over the budget only above the budget plus the larger of the budget and the floor" {
    var files: [24]bbr.diff.File = undefined;
    @memset(&files, test_files[0]);
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = true, .max_retained_bytes = 1 });
    storage.focus(.{ .first = 0, .end = 4 });
    var results: [3]Result = undefined;
    for (&results, 1..) |*result, index| {
        result.* = try ownedAddedResult(testing.allocator, "aaaaaa");
        try storage.admit(index, result);
    }
    defer for (&results) |*result| result.deinit();

    try testing.expectEqual(Storage.CachePressure.within_budget, storage.cachePressure(.{ .first = 0, .end = 4 }));
    // Three small Files are an eighth of the Files, but far below the floor.
    try testing.expectEqual(Storage.CachePressure.over_budget, storage.cachePressure(.single(0)));

    const floor = Storage.far_over_budget_floor;
    storage.files[3].new.content.retained_bytes = 1 + floor;
    try testing.expectEqual(Storage.CachePressure.over_budget, storage.cachePressure(.{ .first = 0, .end = 3 }));
    storage.files[3].new.content.retained_bytes = 1 + floor + 1;
    try testing.expectEqual(Storage.CachePressure.far_over_budget, storage.cachePressure(.{ .first = 0, .end = 3 }));

    // Above the floor, the budget sets the excess.
    storage.cache.max_retained_bytes = 2 * floor;
    storage.files[3].new.content.retained_bytes = 4 * floor;
    try testing.expectEqual(Storage.CachePressure.over_budget, storage.cachePressure(.{ .first = 0, .end = 3 }));
    storage.files[3].new.content.retained_bytes = 4 * floor + 1;
    try testing.expectEqual(Storage.CachePressure.far_over_budget, storage.cachePressure(.{ .first = 0, .end = 3 }));
}

test "File cache pressure floor is an eighth of the Review once every File was admitted" {
    var files: [8]bbr.diff.File = undefined;
    @memset(&files, test_files[0]);
    var storage = try Storage.init(testing.allocator, &files, .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = true, .max_retained_bytes = 1 });
    storage.focus(.{ .first = 0, .end = files.len });
    var results: [files.len]Result = undefined;
    for (&results, 0..) |*result, index| {
        result.* = try ownedAddedResult(testing.allocator, "aaaaaa");
        if (index + 1 < files.len) try storage.admit(index, result);
    }
    defer for (&results) |*result| result.deinit();
    const file_bytes = storage.files[0].retainedBytes();

    // Seven of eight Files are known. The 4 MiB floor still applies.
    try testing.expectEqual(Storage.CachePressure.over_budget, storage.cachePressure(.single(0)));

    try storage.admit(files.len - 1, &results[files.len - 1]);
    // An eighth of the Review is one File, so one inactive File is not far over and two are.
    try testing.expectEqual(file_bytes, storage.retainedBytes() / files.len);
    try testing.expectEqual(Storage.CachePressure.over_budget, storage.cachePressure(.{ .first = 0, .end = files.len - 1 }));
    try testing.expectEqual(Storage.CachePressure.far_over_budget, storage.cachePressure(.{ .first = 0, .end = files.len - 2 }));

    // An eviction keeps the known size of the Review.
    storage.focus(.{ .first = 0, .end = 4 });
    try testing.expect(storage.files[files.len - 1].retainedBytes() == 0);
    try testing.expectEqual(Storage.CachePressure.far_over_budget, storage.cachePressure(.single(0)));
}

test "zero File cache budget retains unlimited inactive content and excludes the focused File" {
    var storage = try Storage.init(testing.allocator, test_files[0..3], .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = true, .max_retained_bytes = 0 });

    storage.focus(.single(0));
    var first = try ownedAddedResult(testing.allocator, "aaaaaa");
    defer first.deinit();
    try storage.admit(0, &first);

    storage.focus(.single(1));
    var second = try ownedAddedResult(testing.allocator, "bbbbbb");
    defer second.deinit();
    try storage.admit(1, &second);

    storage.focus(.single(2));
    try testing.expectEqualStrings("aaaaaa", storage.file(0).new.content.blob);
    try testing.expectEqualStrings("bbbbbb", storage.file(1).new.content.blob);
}

test "a disabled File cache keeps every File in the focused range and evicts each File that leaves it" {
    var storage = try Storage.init(testing.allocator, test_files[0..3], .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = false });
    storage.focus(.{ .first = 0, .end = 2 });

    var first = try ownedAddedResult(testing.allocator, "aaaaaa");
    defer first.deinit();
    try storage.admit(0, &first);
    var second = try ownedAddedResult(testing.allocator, "bbbbbb");
    defer second.deinit();
    try storage.admit(1, &second);
    try testing.expectEqualStrings("aaaaaa", storage.file(0).new.content.blob);
    try testing.expectEqualStrings("bbbbbb", storage.file(1).new.content.blob);
    try testing.expect(!storage.requiresCacheEnforcement(storage.focused));

    try testing.expect(storage.requiresCacheEnforcement(.{ .first = 1, .end = 3 }));
    storage.focus(.{ .first = 1, .end = 3 });
    try testing.expect(storage.file(0).new == .pending);
    try testing.expectEqualStrings("bbbbbb", storage.file(1).new.content.blob);
}

test "equal-recency inactive Files evict in stable File order" {
    var storage = try Storage.init(testing.allocator, test_files[0..3], .initFull());
    defer storage.deinit();
    storage.configureCache(.{ .enabled = true, .max_retained_bytes = 6 });
    storage.focus(.single(2));

    var first = try ownedAddedResult(testing.allocator, "aaaaaa");
    defer first.deinit();
    try storage.admit(0, &first);
    var second = try ownedAddedResult(testing.allocator, "bbbbbb");
    defer second.deinit();
    try storage.admit(1, &second);

    try testing.expect(storage.file(0).new == .pending);
    try testing.expectEqualStrings("bbbbbb", storage.file(1).new.content.blob);
}
