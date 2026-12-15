//! Buffer — the flattened, ordered rows the renderer walks to draw one `Diff`.
//!
//! A `Diff` is a tree (files → hunks → lines); rendering and navigation want a
//! flat sequence. `build` flattens the tree into `Row`s for a given `Layout`.
//! Zero-copy: every `Row` points into the `Diff` it was built from, so the
//! `Diff` (and the raw text it borrows) must outlive the `Buffer`. Only the row
//! array is allocated — pass an arena.
//!
//! Presentation owns this projection. It depends on Diff and Review's public
//! models but remains network-free and vaxis-free.

const std = @import("std");
const terminal_text = @import("terminal_text.zig");
const bbr = @import("bbr");
const model = bbr.diff.model;
const intraline = bbr.diff.intraline;
const decoration = bbr.highlight.decoration;
const review = bbr.review.comment;
const Thread = bbr.review.Thread;
const Comment = review.Comment;
const Draft = bbr.review.Draft;
const Parent = bbr.review.draft.Parent;
const anchor_projection = bbr.review.anchor;
const review_card = @import("review_card.zig");
const search = @import("search.zig");
const MentionNames = @import("review_body.zig").MentionNames;
const anchor_cols = @import("frame.zig").anchor_cols;
pub const CellMetrics = @import("cell_metrics.zig").CellMetrics;
pub const CellMeasurement = @import("cell_metrics.zig").Measurement;

/// Re-export so the renderer can name the segment type without reaching into
/// `intraline` directly.
pub const Segment = intraline.Segment;

/// Below this common-byte fraction a removed/added pair is treated as two
/// unrelated lines rather than an edit, so no intra-line emphasis is attached.
const emphasis_threshold: f64 = 0.5;

// This host-calibrated cap keeps exact matching below the 332,137 ns p95 budget.
const side_by_side_work_limit: usize = 131_625;

/// How a `Buffer` is arranged on screen. Only `unified` is built today;
/// `side_by_side` is the other axis (design §11) and lands later.
pub const Layout = enum { unified, side_by_side };

pub const RowKind = enum { file_header, hunk_header, status_placeholder, line, line_pair, disclosure, comment, draft, snapshot, section };

pub const SelectedVersion = enum { old, new };

pub const InnerGutterEdge = enum { left, right };

pub const SelectedColumn = struct {
    version: SelectedVersion,
    inner_gutter_edge: InnerGutterEdge,
};

pub const FileHeader = struct {
    file: *const model.File,
    path: []const u8,
};

pub const DisclosureKey = union(enum) {
    resolved_thread: review.CommentId,
    fold: *const model.Line,
    outdated_file: *const model.File,
    outdated_review,
    opposite_version: *const model.File,
    review_card: review_card.Owner,
};

pub const DisclosureKind = enum { resolved_thread, fold, outdated, opposite_version, review_card };

pub const OutdatedItemKind = enum { draft, unresolved_thread, resolved_thread };

pub const Disclosure = struct {
    key: DisclosureKey,
    kind: DisclosureKind,
    expanded: bool,
    count: usize,
    path: []const u8 = "",
    author: []const u8 = "",
    outdated_kind: ?OutdatedItemKind = null,
};

const OutdatedItems = struct {
    count: usize = 0,
    kind: ?OutdatedItemKind = null,

    fn add(self: *OutdatedItems, kind: OutdatedItemKind) void {
        self.count += 1;
        if (self.kind == null or @intFromEnum(kind) < @intFromEnum(self.kind.?)) self.kind = kind;
    }
};

/// A diff body line plus any intra-line emphasis. `emphasis` is empty for
/// context lines and for changed lines with no modified counterpart (pure
/// add/remove); when present it partitions `line.text` into common/changed runs
/// (the same side of an `intraline.Pair`), so the renderer paints only the
/// changed runs with a brighter band.
pub const LineRow = struct {
    line: *const model.Line,
    decoration: decoration.LineDecoration,
    display_version: ?SelectedVersion = null,

    pub fn oldNo(self: LineRow) ?u32 {
        return if (self.display_version == .new) null else self.line.oldNo();
    }

    pub fn newNo(self: LineRow) ?u32 {
        return if (self.display_version == .old) null else self.line.newNo();
    }
};

/// One row of the side-by-side layout: the old line on the left, the new line
/// on the right. A context line fills each side named by its line numbers; a
/// removed line fills only `left`, and an added line only `right`. A modified
/// pair fills both with distinct lines aligned on the row. An absent side
/// (`null`) is drawn as an empty gutter — the classic "missing line" filler.
pub const LinePair = struct {
    left: ?LineRow = null,
    right: ?LineRow = null,
};

const MatchOperation = enum { pair, left, right, done };

const MatchCell = struct {
    cost: f64,
    exact_pairs: usize,
    first_old: usize = std.math.maxInt(usize),
    first_new: usize = std.math.maxInt(usize),
    operation: MatchOperation,
};

fn chooseMatch(best: *?MatchCell, candidate: MatchCell) void {
    const current = best.* orelse {
        best.* = candidate;
        return;
    };
    const cost_delta = candidate.cost - current.cost;
    const equal_cost = @abs(cost_delta) <= 1e-12;
    const earlier_pair = candidate.first_old < current.first_old or
        (candidate.first_old == current.first_old and candidate.first_new < current.first_new);
    if (cost_delta < -1e-12 or
        (equal_cost and candidate.exact_pairs > current.exact_pairs) or
        (equal_cost and candidate.exact_pairs == current.exact_pairs and earlier_pair))
    {
        best.* = candidate;
    }
}

pub const StatusPlaceholder = struct {
    file: *const model.File,
    old: ?VersionContentState = null,
    new: ?VersionContentState = null,
};

pub const VersionContentState = union(enum) {
    loading: ?usize,
    absent,
    empty,
    binary: ?usize,
    unavailable: model.FileContentStatus,
};

/// A comment woven into the diff: the comment itself plus whether it's a reply
/// (so the renderer can indent it under its root). A multi-line body emits one
/// CommentRow per visual line (M11 option A2), all sharing `comment`, so the
/// buffer keeps its one-Row-per-screen-line invariant and `Nav`/scroll are
/// untouched. `line` is that row's visual line (zero-copy into `comment.body`);
/// `is_first` marks the header row that carries the marker + author.
pub const ReviewCardRow = review_card.ReviewCardRow;
pub const CommentRow = ReviewCardRow;
pub const DraftRow = ReviewCardRow;

pub const SnapshotRow = struct {
    draft: *const Draft,
    line: []const u8,
    selected: bool,
};

pub const SectionKind = enum {
    /// PR-level comments (no anchor), shown once at the top.
    pr_comments,
    /// PR-level pending Drafts (no anchor), shown once near the top.
    pending,
    /// A per-file "Outdated (N)" group. `path` names the file.
    outdated,
    /// Review-level Anchors whose required Git evidence was unavailable.
    unavailable,
};

/// A section divider introducing a run of comment rows.
pub const Section = struct {
    kind: SectionKind,
    count: usize,
    path: []const u8 = "",
};

/// One drawable row. Borrows the diff node (or comment) it projects.
pub const Row = union(RowKind) {
    file_header: FileHeader,
    hunk_header: *const model.Hunk,
    status_placeholder: StatusPlaceholder,
    line: LineRow,
    line_pair: LinePair,
    disclosure: Disclosure,
    comment: CommentRow,
    draft: DraftRow,
    snapshot: SnapshotRow,
    section: Section,
};

/// A collapsed run of context lines (the "Changes" scope hides long unchanged
/// stretches behind a fold). The hidden lines are already in the model, so
/// expanding is free — no refetch.
pub const Fold = struct {
    /// Stable identity across rebuilds: the first hidden line. The app keys its
    /// expanded-set on this pointer to reveal an individual fold.
    id: *const model.Line,
    /// The hidden context lines — a subslice of the hunk's `lines`.
    lines: []const model.Line,
};

/// Options for a build: comment weaving plus diff scope/folding.
///
/// `fold_context` is the "Changes" scope: context runs longer than
/// `2*context_margin + min_fold` collapse into a `Fold`, keeping `context_margin`
/// lines next to each change. `false` is the "whole-file" scope over the fetched
/// diff — every fetched line shown, no folds. (True whole-file, including
/// unchanged regions *outside* the fetched hunks, needs the file blob and is
/// deferred.) Every hidden-content owner keeps a persistent disclosure row and
/// is expanded only when its tagged semantic key is explicitly present.
pub const BuildOptions = struct {
    /// Reclaimable storage for ReviewCard projection scratch, separate from the result arena.
    scratch_allocator: std.mem.Allocator = std.heap.page_allocator,
    fold_context: bool = false,
    context_margin: usize = 3,
    min_fold: usize = 2,
    expanded_disclosures: []const DisclosureKey = &.{},
    /// Pending Drafts to weave in: anchored Drafts appear under their diff line
    /// (after any published comments there); unanchored ones in a "Pending"
    /// section near the top. Borrowed — must outlive the Buffer.
    drafts: []const Draft = &.{},
    anchor_projections: []const anchor_projection.ProjectionEntry = &.{},
    scope_projections: []const anchor_projection.ScopeProjectionEntry = &.{},
    /// Isolate view: when set, project only `diff.files[only_file]` — its header,
    /// hunks (with woven inline threads/drafts), and its outdated section. The
    /// PR-level comment and pending sections are suppressed (they belong to no
    /// single File), as are the other files' rows and stranded Drafts. `null`
    /// flattens the whole Diff (the continuous all-files scroll).
    only_file: ?usize = null,
    /// True-whole-file scope (M9): splice each file's fetched Hunk lines into the
    /// unchanged lines of its old blob for a removed File, or its new blob for
    /// every other File. A File with no selected blob falls back to the fetched
    /// rendering. Implies no folding. `false` keeps the Changes/fetched behaviour
    /// driven by `fold_context`.
    whole_file: bool = false,
    selected_version: SelectedVersion = .new,
    /// Per-file blobs for the whole-file splice, index-aligned with `diff.files`
    /// (a shorter/empty slice just means "not loaded" for the missing files).
    blobs: []const model.FileBlob = &.{},
    /// Side-specific Highlighting results, index-aligned with `diff.files`.
    highlights: []const bbr.highlight.highlighter.FileHighlights = &.{},
    /// Per-side File Content Status, index-aligned with `diff.files`.
    content_statuses: []const model.FileContent = &.{},
    /// Shared terminal geometry for ReviewCard wrapping.
    card_width: usize = 80,
    cell_metrics: CellMetrics = .bytes,
    collapsed_rows: usize = 9,
    emphasis_cache: ?*const EmphasisCache = null,
    /// A block without a plan here plans itself, as without plans.
    side_by_side_plans: ?*const SideBySidePlans = null,
    mention_names: *const MentionNames = &.{},
};

/// One SideBySide row of a change block. A pair row holds the emphasis of
/// its removed and its added Line. The rows that a plan leaves out follow
/// it: the remaining removed Lines, then the remaining added Lines.
pub const ChangeStep = union(enum) {
    pair: struct { old: []const Segment, new: []const Segment },
    left,
    right,
};

/// The SideBySide change block plans depend only on the Diff. A Session keeps
/// them after their first use, so a later SideBySide build does not match the
/// Lines again. A block is keyed by its first removed Line. A block without
/// added Lines has no plan, because its rows need no matching.
pub const SideBySidePlans = struct {
    arena: std.heap.ArenaAllocator,
    blocks: std.AutoHashMapUnmanaged(*const model.Line, []const ChangeStep) = .empty,
    /// True when the plans cover every File of the Diff.
    complete: bool,

    pub fn build(backing: std.mem.Allocator, diff: model.Diff, only_file: ?usize) !*SideBySidePlans {
        const plans = try backing.create(SideBySidePlans);
        plans.* = .{ .arena = .init(backing), .complete = only_file == null };
        errdefer plans.destroy();
        const a = plans.arena.allocator();
        var scratch: ChangeBlockScratch = .init(backing);
        defer scratch.deinit();
        const files = if (only_file) |index| diff.files[index..][0..1] else diff.files;
        for (files) |file| for (file.hunks) |hunk| {
            var i: usize = 0;
            while (i < hunk.lines.len) {
                if (hunk.lines[i].kind != .removed) {
                    i += 1;
                    continue;
                }
                const block = changeBlockAt(hunk.lines, i);
                i += block.removed.len + block.added.len;
                if (block.added.len == 0) continue;
                try plans.blocks.put(a, &block.removed[0], try planChangeBlock(a, &scratch, block.removed, block.added));
            }
        };
        return plans;
    }

    pub fn destroy(self: *SideBySidePlans) void {
        const backing = self.arena.child_allocator;
        self.arena.deinit();
        backing.destroy(self);
    }
};

const ChangeBlock = struct { removed: []const model.Line, added: []const model.Line };

/// The change block that starts at the removed Line `lines[start]`: its run of
/// removed Lines and the run of added Lines that follows it.
fn changeBlockAt(lines: []const model.Line, start: usize) ChangeBlock {
    var added_start = start;
    while (added_start < lines.len and lines[added_start].kind == .removed) added_start += 1;
    var end = added_start;
    while (end < lines.len and lines[end].kind == .added) end += 1;
    return .{ .removed = lines[start..added_start], .added = lines[added_start..end] };
}

const ChangeBlockScratch = struct {
    match: std.heap.ArenaAllocator,
    lexical: std.heap.ArenaAllocator,

    fn init(backing: std.mem.Allocator) ChangeBlockScratch {
        return .{ .match = .init(backing), .lexical = .init(backing) };
    }

    fn deinit(self: *ChangeBlockScratch) void {
        self.match.deinit();
        self.lexical.deinit();
    }
};

/// Plan the rows of a change block into `allocator`. Small blocks pair each
/// removed Line with its most similar added Line in order. Above
/// `side_by_side_work_limit`, the block pairs Lines by index.
fn planChangeBlock(
    allocator: std.mem.Allocator,
    scratch: *ChangeBlockScratch,
    removed: []const model.Line,
    added: []const model.Line,
) ![]const ChangeStep {
    if (added.len == 0) return &.{};
    var old_parts: usize = 0;
    for (removed) |line| old_parts +|= intraline.lexicalPartCount(line.text);
    var new_parts: usize = 0;
    for (added) |line| new_parts +|= intraline.lexicalPartCount(line.text);
    const work = removed.len *| added.len +| old_parts *| new_parts;
    if (work > side_by_side_work_limit) {
        const steps = try allocator.alloc(ChangeStep, @min(removed.len, added.len));
        for (steps, removed[0..steps.len], added[0..steps.len]) |*step, old, new| {
            const pair = try intraline.diff(allocator, old.text, new.text);
            const emphasize = pair.whole_line or intraline.similarity(pair) >= emphasis_threshold;
            step.* = .{ .pair = if (emphasize) .{ .old = pair.old, .new = pair.new } else .{ .old = &.{}, .new = &.{} } };
        }
        return steps;
    }

    defer _ = scratch.match.reset(.retain_capacity);
    const match = scratch.match.allocator();
    const stride = added.len + 1;
    const similarities = try match.alloc(f64, removed.len * added.len);
    for (removed, 0..) |old, old_index| {
        for (added, 0..) |new, new_index| {
            _ = scratch.lexical.reset(.retain_capacity);
            similarities[old_index * added.len + new_index] = try intraline.matchingSimilarity(scratch.lexical.allocator(), old.text, new.text);
        }
    }

    const cells = try match.alloc(MatchCell, (removed.len + 1) * stride);
    var old_cursor = removed.len + 1;
    while (old_cursor > 0) {
        old_cursor -= 1;
        var new_cursor = added.len + 1;
        while (new_cursor > 0) {
            new_cursor -= 1;
            if (old_cursor == removed.len and new_cursor == added.len) {
                cells[old_cursor * stride + new_cursor] = .{ .cost = 0, .exact_pairs = 0, .operation = .done };
                continue;
            }

            var best: ?MatchCell = null;
            if (old_cursor < removed.len and new_cursor < added.len) {
                const score = similarities[old_cursor * added.len + new_cursor];
                if (score >= emphasis_threshold) {
                    const next = cells[(old_cursor + 1) * stride + new_cursor + 1];
                    chooseMatch(&best, .{
                        .cost = next.cost + 1.0 - score,
                        .exact_pairs = next.exact_pairs + @intFromBool(std.mem.eql(u8, removed[old_cursor].text, added[new_cursor].text)),
                        .first_old = old_cursor,
                        .first_new = new_cursor,
                        .operation = .pair,
                    });
                }
            }
            if (old_cursor < removed.len) {
                const next = cells[(old_cursor + 1) * stride + new_cursor];
                chooseMatch(&best, .{
                    .cost = next.cost + 1.0,
                    .exact_pairs = next.exact_pairs,
                    .first_old = next.first_old,
                    .first_new = next.first_new,
                    .operation = .left,
                });
            }
            if (new_cursor < added.len) {
                const next = cells[old_cursor * stride + new_cursor + 1];
                chooseMatch(&best, .{
                    .cost = next.cost + 1.0,
                    .exact_pairs = next.exact_pairs,
                    .first_old = next.first_old,
                    .first_new = next.first_new,
                    .operation = .right,
                });
            }
            cells[old_cursor * stride + new_cursor] = best.?;
        }
    }

    var step_count: usize = 0;
    old_cursor = 0;
    var new_cursor: usize = 0;
    while (true) : (step_count += 1) switch (cells[old_cursor * stride + new_cursor].operation) {
        .pair => {
            old_cursor += 1;
            new_cursor += 1;
        },
        .left => old_cursor += 1,
        .right => new_cursor += 1,
        .done => break,
    };
    const steps = try allocator.alloc(ChangeStep, step_count);
    old_cursor = 0;
    new_cursor = 0;
    for (steps) |*step| switch (cells[old_cursor * stride + new_cursor].operation) {
        .pair => {
            const pair = try intraline.diff(allocator, removed[old_cursor].text, added[new_cursor].text);
            step.* = .{ .pair = .{ .old = pair.old, .new = pair.new } };
            old_cursor += 1;
            new_cursor += 1;
        },
        .left => {
            step.* = .left;
            old_cursor += 1;
        },
        .right => {
            step.* = .right;
            new_cursor += 1;
        },
        .done => unreachable,
    };
    return steps;
}

/// Hunk emphasis depends only on the Diff. Keep its segments in the Session
/// arena so a disclosure rebuild does not repeat word-level diff work.
pub const EmphasisCache = struct {
    entries: std.AutoHashMapUnmanaged(*const model.Hunk, []const []const Segment) = .empty,

    pub fn build(allocator: std.mem.Allocator, diff: model.Diff) !EmphasisCache {
        var cache: EmphasisCache = .{};
        for (diff.files) |file| for (file.hunks) |*hunk| {
            const emphasis = try computeEmphasis(allocator, hunk.lines);
            try cache.entries.put(allocator, hunk, emphasis);
        };
        return cache;
    }
};

pub fn disclosureKey(row: Row) ?DisclosureKey {
    return switch (row) {
        .disclosure => |value| value.key,
        .comment, .draft => |card| if (card.resolved_thread) .{ .resolved_thread = card.owner.comment } else if (card.part == .disclosure_footer) .{ .review_card = card.owner } else null,
        else => null,
    };
}

/// The ReviewCard disclosure that the `[...]` row of a collapsed card expands.
/// It is not a disclosure control, so Review Search still reveals through the
/// disclosure footer.
pub fn hiddenIndicatorKey(row: Row) ?DisclosureKey {
    return switch (row) {
        .comment, .draft => |card| if (card.hidden_indicator) .{ .review_card = card.owner } else null,
        else => null,
    };
}

const DisclosureId = struct { kind: u8, value: u64 };
const DisclosureSet = std.AutoHashMapUnmanaged(DisclosureId, void);

fn disclosureId(key: DisclosureKey) DisclosureId {
    return switch (key) {
        .resolved_thread => |id| .{ .kind = 0, .value = @intCast(id) },
        .fold => |line| .{ .kind = 1, .value = @intFromPtr(line) },
        .outdated_file => |file| .{ .kind = 2, .value = @intFromPtr(file) },
        .outdated_review => .{ .kind = 3, .value = 0 },
        .opposite_version => |file| .{ .kind = 6, .value = @intFromPtr(file) },
        .review_card => |owner| switch (owner) {
            .comment => |id| .{ .kind = 4, .value = @intCast(id) },
            .draft => |id| .{ .kind = 5, .value = @intCast(id) },
        },
    };
}

fn expandedDisclosureSet(allocator: std.mem.Allocator, keys: []const DisclosureKey) !DisclosureSet {
    var set: DisclosureSet = .empty;
    try set.ensureTotalCapacity(allocator, @intCast(keys.len));
    for (keys) |key| set.putAssumeCapacity(disclosureId(key), {});
    return set;
}

const AnchorSide = enum { old, new };
const AnchorKey = struct {
    path: []const u8,
    line: u32,
    side: AnchorSide,
};

const AnchorKeyContext = struct {
    pub fn hash(_: AnchorKeyContext, key: AnchorKey) u64 {
        var value = std.hash.Wyhash.init(0);
        value.update(key.path);
        value.update(std.mem.asBytes(&key.line));
        value.update(&.{@intFromEnum(key.side)});
        return value.final();
    }

    pub fn eql(_: AnchorKeyContext, a: AnchorKey, b: AnchorKey) bool {
        return a.line == b.line and a.side == b.side and std.mem.eql(u8, a.path, b.path);
    }
};

const AnchorBucket = struct {
    threads: std.ArrayList(usize) = .empty,
    drafts: std.ArrayList(usize) = .empty,
};
const AnchorIndex = std.HashMapUnmanaged(AnchorKey, AnchorBucket, AnchorKeyContext, 80);

fn anchorKey(anchor: review.Anchor) ?AnchorKey {
    if (anchor.to) |line| return .{ .path = anchor.path, .line = line, .side = .new };
    if (anchor.from) |line| return .{ .path = anchor.path, .line = line, .side = .old };
    return null;
}

fn addAnchorIndex(allocator: std.mem.Allocator, index: *AnchorIndex, key: AnchorKey, item: usize, comptime field: enum { threads, drafts }) !void {
    const result = try index.getOrPut(allocator, key);
    if (!result.found_existing) result.value_ptr.* = .{};
    try @field(result.value_ptr, @tagName(field)).append(allocator, item);
}

const ParentKey = struct { kind: u8, id: u64 };
const ReplyItem = union(enum) { comment: *const Comment, draft: usize };
const ReplyIndex = std.AutoHashMapUnmanaged(ParentKey, std.ArrayList(ReplyItem));
const ParentIndex = std.AutoHashMapUnmanaged(ParentKey, ReplyItem);

fn effectiveParent(parent: Parent, parents: ParentIndex, drafts: []const Draft) Parent {
    const item = parents.get(parentKey(parent)) orelse return parent;
    return switch (item) {
        .comment => |comment| .{ .comment = comment.id },
        .draft => |index| .{ .draft = drafts[index].local_id },
    };
}

fn replyLessThan(drafts: []const Draft, lhs: ReplyItem, rhs: ReplyItem) bool {
    return switch (lhs) {
        .comment => rhs == .draft,
        .draft => |left| rhs == .draft and drafts[left].local_id < drafts[rhs.draft].local_id,
    };
}

fn threadRootLessThan(threads: []const Thread, lhs: usize, rhs: usize) bool {
    return threads[lhs].root_input_order < threads[rhs].root_input_order;
}

fn parentKey(parent: Parent) ParentKey {
    return switch (parent) {
        .comment => |id| .{ .kind = 0, .id = id },
        .draft => |id| .{ .kind = 1, .id = id },
    };
}

pub const Buffer = struct {
    rows: []const Row,
    row_kinds: []const RowKind = &.{},
    layout: Layout,
    selected_version: SelectedVersion = .new,
    selected_column: ?SelectedColumn = null,
    file_tallies: []const FileTally = &.{},
    file_rows: []const FileRow = &.{},
    file_rows_end: usize = 0,
    /// The Active Path while the cursor is on row `cursor`. A cursor outside a
    /// card has none.
    pub fn activePath(self: Buffer, allocator: std.mem.Allocator, cursor: usize) !ActivePath {
        if (cursor >= self.rows.len) return .{};
        const own = cardAt(self.rows[cursor]) orelse return .{};
        const card = own.card orelse return .{};
        const by_depth = try allocator.alloc(?*const review_card.Card, card.depth + 1);
        @memset(by_depth, null);
        var ancestor: ?*const review_card.Card = card;
        while (ancestor) |value| : (ancestor = value.parent) by_depth[value.depth] = value;
        return .{ .card = card, .by_depth = by_depth };
    }

    pub fn kindAt(self: Buffer, index: usize) RowKind {
        return if (self.row_kinds.len == self.rows.len) self.row_kinds[index] else std.meta.activeTag(self.rows[index]);
    }

    pub fn fileIndexForRow(self: Buffer, row: usize) ?usize {
        if (row >= self.file_rows_end) return null;
        var low: usize = 0;
        var high: usize = self.file_rows.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.file_rows[middle].first_row <= row) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return if (low == 0) null else self.file_rows[low - 1].file_index;
    }

    pub fn fileHeaderRow(self: Buffer, file_index: usize) ?usize {
        return (self.fileRow(file_index) orelse return null).first_row;
    }

    /// The status placeholder rows of File `file_index`.
    pub fn statusPlaceholders(self: Buffer, file_index: usize) []const Row {
        const range = (self.fileRow(file_index) orelse return &.{}).status_placeholders;
        return self.rows[range.start..range.end];
    }

    fn fileRow(self: Buffer, file_index: usize) ?FileRow {
        var low: usize = 0;
        var high = self.file_rows.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const candidate = self.file_rows[middle];
            if (candidate.file_index < file_index) {
                low = middle + 1;
            } else if (candidate.file_index > file_index) {
                high = middle;
            } else {
                return candidate;
            }
        }
        return null;
    }

    pub fn hasFileVersion(self: Buffer, row: usize, version: SelectedVersion) bool {
        const file_index = self.fileIndexForRow(row) orelse return true;
        const file = self.rows[self.fileHeaderRow(file_index).?].file_header.file;
        return switch (file.status) {
            .added => version == .new,
            .removed => version == .old,
            .modified, .renamed => true,
        };
    }
};

pub const RowRange = review_card.RowRange;

/// The card under the cursor and every ancestor card up to its thread root,
/// with the root's anchored Diff Lines. The cursor selects immutable Buffer
/// geometry. The depth index follows parent links, never off-screen body rows.
pub const ActivePath = struct {
    card: ?*const review_card.Card = null,
    by_depth: []const ?*const review_card.Card = &.{},

    /// The piece of the Anchor Indicator in column 0 of one row.
    pub const Indicator = enum { top, through, corner };

    pub fn root(self: ActivePath) ?*const review_card.Card {
        return if (self.card) |card| card.root else null;
    }

    pub fn holds(self: ActivePath, candidate: ?*const review_card.Card) bool {
        const cursor = self.card orelse return false;
        const ancestor = candidate orelse return false;
        return ancestor.rows.start <= cursor.rows.start and cursor.rows.start < ancestor.subtree_end;
    }

    /// The Ancestry Band covers only the anchored Diff Lines.
    pub fn banded(self: ActivePath, buf: Buffer, row: usize) bool {
        const cursor = self.card orelse return false;
        const kind = buf.kindAt(row);
        const anchored = cursor.root.anchored;
        return anchored.start <= row and row < anchored.end and (kind == .line or kind == .line_pair);
    }

    /// The Anchor Indicator runs from the top anchored Diff Line to the root
    /// card's top border.
    pub fn indicator(self: ActivePath, row: usize) ?Indicator {
        const anchored = (self.root() orelse return null).anchored;
        if (anchored.start == anchored.end) return null;
        if (row == anchored.start) return .top;
        if (row == anchored.end) return .corner;
        return if (row > anchored.start and row < anchored.end) .through else null;
    }

    /// A rail can lead to any later sibling on the Active Path, not only its
    /// immediate target. A depth lookup keeps its role without a path scan.
    pub fn railTarget(self: ActivePath, row: usize, rail: review_card.Rail) ?*const review_card.Card {
        const depth = rail.target.depth;
        if (depth >= self.by_depth.len) return null;
        const card = self.by_depth[depth] orelse return null;
        const parent = card.parent orelse return null;
        return if (parent.rows.start < row and row < card.rows.start) card else null;
    }
};

fn cardAt(row: Row) ?ReviewCardRow {
    return switch (row) {
        .comment, .draft => |card| card,
        else => null,
    };
}

fn cardMut(row: *Row) ?*ReviewCardRow {
    return switch (row.*) {
        .comment, .draft => |*card| card,
        else => null,
    };
}

fn sameCard(row: Row, owner: review_card.Owner) bool {
    const card = cardAt(row) orelse return false;
    return std.meta.eql(card.owner, owner);
}

const LineOnSide = union(enum) { not_line, absent, number: u32 };

fn lineOnSide(row: Row, side: SelectedVersion) LineOnSide {
    const line: LineRow = switch (row) {
        .line => |value| value,
        .line_pair => |pair| (if (side == .new) pair.right else pair.left) orelse return .absent,
        else => return .not_line,
    };
    return .{ .number = (if (side == .new) line.newNo() else line.oldNo()) orelse return .absent };
}

/// Source rows in the current uninterrupted Diff Line run. Cards do not end
/// the run. Folds and section boundaries do. The line numbers are ordered.
const SourceRows = struct {
    side: SelectedVersion,
    needed: bool = false,
    ranged: bool = false,
    last: ?usize = null,
    indices: std.ArrayList(usize) = .empty,

    fn add(self: *SourceRows, a: std.mem.Allocator, rows: []const Row, index: usize) !void {
        if (!self.needed or lineOnSide(rows[index], self.side) != .number) return;
        self.last = index;
        if (self.ranged) try self.indices.append(a, index);
    }

    fn clear(self: *SourceRows) void {
        self.last = null;
        self.indices.clearRetainingCapacity();
    }

    fn anchorStart(self: SourceRows, rows: []const Row, top: u32, bottom: u32) ?usize {
        const last = self.last orelse return null;
        const number = lineOnSide(rows[last], self.side).number;
        if (number < top or number > bottom) return null;
        if (!self.ranged) return last;
        var low: usize = 0;
        var high = self.indices.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (lineOnSide(rows[self.indices.items[middle]], self.side).number < top) low = middle + 1 else high = middle;
        }
        return self.indices.items[low];
    }
};

/// Index each card once. Every row borrows its stable arena-owned metadata.
/// Shared rail chains contain one node per distinct visible column, not one
/// copy of the ancestor list per card.
fn indexCards(a: std.mem.Allocator, rows: []Row, tree_starts: []const usize, row_kinds: []RowKind, cards: []review_card.Card) !void {
    var open: std.ArrayList(*review_card.Card) = .empty;
    defer open.deinit(a);
    var old: SourceRows = .{ .side = .old };
    defer old.indices.deinit(a);
    var new: SourceRows = .{ .side = .new };
    defer new.indices.deinit(a);
    for (tree_starts) |start| {
        const card = cardAt(rows[start]).?;
        if (card.depth != 0 or card.scope != .@"inline") continue;
        const anchor = card.scope.@"inline";
        const source = if (anchor.to != null) &new else &old;
        source.needed = true;
        source.ranged = source.ranged or anchor.top() != anchor.line();
    }
    var index: usize = 0;
    var tree: usize = 0;
    var card_index: usize = 0;
    while (index < rows.len) {
        row_kinds[index] = std.meta.activeTag(rows[index]);
        const value = cardMut(&rows[index]) orelse {
            while (open.pop()) |card| card.subtree_end = index;
            switch (rows[index]) {
                .line, .line_pair => {
                    try old.add(a, rows, index);
                    try new.add(a, rows, index);
                },
                .disclosure => |disclosure| if (disclosure.kind != .resolved_thread) {
                    old.clear();
                    new.clear();
                },
                else => {
                    old.clear();
                    new.clear();
                },
            }
            index += 1;
            continue;
        };
        var end = index + 1;
        while (end < rows.len and sameCard(rows[end], value.owner)) end += 1;
        if (tree < tree_starts.len and tree_starts[tree] == index) {
            while (open.pop()) |card| card.subtree_end = index;
            tree += 1;
        }
        var sibling: ?*review_card.Card = null;
        while (open.getLastOrNull()) |previous| {
            if (previous.depth < value.depth) break;
            _ = open.pop();
            previous.subtree_end = index;
            if (previous.depth == value.depth and value.depth > 0) sibling = previous;
        }
        const parent = open.getLastOrNull();
        const card = &cards[card_index];
        card_index += 1;
        card.* = .{
            .rows = .{ .start = index, .end = end },
            .subtree_end = end,
            .parent = parent,
            .root = if (parent) |p| p.root else card,
            .depth = value.depth,
            .role = value.role,
            .anchored = .{ .start = index, .end = index },
        };
        if (value.depth == 0 and value.scope == .@"inline") {
            const anchor = value.scope.@"inline";
            if (anchor.top()) |top| if (anchor.line()) |bottom| {
                const source = if (anchor.to != null) new else old;
                card.anchored.start = source.anchorStart(rows, top, bottom) orelse index;
            };
        }
        if (sibling) |previous| {
            previous.next_sibling = card;
            cardMut(&rows[previous.rows.end - 1]).?.sibling_below = true;
        }
        for (rows[index..end], row_kinds[index..end]) |*row, *kind| {
            kind.* = std.meta.activeTag(row.*);
            cardMut(row).?.card = card;
        }
        try open.append(a, card);
        index = end;
    }
    std.debug.assert(card_index == cards.len);
    while (open.pop()) |card| card.subtree_end = rows.len;

    var rails: ?*const review_card.Rail = null;
    for (cards) |*card| {
        if (card.parent == null) rails = null;
        while (rails) |rail| {
            if (rail.target.depth < card.depth) break;
            rails = rail.next;
        }
        for (rows[card.rows.start..card.rows.end]) |*row| cardMut(row).?.rails = rails;
        const indent = cardAt(rows[card.rows.start]).?.indent;
        if (card.next_sibling) |next| if (rails == null or rails.?.column != indent) {
            const rail = try a.create(review_card.Rail);
            rail.* = .{ .column = indent, .target = next, .next = rails };
            rails = rail;
        };
    }
}

pub const FileTally = struct { comments: usize = 0, drafts: usize = 0 };
pub const FileRow = struct {
    file_index: usize,
    first_row: usize,
    /// The File's status placeholder rows. The build emits them one after the
    /// other, so a range holds all of them.
    status_placeholders: RowRange,
};

pub const BuildError = error{
    /// The requested `Layout` is not implemented yet.
    LayoutUnsupported,
} || decoration.Error;

/// Flatten `diff` into rows for `layout`, with no comments. `allocator` should
/// be the buffer-scoped arena; the returned rows borrow `diff`.
pub fn build(allocator: std.mem.Allocator, diff: model.Diff, layout: Layout) BuildError!Buffer {
    return buildWithComments(allocator, diff, layout, &.{}, .{});
}

/// Flatten `diff` and weave `threads` in: PR-level comments as a section at the
/// top; each current/moved inline thread right under the diff line it anchors
/// to; each file's outdated threads in a per-file "Outdated" section after its
/// hunks. Resolved Threads and Outdated groups keep a disclosure row even when
/// their content is collapsed.
/// Rows borrow both `diff` and `threads` (and the comments they point at).
pub fn buildWithComments(
    allocator: std.mem.Allocator,
    diff: model.Diff,
    layout: Layout,
    threads: []const Thread,
    opts: BuildOptions,
) BuildError!Buffer {
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(allocator);
    try rows.ensureTotalCapacityPrecise(allocator, rowCapacity(diff, layout, threads, opts));
    var projection_scratch = std.heap.ArenaAllocator.init(opts.scratch_allocator);
    defer projection_scratch.deinit();
    var file_rows: std.ArrayList(FileRow) = .empty;
    var tree_starts: std.ArrayList(usize) = .empty;
    defer tree_starts.deinit(allocator);

    // A Draft is placed exactly once: a root Draft by its anchor (inline line, or
    // the PR-level "Pending" section); a reply Draft after its parent's row (a
    // published Comment or another Draft), following the `parent` link — never by
    // anchor. The `emitted` guard makes "exactly once" enforceable and lets an
    // orphaned reply (parent hidden or absent) surface at the end rather than
    // vanish.
    const emitted = try allocator.alloc(bool, opts.drafts.len);
    @memset(emitted, false);
    const emitted_threads = try allocator.alloc(bool, threads.len);
    @memset(emitted_threads, false);
    var anchors: AnchorIndex = .empty;
    try anchors.ensureTotalCapacity(allocator, @intCast(threads.len + opts.drafts.len));
    var replies: ReplyIndex = .empty;
    var comment_count: usize = 0;
    for (threads) |thread| comment_count += 1 + thread.replies.len;
    var parents: ParentIndex = .empty;
    try parents.ensureTotalCapacity(allocator, @intCast(comment_count + opts.drafts.len * 2));
    for (threads) |thread| {
        parents.putAssumeCapacity(parentKey(.{ .comment = thread.root.id }), .{ .comment = thread.root });
        for (thread.replies) |comment| parents.putAssumeCapacity(parentKey(.{ .comment = comment.id }), .{ .comment = comment });
    }
    for (opts.drafts, 0..) |draft, index| {
        const item: ReplyItem = if (draft.state == .posted)
            parents.get(parentKey(.{ .comment = draft.state.posted })) orelse .{ .draft = index }
        else
            .{ .draft = index };
        parents.putAssumeCapacity(parentKey(.{ .draft = draft.local_id }), item);
        if (draft.state == .posted and item == .draft) parents.putAssumeCapacity(parentKey(.{ .comment = draft.state.posted }), item);
    }
    try replies.ensureTotalCapacity(allocator, @intCast(comment_count + opts.drafts.len));
    const thread_order = try allocator.alloc(usize, threads.len);
    for (thread_order, 0..) |*index, order| index.* = order;
    std.mem.sort(usize, thread_order, threads, threadRootLessThan);
    for (thread_order) |thread_index| {
        const thread = threads[thread_index];
        if (thread.root.parent_id) |id| if (parents.contains(parentKey(.{ .comment = id }))) {
            // A fetched Reply can precede its parent's fetched representation.
            // Its posted Draft parent still supplies known ancestry and placement.
            emitted_threads[thread_index] = true;
            const result = replies.getOrPutAssumeCapacity(parentKey(effectiveParent(.{ .comment = id }, parents, opts.drafts)));
            if (!result.found_existing) result.value_ptr.* = .empty;
            try result.value_ptr.append(allocator, .{ .comment = thread.root });
        };
        for (thread.replies) |comment| {
            const parent = effectiveParent(.{ .comment = comment.parent_id orelse thread.root.id }, parents, opts.drafts);
            const result = replies.getOrPutAssumeCapacity(parentKey(parent));
            if (!result.found_existing) result.value_ptr.* = .empty;
            try result.value_ptr.append(allocator, .{ .comment = comment });
        }
        if (emitted_threads[thread_index] or thread.root.state == .outdated) continue;
        if (thread.anchor()) |anchor| if (anchorKey(anchor)) |key|
            try addAnchorIndex(allocator, &anchors, key, thread_index, .threads);
    }
    for (opts.drafts, 0..) |*draft, draft_index| {
        if (draft.parent) |parent| {
            if (parents.get(parentKey(.{ .draft = draft.local_id })).? == .comment) continue;
            const result = replies.getOrPutAssumeCapacity(parentKey(effectiveParent(parent, parents, opts.drafts)));
            if (!result.found_existing) result.value_ptr.* = .empty;
            try result.value_ptr.append(allocator, .{ .draft = draft_index });
        } else if (projectedDraftAnchor(draft, opts)) |anchor| if (anchorKey(anchor)) |key| {
            try addAnchorIndex(allocator, &anchors, key, draft_index, .drafts);
        };
    }
    var reply_iterator = replies.valueIterator();
    while (reply_iterator.next()) |children| std.mem.sort(ReplyItem, children.items, opts.drafts, replyLessThan);
    var w: Weave = .{
        .a = allocator,
        .rows = &rows,
        .projection_scratch = &projection_scratch,
        .tree_starts = &tree_starts,
        .threads = threads,
        .drafts = opts.drafts,
        .emitted = emitted,
        .emitted_threads = emitted_threads,
        .anchors = anchors,
        .replies = replies,
        .parents = parents,
        .ancestry_limit = comment_count + opts.drafts.len,
        .expanded_disclosures = try expandedDisclosureSet(allocator, opts.expanded_disclosures),
        .opts = opts,
    };

    // 1. PR-level comments (no anchor), respecting the resolved toggle. Skipped
    // in the isolate view — PR-level comments belong to no single File.
    var pr_count: usize = 0;
    if (opts.only_file == null) for (threads, 0..) |thread, index| {
        if (!emitted_threads[index] and isPrLevel(thread)) pr_count += 1;
    };
    if (pr_count > 0) {
        try rows.append(allocator, .{ .section = .{ .kind = .pr_comments, .count = pr_count } });
        for (threads) |*t| {
            if (isPrLevel(t.*)) try w.emitThread(t);
        }
    }

    // 1b. PR-level pending Drafts: root Drafts with no anchor — the reviewer's
    // own unsent top-level work. Reply Drafts are placed under their parent (in
    // emitThread / emitDraft), not here.
    const pending_count = if (opts.only_file == null) countPendingRoots(opts.drafts) else 0;
    if (pending_count > 0) {
        try rows.append(allocator, .{ .section = .{ .kind = .pending, .count = pending_count } });
        for (opts.drafts, 0..) |*d, i| {
            if (d.parent == null and draftScope(d, opts) == .review) try w.emitDraft(i);
        }
    }

    // 2. Files, with inline threads under their lines and an outdated section.
    // In the isolate view only the focused file is emitted.
    for (diff.files, 0..) |*file, fi| {
        if (opts.only_file) |only| {
            if (fi != only) continue;
        }
        w.span_cursors = .init(opts.highlights, fi);
        const header_row = rows.items.len;
        const whole_unified = opts.whole_file and layout == .unified;
        const whole_side_by_side = opts.whole_file and layout == .side_by_side;
        const header_path = if (!opts.whole_file)
            file.displayPath()
        else if (opts.selected_version == .old)
            file.old_path
        else
            file.new_path;
        try rows.append(allocator, .{ .file_header = .{ .file = file, .path = header_path } });

        // File-level roots live at the File header, before hunks/folds/lines.
        for (threads) |*t| {
            if (threadCurrentInFile(t.*, file.*)) try w.emitThread(t);
        }
        for (opts.drafts, 0..) |*draft, draft_index| {
            if (draft.parent == null and draftCurrentInFile(draft, opts, file.*)) try w.emitDraft(draft_index);
        }

        const placeholders_start = rows.items.len;
        if (whole_unified) {
            if (wholeFileState(opts, fi, file.*)) |state| try rows.append(allocator, .{ .status_placeholder = switch (opts.selected_version) {
                .old => .{ .file = file, .old = state },
                .new => .{ .file = file, .new = state },
            } });
        } else if (whole_side_by_side) {
            const old = wholeFileStateFor(opts, fi, file.*, .old);
            const new = wholeFileStateFor(opts, fi, file.*, .new);
            if (old != null or new != null) try rows.append(allocator, .{ .status_placeholder = .{ .file = file, .old = old, .new = new } });
        } else try emitStatusPlaceholders(allocator, &rows, layout, file, contentStatus(opts.content_statuses, fi));
        try file_rows.append(allocator, .{
            .file_index = fi,
            .first_row = header_row,
            .status_placeholders = .{ .start = placeholders_start, .end = rows.items.len },
        });

        // True-whole-file: splice the fetched Hunk lines into the selected side's
        // unchanged lines and emit one continuous sequence without headers or
        // folds. Unavailable content stays explicit and never falls back.
        if (whole_unified and wholeFileUsableContent(opts.blobs, fi, opts.selected_version) != null) {
            const content = wholeFileUsableContent(opts.blobs, fi, opts.selected_version).?;
            const lines = try spliceSide(allocator, file.*, content.blob, content.side);
            try w.emitUnifiedWholeFile(file, lines, content.side);
            try w.emitVersionDisclosure(file, content.side);
        } else if (whole_side_by_side) {
            const old = if (wholeFileUsableContent(opts.blobs, fi, .old)) |content| try spliceSide(allocator, file.*, content.blob, .old) else null;
            const new = if (wholeFileUsableContent(opts.blobs, fi, .new)) |content| try spliceSide(allocator, file.*, content.blob, .new) else null;
            try w.emitSideBySideWholeFile(file, old, new);
        } else if (!whole_unified) {
            for (file.hunks) |*hunk| {
                try rows.append(allocator, .{ .hunk_header = hunk });
                const folds = try computeFolds(allocator, hunk.lines, opts);
                switch (layout) {
                    .unified => try w.emitUnifiedHunk(file, hunk.lines, if (opts.emphasis_cache) |cache| cache.entries.get(hunk).? else try computeEmphasis(allocator, hunk.lines), folds),
                    .side_by_side => try w.emitSideBySideHunk(file, hunk.lines, folds),
                }
            }
        } else {
            try w.emitInlineSide(file, opts.selected_version);
            try w.emitVersionDisclosure(file, opts.selected_version);
        }

        // Per-file Outdated disclosure remains at the File even while closed.
        var outdated: OutdatedItems = .{};
        for (threads, 0..) |*thread, thread_index| {
            if (!emitted_threads[thread_index] and isFileOutdated(thread.*, file.*)) outdated.add(w.outdatedThreadKind(thread));
        }
        for (opts.drafts) |*draft| {
            if (draft.parent == null and draftOutdatedInFile(draft, opts, file.*)) outdated.add(.draft);
        }
        if (outdated.count > 0) {
            const key: DisclosureKey = .{ .outdated_file = file };
            const expanded = w.expanded_disclosures.contains(disclosureId(key));
            try rows.append(allocator, .{ .disclosure = .{ .key = key, .kind = .outdated, .expanded = expanded, .count = outdated.count, .path = file.displayPath(), .outdated_kind = outdated.kind } });
            if (expanded) {
                for (threads) |*t| {
                    if (isFileOutdated(t.*, file.*)) try w.emitThreadContent(t, false);
                }
                for (opts.drafts, 0..) |*draft, draft_index| {
                    if (draft.parent != null or w.emitted[draft_index]) continue;
                    if (draftOutdatedInFile(draft, opts, file.*)) try w.emitDraftSnapshot(draft_index);
                }
            } else {
                for (threads, 0..) |*thread, thread_index| {
                    if (isFileOutdated(thread.*, file.*)) w.emitted_threads[thread_index] = true;
                }
                for (opts.drafts, 0..) |*draft, draft_index| {
                    if (draft.parent == null and draftOutdatedInFile(draft, opts, file.*)) w.emitted[draft_index] = true;
                }
            }
        }
    }
    const file_rows_end = rows.items.len;

    var unavailable_count: usize = 0;
    var fallback_outdated: OutdatedItems = .{};
    if (opts.only_file == null) for (threads, 0..) |*thread, thread_index| {
        if (!emitted_threads[thread_index] and thread.root.state == .outdated) fallback_outdated.add(w.outdatedThreadKind(thread));
    };
    for (opts.drafts, 0..) |*draft, draft_index| {
        if (draft.parent != null or emitted[draft_index]) continue;
        if (!draftInScope(draft, diff, opts)) continue;
        switch (draftResolution(draft, opts)) {
            .unavailable => unavailable_count += 1,
            .resolved => |resolved| {
                if (resolved.state == .outdated) fallback_outdated.add(.draft);
            },
        }
    }
    if (fallback_outdated.count > 0) {
        const key: DisclosureKey = .outdated_review;
        const expanded = w.expanded_disclosures.contains(disclosureId(key));
        try rows.append(allocator, .{ .disclosure = .{ .key = key, .kind = .outdated, .expanded = expanded, .count = fallback_outdated.count, .outdated_kind = fallback_outdated.kind } });
        if (expanded) {
            if (opts.only_file == null) for (threads, 0..) |*thread, thread_index| {
                if (!emitted_threads[thread_index] and thread.root.state == .outdated) try w.emitThreadContent(thread, false);
            };
            for (opts.drafts, 0..) |*draft, draft_index| {
                if (draft.parent != null or emitted[draft_index]) continue;
                if (!draftInScope(draft, diff, opts)) continue;
                const resolution = draftResolution(draft, opts);
                if (resolution == .resolved and resolution.resolved.state == .outdated) try w.emitDraftSnapshot(draft_index);
            }
        } else {
            for (opts.drafts, 0..) |*draft, draft_index| {
                if (draft.parent != null or emitted[draft_index]) continue;
                if (!draftInScope(draft, diff, opts)) continue;
                const resolution = draftResolution(draft, opts);
                if (resolution == .resolved and resolution.resolved.state == .outdated) emitted[draft_index] = true;
            }
        }
    }
    if (unavailable_count > 0) {
        try rows.append(allocator, .{ .section = .{ .kind = .unavailable, .count = unavailable_count } });
        for (opts.drafts, 0..) |*draft, draft_index| {
            if (draft.parent != null or emitted[draft_index]) continue;
            if (!draftInScope(draft, diff, opts)) continue;
            const resolution = draftResolution(draft, opts);
            switch (resolution) {
                .unavailable => try w.emitDraftSnapshot(draft_index),
                .resolved => {},
            }
        }
    }

    // 3. A reply Draft shares its parent's visibility: when the parent thread is
    // hidden (resolved, toggle off), the reply hides with it — so an un-emitted
    // reply is deliberately left out here. An absent parent is different from
    // a hidden parent: its highest available Draft retains a labelled subtree.
    // A *root* Draft has no parent to hide
    // behind, so an anchored one whose line isn't currently visible is surfaced
    // in a trailing pending section (with its own reply subtree) rather than lost.
    var stranded: usize = 0;
    for (opts.drafts, 0..) |*d, i| {
        if (!emitted[i] and ((d.parent == null and draftInScope(d, diff, opts)) or
            (opts.only_file == null and w.parentUnavailable(d.parent)))) stranded += 1;
    }
    if (stranded > 0) {
        try rows.append(allocator, .{ .section = .{ .kind = .pending, .count = stranded } });
        for (opts.drafts, 0..) |*d, i| {
            if (!emitted[i] and ((d.parent == null and draftInScope(d, diff, opts)) or
                (opts.only_file == null and w.parentUnavailable(d.parent)))) try w.emitDraft(i);
        }
    }

    const owned_rows = try rows.toOwnedSlice(allocator);
    const row_kinds = try allocator.alloc(RowKind, owned_rows.len);
    if (tree_starts.items.len > 0) {
        const cards = try allocator.alloc(review_card.Card, w.card_count);
        try indexCards(allocator, owned_rows, tree_starts.items, row_kinds, cards);
    } else {
        for (owned_rows, row_kinds) |row, *kind| kind.* = std.meta.activeTag(row);
    }
    return .{
        .rows = owned_rows,
        .row_kinds = row_kinds,
        .layout = layout,
        .selected_version = opts.selected_version,
        .selected_column = if (layout == .side_by_side) .{
            .version = opts.selected_version,
            .inner_gutter_edge = if (opts.selected_version == .old) .right else .left,
        } else null,
        .file_tallies = try fileTallies(allocator, diff, threads, opts.drafts, opts),
        .file_rows = try file_rows.toOwnedSlice(allocator),
        .file_rows_end = file_rows_end,
    };
}

fn rowCapacity(diff: model.Diff, layout: Layout, threads: []const Thread, opts: BuildOptions) usize {
    // Estimate without projecting cards or folds. A miss still permits normal growth.
    var count: usize = 5 + opts.expanded_disclosures.len;
    for (diff.files, 0..) |file, index| {
        if (opts.only_file) |only| if (index != only) continue;
        count += 5;
        for (file.hunks) |hunk| count += 1 + hunk.lines.len;
        if (opts.whole_file and index < opts.blobs.len) {
            const blob = opts.blobs[index];
            if (layout == .side_by_side or opts.selected_version == .old) {
                if (blob.old) |text| count += std.mem.count(u8, text, "\n") + 1;
            }
            if (layout == .side_by_side or opts.selected_version == .new) {
                if (blob.new) |text| count += std.mem.count(u8, text, "\n") + 1;
            }
        }
    }
    const content_width = @max(@min(cardContentWidth(opts.card_width, anchor_cols), 40) / 2, 1);
    for (threads) |thread| {
        count += cardRowCapacity(thread.root.body, content_width);
        for (thread.replies) |reply| count += cardRowCapacity(reply.body, content_width);
    }
    for (opts.drafts) |draft| {
        count += cardRowCapacity(draft.body, content_width);
        if (draft.snapshot) |snapshot| count += std.mem.count(u8, snapshot.text, "\n") + 1;
    }
    return count;
}

fn cardRowCapacity(body: []const u8, content_width: usize) usize {
    return 8 + 2 * std.mem.count(u8, body, "\n") + body.len / content_width;
}

/// Everything that decides the Buffer Search candidates. `key` reads every
/// field, so two builds with equal keys make the same candidates. The width,
/// the cell metrics, the highlights, the folds, and the expanded disclosures
/// are not inputs: the build wraps nothing that a candidate reads, and it
/// expands every disclosure itself.
pub const SearchCandidateInputs = struct {
    diff: model.Diff,
    threads: []const Thread,
    /// `key` reads the pointer, not the names. The Session loader sets
    /// `Session.mention_names` once, and `read_only.assert` in
    /// `session.zig` rejects a type that allows a write through it.
    mention_names: *const MentionNames,
    /// Names the Session. A published Session never changes its Diff, its
    /// Threads, or its mention names. `read_only.assert` in `session.zig`
    /// makes a write through a pointer in those fields a compile error,
    /// other than through `@constCast`. It does not stop a reassignment of
    /// a field through a mutable `*Session`. A change
    /// makes a new Session with a new epoch through Refresh or
    /// Reconciliation.
    session_epoch: u64,
    layout: Layout,
    scope: SearchCandidateScope,
    only_file: ?usize,
    drafts: []const Draft,
    scope_projections: []const anchor_projection.ScopeProjectionEntry,
    /// Make the build faster and leave its candidates the same.
    emphasis_cache: ?*const EmphasisCache = null,
    side_by_side_plans: ?*const SideBySidePlans = null,

    pub fn key(self: SearchCandidateInputs, allocator: std.mem.Allocator) std.mem.Allocator.Error!SearchCandidateKey {
        var result: SearchCandidateKey = undefined;
        inline for (comptime std.enums.values(std.meta.FieldEnum(SearchCandidateInputs))) |field| {
            const value = @field(self, @tagName(field));
            switch (field) {
                .diff => result.diff = .of(value.files),
                .threads => result.threads = .of(value),
                .mention_names => result.mention_names = @intFromPtr(value),
                .session_epoch, .layout, .only_file => @field(result, @tagName(field)) = value,
                .drafts, .scope_projections => {
                    @field(result, @tagName(field)) = value;
                    try copyContent(allocator, &@field(result, @tagName(field)));
                },
                .scope => result.scope = switch (value) {
                    .hunks => .hunks,
                    .whole_file => |whole| whole: {
                        // A File side holds the same text whenever it is
                        // loaded, so its identity changes only when it loads
                        // or leaves.
                        const blobs = try allocator.alloc(SearchCandidateKey.BlobIdentity, whole.blobs.len);
                        for (whole.blobs, blobs) |blob, *identity| identity.* = .{
                            .old = if (blob.old) |text| .of(text) else null,
                            .new = if (blob.new) |text| .of(text) else null,
                        };
                        break :whole .{ .whole_file = .{ .selected_version = whole.selected_version, .blobs = blobs } };
                    },
                },
                .emphasis_cache, .side_by_side_plans => comptime std.debug.assert(!@hasField(SearchCandidateKey, @tagName(field))),
            }
        }
        return result;
    }
};

/// The source Lines that the candidates hold. The Changes and fetched scopes
/// differ only in their folds, which hide nothing from the candidates.
pub const SearchCandidateScope = union(enum) {
    hunks,
    whole_file: struct {
        selected_version: SelectedVersion,
        blobs: []const model.FileBlob,
    },
};

/// The inputs of one candidate build, compared exactly. The Diff, the
/// Threads, the mention names, and the File blob sides are read-only data,
/// so the key holds their identity. It holds a copy of every other input.
pub const SearchCandidateKey = struct {
    diff: Identity,
    threads: Identity,
    mention_names: usize,
    session_epoch: u64,
    layout: Layout,
    scope: union(enum) {
        hunks,
        whole_file: struct {
            selected_version: SelectedVersion,
            blobs: []const BlobIdentity,
        },
    },
    only_file: ?usize,
    drafts: []const Draft,
    scope_projections: []const anchor_projection.ScopeProjectionEntry,

    const Identity = struct {
        address: usize,
        len: usize,

        fn of(slice: anytype) Identity {
            return .{ .address = @intFromPtr(slice.ptr), .len = slice.len };
        }
    };

    const BlobIdentity = struct { old: ?Identity, new: ?Identity };

    pub fn eql(a: SearchCandidateKey, b: SearchCandidateKey) bool {
        return eqlContent(a, b);
    }

    comptime {
        // `SearchCandidateInputs.key` sets each field from the input of the
        // same name, so a field with no input would stay undefined.
        for (std.meta.fieldNames(SearchCandidateKey)) |name| std.debug.assert(@hasField(SearchCandidateInputs, name));
    }
};

/// Replaces each slice behind `target` with a copy, so the value outlives the
/// source of its slices.
fn copyContent(allocator: std.mem.Allocator, target: anytype) std.mem.Allocator.Error!void {
    const T = @TypeOf(target.*);
    switch (@typeInfo(T)) {
        .optional => if (target.*) |*payload| try copyContent(allocator, payload),
        .pointer => |pointer| switch (pointer.size) {
            .slice => {
                const copy = try allocator.dupe(pointer.child, target.*);
                for (copy) |*item| try copyContent(allocator, item);
                target.* = copy;
            },
            else => @compileError("copyContent cannot follow " ++ @typeName(T)),
        },
        .@"struct" => |info| inline for (info.fields) |field| try copyContent(allocator, &@field(target.*, field.name)),
        .@"union" => switch (target.*) {
            inline else => |*payload| try copyContent(allocator, payload),
        },
        .int, .bool, .@"enum", .error_set, .void => {},
        else => @compileError("copyContent cannot copy " ++ @typeName(T)),
    }
}

/// Compares the content behind slices, with the presence of each optional,
/// the length of each slice, and the tag of each union.
fn eqlContent(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .optional => {
            const left = a orelse return b == null;
            const right = b orelse return false;
            return eqlContent(left, right);
        },
        .pointer => |pointer| switch (pointer.size) {
            .slice => {
                if (pointer.child == u8) return std.mem.eql(u8, a, b);
                if (a.len != b.len) return false;
                for (a, b) |left, right| if (!eqlContent(left, right)) return false;
                return true;
            },
            else => @compileError("eqlContent cannot follow " ++ @typeName(T)),
        },
        .@"struct" => |info| {
            inline for (info.fields) |field| if (!eqlContent(@field(a, field.name), @field(b, field.name))) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |payload, tag| eqlContent(payload, @field(b, @tagName(tag))),
            };
        },
        .int, .bool, .@"enum", .error_set, .void => return a == b,
        else => @compileError("eqlContent cannot compare " ++ @typeName(T)),
    }
}

/// Build the semantic Buffer Search corpus before Fold and ReviewCard
/// disclosure projection. Returned Candidates borrow Diff and Review storage;
/// generated ReviewBody text and mappings use `allocator`.
pub fn buildSearchCandidates(allocator: std.mem.Allocator, inputs: SearchCandidateInputs) ![]search.Candidate {
    const diff = inputs.diff;
    const session_epoch = inputs.session_epoch;
    var disclosures: std.ArrayList(DisclosureKey) = .empty;
    defer disclosures.deinit(allocator);
    try appendCardDisclosures(allocator, &disclosures, diff, inputs.threads);
    for (inputs.threads) |thread| {
        try disclosures.append(allocator, .{ .review_card = .{ .comment = thread.root.id } });
        for (thread.replies) |reply| try disclosures.append(allocator, .{ .review_card = .{ .comment = reply.id } });
    }
    for (inputs.drafts) |draft| try disclosures.append(allocator, .{ .review_card = .{ .draft = draft.local_id } });

    const whole = switch (inputs.scope) {
        .hunks => null,
        .whole_file => |whole| whole,
    };
    const semantic = try buildWithComments(allocator, diff, inputs.layout, inputs.threads, .{
        .expanded_disclosures = disclosures.items,
        .drafts = inputs.drafts,
        .scope_projections = inputs.scope_projections,
        .only_file = inputs.only_file,
        .whole_file = whole != null,
        .selected_version = if (whole) |value| value.selected_version else .new,
        .blobs = if (whole) |value| value.blobs else &.{},
        .collapsed_rows = 0,
        .emphasis_cache = inputs.emphasis_cache,
        .side_by_side_plans = inputs.side_by_side_plans,
        .mention_names = inputs.mention_names,
    });

    var candidates: std.ArrayList(search.Candidate) = .empty;
    var corpus_order: usize = 0;
    var file_index: usize = 0;
    for (semantic.rows) |row| switch (row) {
        .file_header => |header| file_index = fileIndex(diff, header.file) orelse continue,
        .line => |line| try appendSourceCandidate(allocator, &candidates, &corpus_order, session_epoch, diff.files[file_index], file_index, line.line, line.display_version),
        .line_pair => |pair| {
            if (pair.left != null and pair.right != null and
                (pair.left.?.line == pair.right.?.line or
                    (pair.left.?.line.kind == .context and pair.right.?.line.kind == .context and
                        std.mem.eql(u8, pair.left.?.line.text, pair.right.?.line.text))))
            {
                try appendNeutralSourceCandidate(allocator, &candidates, &corpus_order, session_epoch, diff.files[file_index], file_index, pair.left.?.line, pair.right.?.line);
            } else {
                if (pair.left) |left| try appendSourceCandidate(allocator, &candidates, &corpus_order, session_epoch, diff.files[file_index], file_index, left.line, .old);
                if (pair.right) |right| try appendSourceCandidate(allocator, &candidates, &corpus_order, session_epoch, diff.files[file_index], file_index, right.line, .new);
            }
        },
        .comment => |card| {
            const comment = card.commentItem();
            if (!comment.deleted and !hasBodyOwner(candidates.items, .{ .comment = comment.id })) {
                const body = try review_card.ReviewBody.parseWithMentions(allocator, try terminal_text.sanitize(allocator, comment.body), inputs.mention_names);
                try search.appendReviewBodyCandidates(allocator, body, .{ .comment = comment.id }, session_epoch, &corpus_order, &candidates);
            }
        },
        .draft => |card| {
            const draft = card.draftItem();
            if (!hasBodyOwner(candidates.items, .{ .draft = draft.local_id })) {
                const body = try review_card.ReviewBody.parseWithMentions(allocator, try terminal_text.sanitize(allocator, draft.body), inputs.mention_names);
                try search.appendReviewBodyCandidates(allocator, body, .{ .draft = draft.local_id }, session_epoch, &corpus_order, &candidates);
            }
        },
        else => {},
    };
    return candidates.toOwnedSlice(allocator);
}

/// Every disclosure that can hide a whole ReviewCard: each resolved Thread and
/// each outdated and opposite-version section.
fn appendCardDisclosures(allocator: std.mem.Allocator, disclosures: *std.ArrayList(DisclosureKey), diff: model.Diff, threads: []const Thread) !void {
    try disclosures.append(allocator, .outdated_review);
    for (diff.files) |*file| {
        try disclosures.append(allocator, .{ .outdated_file = file });
        try disclosures.append(allocator, .{ .opposite_version = file });
    }
    for (threads) |thread| {
        if (thread.resolved) try disclosures.append(allocator, .{ .resolved_thread = thread.root.id });
    }
}

/// One ReviewCard of the unified Buffer with every disclosure open.
pub const ReviewCardNode = struct {
    owner: review_card.Owner,
    parent: ?review_card.Owner,
    depth: usize,
    role: review_card.CardRole,
    /// The scope of the card's Thread root, projected for a Draft.
    scope: review.CommentScope,
    source: review_card.Source,
};

/// The ReviewCards that `buildWithComments` shows when every disclosure is
/// open, in Buffer row order. Weave decides placement, parents, and posted
/// aliases, so this list cannot disagree with the DiffPane. Every temporary
/// row also uses `allocator`, so pass an arena.
pub fn reviewCardNodes(allocator: std.mem.Allocator, diff: model.Diff, threads: []const Thread, opts: BuildOptions) BuildError![]ReviewCardNode {
    var disclosures: std.ArrayList(DisclosureKey) = .empty;
    try appendCardDisclosures(allocator, &disclosures, diff, threads);
    var options = opts;
    options.scratch_allocator = allocator;
    options.fold_context = false;
    options.whole_file = false;
    options.only_file = null;
    options.collapsed_rows = 1;
    options.expanded_disclosures = disclosures.items;
    const buf = try buildWithComments(allocator, diff, .unified, threads, options);
    var nodes: std.ArrayList(ReviewCardNode) = .empty;
    for (buf.rows, 0..) |row, index| {
        const card_row = cardAt(row) orelse continue;
        const card = card_row.card.?;
        if (card.rows.start != index) continue;
        try nodes.append(allocator, .{
            .owner = card_row.owner,
            .parent = if (card.parent) |parent| cardAt(buf.rows[parent.rows.start]).?.owner else null,
            .depth = card.depth,
            .role = card.role,
            .scope = card_row.scope,
            .source = card_row.source,
        });
    }
    return nodes.toOwnedSlice(allocator);
}

fn fileIndex(diff: model.Diff, file: *const model.File) ?usize {
    for (diff.files, 0..) |*candidate, index| if (candidate == file) return index;
    return null;
}

fn hasBodyOwner(candidates: []const search.Candidate, owner: search.ReviewBodyOwner) bool {
    for (candidates) |candidate| switch (candidate.location) {
        .review_body => |body| if (std.meta.eql(body.owner, owner)) return true,
        .source => {},
    };
    return false;
}

fn appendSourceCandidate(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(search.Candidate),
    corpus_order: *usize,
    session_epoch: u64,
    file: model.File,
    file_index: usize,
    line: *const model.Line,
    display_version: ?SelectedVersion,
) !void {
    const relation: search.VersionRelation = if (display_version) |version|
        (if (version == .old) .old else .new)
    else if (line.old_no != 0 and line.new_no != 0)
        .neutral
    else if (line.old_no != 0)
        .old
    else
        .new;
    try candidates.append(allocator, sourceCandidate(file, file_index, line.text, line.oldNo(), line.newNo(), relation, corpus_order.*, session_epoch));
    corpus_order.* += 1;
}

fn appendNeutralSourceCandidate(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(search.Candidate),
    corpus_order: *usize,
    session_epoch: u64,
    file: model.File,
    file_index: usize,
    old: *const model.Line,
    new: *const model.Line,
) !void {
    try candidates.append(allocator, sourceCandidate(file, file_index, old.text, old.oldNo(), new.newNo(), .neutral, corpus_order.*, session_epoch));
    corpus_order.* += 1;
}

fn sourceCandidate(
    file: model.File,
    file_index: usize,
    text: []const u8,
    old_line: ?u32,
    new_line: ?u32,
    relation: search.VersionRelation,
    corpus_order: usize,
    session_epoch: u64,
) search.Candidate {
    return .{
        .text = text,
        .location = .{ .source = .{
            .file_index = file_index,
            .relation = relation,
            .old_path = file.old_path,
            .new_path = file.new_path,
            .old_line = old_line,
            .new_line = new_line,
        } },
        .corpus_order = corpus_order,
        .session_epoch = session_epoch,
    };
}

fn contentStatus(statuses: []const model.FileContent, file_index: usize) model.FileContent {
    if (file_index >= statuses.len) return .{};
    return statuses[file_index];
}

fn unavailableOrBinary(status: ?model.FileContentStatus) ?model.FileContentStatus {
    const value = status orelse return null;
    return switch (value) {
        .binary, .unavailable => value,
        .text => null,
    };
}

fn placeholderState(status: model.FileContentStatus) ?VersionContentState {
    return switch (status) {
        .text => null,
        .binary => |size| .{ .binary = size },
        .unavailable => .{ .unavailable = status },
    };
}

fn emitStatusPlaceholders(
    allocator: std.mem.Allocator,
    rows: *std.ArrayList(Row),
    layout: Layout,
    file: *const model.File,
    content: model.FileContent,
) !void {
    const old = if (unavailableOrBinary(content.old)) |status| placeholderState(status) else null;
    const new = if (unavailableOrBinary(content.new)) |status| placeholderState(status) else null;
    switch (layout) {
        .unified => {
            if (old) |status| try rows.append(allocator, .{ .status_placeholder = .{ .file = file, .old = status } });
            if (new) |status| try rows.append(allocator, .{ .status_placeholder = .{ .file = file, .new = status } });
        },
        .side_by_side => if (old != null or new != null)
            try rows.append(allocator, .{ .status_placeholder = .{ .file = file, .old = old, .new = new } }),
    }
}

/// Mutable weaving context shared by the emit helpers: the row sink plus the
/// threads/Drafts being placed and a per-Draft `emitted` guard. Reply Drafts are
/// placed relative to their parent, so the guard keeps each Draft to a single
/// row; root Drafts are placed by anchor.
const Weave = struct {
    a: std.mem.Allocator,
    rows: *std.ArrayList(Row),
    tree_starts: *std.ArrayList(usize),
    projection_scratch: *std.heap.ArenaAllocator,
    card_count: usize = 0,
    threads: []const Thread,
    drafts: []const Draft,
    /// Index-aligned with `drafts`; set once the Draft has been placed.
    emitted: []bool,
    emitted_threads: []bool,
    anchors: AnchorIndex,
    replies: ReplyIndex,
    parents: ParentIndex,
    ancestry_limit: usize,
    expanded_disclosures: DisclosureSet,
    opts: BuildOptions,
    card_scope: review.CommentScope = .review,
    span_cursors: SpanCursors = .{},

    /// Complete each parent subtree before the next sibling.
    fn emitThread(w: *Weave, t: *const Thread) !void {
        const index = (@intFromPtr(t) - @intFromPtr(w.threads.ptr)) / @sizeOf(Thread);
        if (w.emitted_threads[index]) return;
        if (t.resolved) {
            const key: DisclosureKey = .{ .resolved_thread = t.root.id };
            const expanded = w.expanded_disclosures.contains(disclosureId(key));
            if (!expanded) {
                try w.rows.append(w.a, .{ .disclosure = .{ .key = key, .kind = .resolved_thread, .expanded = false, .count = t.replies.len, .author = t.root.author } });
                return;
            }
        }
        try w.emitThreadContent(t, t.resolved);
    }

    fn emitThreadContent(w: *Weave, t: *const Thread, resolved_header: bool) !void {
        const index = (@intFromPtr(t) - @intFromPtr(w.threads.ptr)) / @sizeOf(Thread);
        if (w.emitted_threads[index]) return;
        w.emitted_threads[index] = true;
        w.card_scope = t.scope();
        const parent: Parent = .{ .comment = t.root.id };
        var indentation = CardIndentation.init(w.opts.card_width, w.maxReplyDepth(parent, w.ancestry_limit));
        indentation.relative = w.parentUnavailable(if (t.root.parent_id) |id| .{ .comment = id } else null);
        const start = w.rows.items.len;
        try w.emitComment(t.root, 0, indentation, if (resolved_header) t else null, t.resolved);
        try w.emitRepliesTo(parent, 1, indentation);
        try w.tree_starts.append(w.a, start);
    }

    /// Parse authored bytes into a width-independent ReviewBody and project the
    /// shared ReviewCardRow shape used by root Comments, Replies, and Drafts.
    fn emitComment(w: *Weave, c: *const Comment, depth: usize, indentation: CardIndentation, resolved_thread: ?*const Thread, thread_resolved: bool) !void {
        const is_reply = depth > 0 or c.parent_id != null;
        const owner: review_card.Owner = .{ .comment = c.id };
        const author = if (resolved_thread) |thread| try std.fmt.allocPrint(w.a, "▾ ✓ Resolved · {s} · {d} replies", .{ c.author, thread.replies.len }) else c.author;
        const title = try cardTitle(w.a, try indentation.state(w.a, depth), author, &commentStates(c));
        const parsed = try review_card.ReviewBody.parseWithMentions(w.a, try terminal_text.sanitize(w.a, c.body), w.opts.mention_names);
        try w.projectCard(parsed, .{
            .owner = owner,
            .source = .{ .comment = c },
            .scope = w.card_scope,
            .role = if (c.deleted)
                (if (is_reply) .deleted_reply else .deleted_comment)
            else if (is_reply)
                .comment_reply
            else
                .comment,
            .header = title,
            .plain_header = title,
            .resolved_thread = resolved_thread != null,
            .thread_resolved = thread_resolved,
            .content_width = cardContentWidth(w.opts.card_width, indentation.offset(depth)),
            .depth = depth,
            .indent = indentation.offset(depth),
            .metrics = w.opts.cell_metrics,
            .collapsed_rows = w.opts.collapsed_rows,
            .expanded = w.expanded_disclosures.contains(disclosureId(.{ .review_card = owner })),
        });
    }

    fn projectCard(w: *Weave, body: review_card.ReviewBody, options: review_card.Options) !void {
        defer _ = w.projection_scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        try review_card.projectInto(w.a, w.projection_scratch.allocator(), body, options, w);
        w.card_count += 1;
    }

    pub fn append(w: *Weave, row: ReviewCardRow) !void {
        try w.rows.append(w.a, switch (row.owner) {
            .comment => .{ .comment = row },
            .draft => .{ .draft = row },
        });
    }

    /// Append one Draft row (marking it emitted), then cascade its own pending
    /// reply-Drafts right after it, so a reply chain nests under its root.
    fn emitDraft(w: *Weave, i: usize) std.mem.Allocator.Error!void {
        if (w.parents.get(parentKey(.{ .draft = w.drafts[i].local_id })).? == .comment) {
            w.emitted[i] = true;
            return;
        }
        var indentation = CardIndentation.init(w.opts.card_width, w.maxReplyDepth(.{ .draft = w.drafts[i].local_id }, w.ancestry_limit));
        w.card_scope = draftScope(&w.drafts[i], w.opts);
        indentation.relative = w.parentUnavailable(w.drafts[i].parent);
        const start = w.rows.items.len;
        try w.emitDraftAt(i, 0, indentation);
        if (w.rows.items.len > start) try w.tree_starts.append(w.a, start);
    }

    fn emitDraftAt(w: *Weave, i: usize, depth: usize, indentation: CardIndentation) std.mem.Allocator.Error!void {
        if (w.emitted[i]) return;
        w.emitted[i] = true;
        const d = &w.drafts[i];
        // Fetched Comments replace posted Drafts through the ParentIndex alias.
        // Until then, the posted Draft retains its place and known ancestry.
        const is_reply = d.parent != null;
        const owner: review_card.Owner = .{ .draft = d.local_id };
        const ancestry = try indentation.state(w.a, depth);
        const states = draftStates(d);
        const parsed = try review_card.ReviewBody.parseWithMentions(w.a, try terminal_text.sanitize(w.a, d.body), w.opts.mention_names);
        const role: review_card.CardRole = if (d.state == .outcome_unknown)
            (if (is_reply) .outcome_unknown_reply else .outcome_unknown)
        else if (is_reply)
            .draft_reply
        else
            .draft;
        try w.projectCard(parsed, .{
            .owner = owner,
            .source = .{ .draft = d },
            .scope = w.card_scope,
            .role = role,
            .header = try cardTitle(w.a, ancestry, "✎ draft", &states),
            .plain_header = try cardTitle(w.a, ancestry, "draft", &states),
            .content_width = cardContentWidth(w.opts.card_width, indentation.offset(depth)),
            .depth = depth,
            .indent = indentation.offset(depth),
            .metrics = w.opts.cell_metrics,
            .collapsed_rows = w.opts.collapsed_rows,
            .expanded = w.expanded_disclosures.contains(disclosureId(.{ .review_card = owner })),
        });
        try w.emitRepliesTo(.{ .draft = d.local_id }, depth + 1, indentation);
    }

    fn emitDraftSnapshot(w: *Weave, i: usize) std.mem.Allocator.Error!void {
        const draft = &w.drafts[i];
        if (draft.snapshot) |snapshot| {
            var lines = std.mem.splitScalar(u8, snapshot.text, '\n');
            var line_index: u32 = 0;
            while (lines.next()) |line| : (line_index += 1) {
                try w.rows.append(w.a, .{ .snapshot = .{
                    .draft = draft,
                    .line = line,
                    .selected = line_index >= snapshot.selection_start and line_index < snapshot.selection_start +| snapshot.selection_len,
                } });
            }
        }
        try w.emitDraft(i);
    }

    /// Emit every not-yet-placed reply Draft whose parent is `parent`, recursively
    /// (so a reply-to-a-reply-Draft nests correctly). The `emitted` guard bounds
    /// the recursion even if the parent graph contains a cycle.
    fn emitRepliesTo(w: *Weave, parent: Parent, depth: usize, indentation: CardIndentation) std.mem.Allocator.Error!void {
        const children = w.replies.get(parentKey(parent)) orelse return;
        for (children.items) |item| switch (item) {
            .comment => |comment| {
                try w.emitComment(comment, depth, indentation, null, false);
                try w.emitRepliesTo(.{ .comment = comment.id }, depth + 1, indentation);
            },
            .draft => |index| try w.emitDraftAt(index, depth, indentation),
        };
    }

    fn parentUnavailable(w: *const Weave, parent: ?Parent) bool {
        return if (parent) |value| !w.parents.contains(parentKey(value)) else false;
    }

    fn outdatedThreadKind(w: *const Weave, thread: *const Thread) OutdatedItemKind {
        if (w.hasDraftReply(.{ .comment = thread.root.id }, w.ancestry_limit)) return .draft;
        return if (thread.resolved) .resolved_thread else .unresolved_thread;
    }

    fn hasDraftReply(w: *const Weave, parent: Parent, remaining: usize) bool {
        if (remaining == 0) return false;
        const children = w.replies.get(parentKey(parent)) orelse return false;
        for (children.items) |item| switch (item) {
            .draft => return true,
            .comment => |comment| if (w.hasDraftReply(.{ .comment = comment.id }, remaining - 1)) return true,
        };
        return false;
    }

    fn maxReplyDepth(w: *const Weave, parent: Parent, remaining: usize) usize {
        if (remaining == 0) return 0;
        const children = w.replies.get(parentKey(parent)) orelse return 0;
        var deepest: usize = 0;
        for (children.items) |item| {
            const child: Parent = switch (item) {
                .comment => |comment| .{ .comment = comment.id },
                .draft => |index| .{ .draft = w.drafts[index].local_id },
            };
            deepest = @max(deepest, 1 + w.maxReplyDepth(child, remaining - 1));
        }
        return deepest;
    }

    /// Emit a hunk's lines in unified layout: one row per line, each followed by
    /// any inline threads and root Drafts anchored to it.
    fn emitUnifiedHunk(
        w: *Weave,
        file: *const model.File,
        lines: []const model.Line,
        emphasis: []const []const Segment,
        folds: []const Fold,
    ) !void {
        var i: usize = 0;
        while (i < lines.len) {
            if (foldStartingAt(folds, &lines[i])) |f| {
                const key: DisclosureKey = .{ .fold = f.id };
                const expanded = w.expanded_disclosures.contains(disclosureId(key));
                try w.rows.append(w.a, .{ .disclosure = .{ .key = key, .kind = .fold, .expanded = expanded, .count = f.lines.len } });
                if (!expanded) {
                    i += f.lines.len;
                    continue;
                }
            }
            try w.rows.append(w.a, .{ .line = try decoratedLine(w.a, &lines[i], w.span_cursors.lineSpans(lines[i]), emphasis[i]) });
            try w.weaveInline(file, &lines[i]);
            i += 1;
        }
    }

    fn emitUnifiedWholeFile(w: *Weave, file: *const model.File, lines: []const *const model.Line, side: SelectedVersion) !void {
        for (lines) |line| {
            var projected = try decoratedLine(w.a, line, w.span_cursors.lineSpans(line.*), &.{});
            projected.display_version = side;
            try w.rows.append(w.a, .{ .line = projected });
            try w.weaveInlineSide(file, line, side);
        }
    }

    fn emitInlineSide(w: *Weave, file: *const model.File, selected: SelectedVersion) !void {
        const side: AnchorSide = if (selected == .old) .old else .new;
        for (w.threads, 0..) |*thread, index| {
            if (!w.emitted_threads[index] and threadCurrentOnSide(thread.*, file.*, side)) try w.emitThread(thread);
        }
        for (w.drafts, 0..) |*draft, index| {
            if (!w.emitted[index] and draft.parent == null and draftCurrentOnSide(draft, w.opts, file.*, side)) try w.emitDraft(index);
        }
    }

    fn emitVersionDisclosure(w: *Weave, file: *const model.File, selected: SelectedVersion) !void {
        const opposite: AnchorSide = if (selected == .old) .new else .old;
        var count: usize = 0;
        for (w.threads, 0..) |thread, index| {
            if (!w.emitted_threads[index] and threadCurrentOnSide(thread, file.*, opposite)) count += 1;
        }
        for (w.drafts, 0..) |*draft, index| {
            if (!w.emitted[index] and draft.parent == null and draftCurrentOnSide(draft, w.opts, file.*, opposite)) count += 1;
        }
        if (count == 0) return;
        const key: DisclosureKey = .{ .opposite_version = file };
        const expanded = w.expanded_disclosures.contains(disclosureId(key));
        try w.rows.append(w.a, .{ .disclosure = .{
            .key = key,
            .kind = .opposite_version,
            .expanded = expanded,
            .count = count,
            .path = if (opposite == .old) file.old_path else file.new_path,
        } });
        for (w.threads, 0..) |*thread, index| {
            if (w.emitted_threads[index] or !threadCurrentOnSide(thread.*, file.*, opposite)) continue;
            if (expanded) try w.emitThread(thread) else w.emitted_threads[index] = true;
        }
        for (w.drafts, 0..) |*draft, index| {
            if (w.emitted[index] or draft.parent != null or !draftCurrentOnSide(draft, w.opts, file.*, opposite)) continue;
            if (expanded) try w.emitDraft(index) else w.emitted[index] = true;
        }
    }

    fn emitSideBySideWholeFile(
        w: *Weave,
        file: *const model.File,
        old_lines: ?[]const *const model.Line,
        new_lines: ?[]const *const model.Line,
    ) !void {
        var old_cursor: usize = 0;
        var new_cursor: usize = 0;
        for (file.hunks) |hunk| {
            const old_gap_end = gapEnd(old_lines, old_cursor);
            const new_gap_end = gapEnd(new_lines, new_cursor);
            try w.emitWholeFileGap(
                if (old_lines) |lines| lines[old_cursor..old_gap_end] else &.{},
                if (new_lines) |lines| lines[new_cursor..new_gap_end] else &.{},
            );
            old_cursor = old_gap_end;
            new_cursor = new_gap_end;

            const old_present = file.status != .added;
            const new_present = file.status != .removed;
            if (old_present and new_present) {
                try w.emitSideBySideHunk(file, hunk.lines, &.{});
            } else if (old_present) {
                try w.emitWholeFileSideHunk(file, hunk.lines, .old);
            } else if (new_present) {
                try w.emitWholeFileSideHunk(file, hunk.lines, .new);
            }
            if (old_lines) |lines| {
                while (old_cursor < lines.len and lines[old_cursor].in_hunk) old_cursor += 1;
            }
            if (new_lines) |lines| {
                while (new_cursor < lines.len and lines[new_cursor].in_hunk) new_cursor += 1;
            }
        }
        try w.emitWholeFileGap(
            if (old_lines) |lines| lines[old_cursor..] else &.{},
            if (new_lines) |lines| lines[new_cursor..] else &.{},
        );
    }

    fn emitWholeFileGap(w: *Weave, old: []const *const model.Line, new: []const *const model.Line) !void {
        const pair_count = @min(old.len, new.len);
        for (0..pair_count) |index| try w.emitWholeFilePair(old[index], new[index]);
        for (old[pair_count..]) |line| try w.emitWholeFilePair(line, null);
        for (new[pair_count..]) |line| try w.emitWholeFilePair(null, line);
    }

    fn emitWholeFilePair(w: *Weave, old: ?*const model.Line, new: ?*const model.Line) !void {
        var pair: LinePair = .{};
        if (old) |line| {
            pair.left = try decoratedLine(w.a, line, w.span_cursors.lineSpansForSide(line.*, .old), &.{});
            pair.left.?.display_version = .old;
        }
        if (new) |line| {
            pair.right = try decoratedLine(w.a, line, w.span_cursors.lineSpansForSide(line.*, .new), &.{});
            pair.right.?.display_version = .new;
        }
        try w.rows.append(w.a, .{ .line_pair = pair });
    }

    fn emitWholeFileSideHunk(w: *Weave, file: *const model.File, lines: []const model.Line, side: SelectedVersion) !void {
        for (lines) |*line| {
            if ((side == .old and line.old_no == 0) or (side == .new and line.new_no == 0)) continue;
            try w.emitWholeFilePair(if (side == .old) line else null, if (side == .new) line else null);
            try w.weaveInlineSide(file, line, side);
        }
    }

    /// Emit a hunk's lines in side-by-side layout: old on the left, new on the
    /// right, modified pairs aligned on one row. Inline threads are woven after
    /// the pair that carries their anchored line (once per underlying line, so a
    /// context line — present on both sides — doesn't double-emit).
    fn emitSideBySideHunk(
        w: *Weave,
        file: *const model.File,
        lines: []const model.Line,
        folds: []const Fold,
    ) !void {
        var i: usize = 0;
        while (i < lines.len) {
            if (foldStartingAt(folds, &lines[i])) |f| {
                const key: DisclosureKey = .{ .fold = f.id };
                const expanded = w.expanded_disclosures.contains(disclosureId(key));
                try w.rows.append(w.a, .{ .disclosure = .{ .key = key, .kind = .fold, .expanded = expanded, .count = f.lines.len } });
                if (!expanded) {
                    i += f.lines.len;
                    continue;
                }
            }
            switch (lines[i].kind) {
                .context => {
                    const line = try decoratedLine(w.a, &lines[i], w.span_cursors.lineSpans(lines[i]), &.{});
                    const pair: LinePair = if (lines[i].new_no == 0)
                        .{ .left = line }
                    else if (lines[i].old_no == 0)
                        .{ .right = line }
                    else
                        .{ .left = line, .right = line };
                    try w.rows.append(w.a, .{ .line_pair = pair });
                    try w.weaveInline(file, &lines[i]);
                    i += 1;
                },
                .added => {
                    // An added run with no preceding removed: right side only.
                    const start = i;
                    while (i < lines.len and lines[i].kind == .added) i += 1;
                    var p = start;
                    while (p < i) : (p += 1) {
                        try w.rows.append(w.a, .{ .line_pair = .{ .right = try decoratedLine(w.a, &lines[p], w.span_cursors.lineSpans(lines[p]), &.{}) } });
                        try w.weaveInline(file, &lines[p]);
                    }
                },
                .removed => {
                    const block = changeBlockAt(lines, i);
                    i += block.removed.len + block.added.len;
                    try w.emitSideBySideChangeBlock(file, block.removed, block.added);
                },
            }
        }
    }

    fn emitSideBySideChangeBlock(
        w: *Weave,
        file: *const model.File,
        removed: []const model.Line,
        added: []const model.Line,
    ) !void {
        if (w.opts.side_by_side_plans) |plans| if (plans.blocks.get(&removed[0])) |steps| {
            return w.emitChangeSteps(file, removed, added, steps);
        };
        var scratch: ChangeBlockScratch = .init(std.heap.page_allocator);
        defer scratch.deinit();
        try w.emitChangeSteps(file, removed, added, try planChangeBlock(w.a, &scratch, removed, added));
    }

    fn emitChangeSteps(
        w: *Weave,
        file: *const model.File,
        removed: []const model.Line,
        added: []const model.Line,
        steps: []const ChangeStep,
    ) !void {
        var old_cursor: usize = 0;
        var new_cursor: usize = 0;
        for (steps) |step| switch (step) {
            .pair => |segments| {
                const left = try decoratedLine(w.a, &removed[old_cursor], w.span_cursors.lineSpans(removed[old_cursor]), segments.old);
                const right = try decoratedLine(w.a, &added[new_cursor], w.span_cursors.lineSpans(added[new_cursor]), segments.new);
                try w.rows.append(w.a, .{ .line_pair = .{ .left = left, .right = right } });
                try w.weaveInline(file, right.line);
                try w.weaveInline(file, left.line);
                old_cursor += 1;
                new_cursor += 1;
            },
            .left => {
                try w.emitLeft(file, &removed[old_cursor]);
                old_cursor += 1;
            },
            .right => {
                try w.emitRight(file, &added[new_cursor]);
                new_cursor += 1;
            },
        };
        for (removed[old_cursor..]) |*line| try w.emitLeft(file, line);
        for (added[new_cursor..]) |*line| try w.emitRight(file, line);
    }

    fn emitLeft(w: *Weave, file: *const model.File, line: *const model.Line) !void {
        const left = try decoratedLine(w.a, line, w.span_cursors.lineSpans(line.*), &.{});
        try w.rows.append(w.a, .{ .line_pair = .{ .left = left } });
        try w.weaveInline(file, left.line);
    }

    fn emitRight(w: *Weave, file: *const model.File, line: *const model.Line) !void {
        const right = try decoratedLine(w.a, line, w.span_cursors.lineSpans(line.*), &.{});
        try w.rows.append(w.a, .{ .line_pair = .{ .right = right } });
        try w.weaveInline(file, right.line);
    }

    /// Append any current/moved inline threads anchored to `ln` in `file`
    /// (respecting the resolved toggle), then any root Drafts anchored there.
    /// Outdated threads are grouped separately; reply Drafts follow their parent.
    fn weaveInline(w: *Weave, file: *const model.File, ln: *const model.Line) !void {
        // Blob-synthesized context lines (whole-file gaps) carry no diff anchor —
        // only Hunk lines bind comments/Drafts (M9 anchor safety).
        if (!ln.in_hunk) return;
        if (w.anchors.count() == 0) return;
        const new = if (ln.newNo()) |line| w.anchors.get(.{ .path = file.new_path, .line = line, .side = .new }) else null;
        const old = if (ln.oldNo()) |line| w.anchors.get(.{ .path = file.old_path, .line = line, .side = .old }) else null;
        const new_threads = if (new) |bucket| bucket.threads.items else &.{};
        const old_threads = if (old) |bucket| bucket.threads.items else &.{};
        var new_index: usize = 0;
        var old_index: usize = 0;
        while (new_index < new_threads.len or old_index < old_threads.len) {
            const take_new = old_index == old_threads.len or (new_index < new_threads.len and new_threads[new_index] < old_threads[old_index]);
            const index = if (take_new) new_threads[new_index] else old_threads[old_index];
            if (take_new) new_index += 1 else old_index += 1;
            try w.emitThread(&w.threads[index]);
        }
        // Root anchored Drafts hang off the same line, after any published
        // thread. Reply Drafts are placed under their parent, not by anchor.
        const new_drafts = if (new) |bucket| bucket.drafts.items else &.{};
        const old_drafts = if (old) |bucket| bucket.drafts.items else &.{};
        new_index = 0;
        old_index = 0;
        while (new_index < new_drafts.len or old_index < old_drafts.len) {
            const take_new = old_index == old_drafts.len or (new_index < new_drafts.len and new_drafts[new_index] < old_drafts[old_index]);
            const index = if (take_new) new_drafts[new_index] else old_drafts[old_index];
            if (take_new) new_index += 1 else old_index += 1;
            try w.emitDraft(index);
        }
    }

    fn weaveInlineSide(w: *Weave, file: *const model.File, line: *const model.Line, side: SelectedVersion) !void {
        if (!line.in_hunk or w.anchors.count() == 0) return;
        const bucket = switch (side) {
            .old => if (line.oldNo()) |number| w.anchors.get(.{ .path = file.old_path, .line = number, .side = .old }) else null,
            .new => if (line.newNo()) |number| w.anchors.get(.{ .path = file.new_path, .line = number, .side = .new }) else null,
        } orelse return;
        for (bucket.threads.items) |index| try w.emitThread(&w.threads[index]);
        for (bucket.drafts.items) |index| try w.emitDraft(index);
    }
};

const CardIndentation = struct {
    unit: usize,
    budget: usize,
    relative: bool = false,

    fn init(width: usize, deepest: usize) CardIndentation {
        const body_width = cardContentWidth(width, anchor_cols);
        const budget = body_width -| 40;
        var unit: usize = if (width >= 100) 4 else if (width >= 80) 3 else if (width >= 60) 2 else 1;
        while (unit > 1 and deepest *| unit > budget) unit -= 1;
        return .{ .unit = unit, .budget = budget };
    }

    /// The left border column. Column 0 stays free for the Anchor Indicator.
    fn offset(self: CardIndentation, depth: usize) usize {
        return anchor_cols + @min(depth *| self.unit, self.budget);
    }

    /// The ancestry state that the Title names first when the indent cannot show it.
    fn state(self: CardIndentation, allocator: std.mem.Allocator, depth: usize) !?[]const u8 {
        if (self.relative and depth == 0) return "parent unavailable";
        if (depth *| self.unit > self.budget) return try std.fmt.allocPrint(allocator, "{s}depth {d}", .{ if (self.relative) "known relative " else "", depth });
        return null;
    }
};

/// A ReviewCard Title: the ancestry state that the indent cannot show, the
/// author or the Draft marker, then each other state in parentheses, as in
/// `depth 21 · ✎ draft (posted, suggestion)`.
fn cardTitle(allocator: std.mem.Allocator, ancestry: ?[]const u8, name: []const u8, states: []const ?[]const u8) ![]const u8 {
    var title: std.ArrayList(u8) = .empty;
    if (ancestry) |text| try title.print(allocator, "{s} · ", .{text});
    try title.appendSlice(allocator, name);
    var count: usize = 0;
    for (states) |value| if (value) |text| {
        try title.appendSlice(allocator, if (count > 0) ", " else if (name.len > 0) " (" else "(");
        try title.appendSlice(allocator, text);
        count += 1;
    };
    if (count > 0) try title.append(allocator, ')');
    return title.toOwnedSlice(allocator);
}

fn commentStates(c: *const Comment) [2]?[]const u8 {
    return .{
        if (c.deleted) "deleted" else null,
        if (c.suggestion() != null) "suggestion" else null,
    };
}

fn draftStates(d: *const Draft) [2]?[]const u8 {
    return .{
        switch (d.state) {
            .draft => null,
            .submitting => "submitting",
            .posted => "posted",
            .failed => "failed",
            .outcome_unknown => "outcome unknown",
        },
        if (d.kind == .suggestion) "suggestion" else null,
    };
}

/// The ReviewCard Title without the ancestry state, as in `Ada (deleted)` or
/// `✎ draft (posted, suggestion)`.
pub fn reviewCardAuthor(allocator: std.mem.Allocator, source: review_card.Source) ![]const u8 {
    return switch (source) {
        .comment => |c| cardTitle(allocator, null, c.author, &commentStates(c)),
        .draft => |d| cardTitle(allocator, null, "✎ draft", &draftStates(d)),
    };
}

fn cardContentWidth(width: usize, indent: usize) usize {
    return @max(width -| 4 -| indent, 1);
}

fn decoratedLine(allocator: std.mem.Allocator, line: *const model.Line, spans: []const decoration.Span, emphasis: []const Segment) decoration.Error!LineRow {
    const decorated = decoration.decorate(allocator, line.text, spans, emphasis) catch |err| switch (err) {
        // Bitbucket's diff is authoritative and can differ slightly from the
        // fetched blob used for highlighting (for example around normalized
        // whitespace). Keep that one line plain instead of rejecting the whole
        // Buffer and losing highlighting for every subsequent File.
        error.InvalidSpan => try decoration.decorate(allocator, line.text, &.{}, emphasis),
        error.InvalidEmphasis => return error.InvalidEmphasis,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .line = line, .decoration = decorated };
}

const SpanCursor = struct {
    spans: []const decoration.Span = &.{},
    next: usize = 0,

    fn lineSpans(cursor: *SpanCursor, number: ?u32) []const decoration.Span {
        const line = number orelse return &.{};
        while (cursor.next < cursor.spans.len and cursor.spans[cursor.next].line < line) cursor.next += 1;
        const first = cursor.next;
        while (cursor.next < cursor.spans.len and cursor.spans[cursor.next].line == line) cursor.next += 1;
        return cursor.spans[first..cursor.next];
    }
};

const SpanCursors = struct {
    old: ?SpanCursor = null,
    new: ?SpanCursor = null,

    fn init(highlights: []const bbr.highlight.highlighter.FileHighlights, file_idx: usize) SpanCursors {
        if (file_idx >= highlights.len) return .{};
        const file = highlights[file_idx];
        return .{
            .old = if (file.old) |result| .{ .spans = result.spans } else null,
            .new = if (file.new) |result| .{ .spans = result.spans } else null,
        };
    }

    fn lineSpans(cursors: *SpanCursors, line: model.Line) []const decoration.Span {
        return switch (line.kind) {
            .removed => if (cursors.old) |*cursor| cursor.lineSpans(line.oldNo()) else &.{},
            .added => if (cursors.new) |*cursor| cursor.lineSpans(line.newNo()) else &.{},
            .context => if (cursors.new) |*cursor|
                cursor.lineSpans(line.newNo())
            else if (cursors.old) |*cursor|
                cursor.lineSpans(line.oldNo())
            else
                &.{},
        };
    }

    fn lineSpansForSide(cursors: *SpanCursors, line: model.Line, side: SelectedVersion) []const decoration.Span {
        return switch (side) {
            .old => if (cursors.old) |*cursor| cursor.lineSpans(line.oldNo()) else &.{},
            .new => if (cursors.new) |*cursor| cursor.lineSpans(line.newNo()) else &.{},
        };
    }
};

const WholeFileContent = struct {
    side: SelectedVersion,
    blob: []const u8,
};

fn wholeFileContent(blobs: []const model.FileBlob, fi: usize, selected: SelectedVersion) ?WholeFileContent {
    if (fi >= blobs.len) return null;
    return switch (selected) {
        .old => .{ .side = .old, .blob = blobs[fi].old orelse return null },
        .new => .{ .side = .new, .blob = blobs[fi].new orelse return null },
    };
}

fn wholeFileUsableContent(blobs: []const model.FileBlob, fi: usize, selected: SelectedVersion) ?WholeFileContent {
    const content = wholeFileContent(blobs, fi, selected) orelse return null;
    return if (content.blob.len == 0) null else content;
}

fn wholeFileState(opts: BuildOptions, fi: usize, file: model.File) ?VersionContentState {
    return wholeFileStateFor(opts, fi, file, opts.selected_version);
}

fn wholeFileStateFor(opts: BuildOptions, fi: usize, file: model.File, selected: SelectedVersion) ?VersionContentState {
    if ((selected == .old and file.status == .added) or (selected == .new and file.status == .removed)) return .absent;
    if (wholeFileContent(opts.blobs, fi, selected)) |content| {
        return if (content.blob.len == 0) .empty else null;
    }
    const content = contentStatus(opts.content_statuses, fi);
    const status = switch (selected) {
        .old => content.old,
        .new => content.new,
    } orelse return .{ .loading = null };
    return placeholderState(status) orelse switch (status) {
        .text => |size| .{ .loading = size },
        else => unreachable,
    };
}

fn gapEnd(lines: ?[]const *const model.Line, start: usize) usize {
    const values = lines orelse return start;
    var end = start;
    while (end < values.len and !values[end].in_hunk) end += 1;
    return end;
}

fn spliceSide(allocator: std.mem.Allocator, file: model.File, blob: []const u8, side: SelectedVersion) ![]const *const model.Line {
    var blob_lines = try splitBlobLines(allocator, blob);
    defer blob_lines.deinit(allocator);
    var out: std.ArrayList(*const model.Line) = .empty;
    var cursor: u32 = 1;
    for (file.hunks) |hunk| {
        const start = if (side == .old) hunk.old_start else hunk.new_start;
        while (cursor < start) : (cursor += 1) {
            const text = blobLine(blob_lines.items, cursor) orelse break;
            const line = try allocator.create(model.Line);
            line.* = .{
                .old_no = if (side == .old) cursor else 0,
                .new_no = if (side == .new) cursor else 0,
                .kind = .context,
                .text = text,
                .in_hunk = false,
            };
            try out.append(allocator, line);
        }
        for (hunk.lines) |*line| {
            if ((side == .old and line.old_no != 0) or (side == .new and line.new_no != 0)) try out.append(allocator, line);
        }
        cursor = start + if (side == .old) hunk.old_count else hunk.new_count;
    }
    while (blobLine(blob_lines.items, cursor)) |text| : (cursor += 1) {
        const line = try allocator.create(model.Line);
        line.* = .{
            .old_no = if (side == .old) cursor else 0,
            .new_no = if (side == .new) cursor else 0,
            .kind = .context,
            .text = text,
            .in_hunk = false,
        };
        try out.append(allocator, line);
    }
    return out.toOwnedSlice(allocator);
}

/// Drop a single trailing newline so a body ending in `\n` doesn't emit a
/// spurious blank last row; interior blank lines are preserved.
fn trimTrailingNewline(s: []const u8) []const u8 {
    return if (s.len > 0 and s[s.len - 1] == '\n') s[0 .. s.len - 1] else s;
}

/// The 1-based `n`th line of a blob already split into lines, or null if out of
/// range (so gap loops stop cleanly at end-of-file).
fn blobLine(lines: []const []const u8, n: u32) ?[]const u8 {
    if (n == 0 or n > lines.len) return null;
    return lines[n - 1];
}

/// Split a blob into its lines, borrowing slices of `blob` (zero-copy). A single
/// trailing newline is not treated as an extra empty line, matching how editors
/// count lines; interior blank lines are preserved.
fn splitBlobLines(allocator: std.mem.Allocator, blob: []const u8) !std.ArrayList([]const u8) {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);
    if (blob.len == 0) return lines;
    const body = if (blob.len > 0 and blob[blob.len - 1] == '\n') blob[0 .. blob.len - 1] else blob;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| try lines.append(allocator, line);
    return lines;
}

/// Compute the folds for one hunk under the current scope. A maximal run of
/// context lines keeps `context_margin` lines next to each adjacent change and
/// folds the rest, provided at least `min_fold` lines would be hidden. Returns
/// no folds when `fold_context` is off (whole-file scope) or when an individual
/// fold's id is in `opts.expanded`. Fold ranges never overlap a change, so they
/// never split a modified pair in the side-by-side layout.
fn computeFolds(allocator: std.mem.Allocator, lines: []const model.Line, opts: BuildOptions) ![]const Fold {
    var folds: std.ArrayList(Fold) = .empty;
    if (!opts.fold_context) return folds.toOwnedSlice(allocator);

    var i: usize = 0;
    while (i < lines.len) {
        if (lines[i].kind != .context) {
            i += 1;
            continue;
        }
        const s = i;
        while (i < lines.len and lines[i].kind == .context) i += 1;
        const e = i; // context run [s, e)

        const keep_top: usize = if (s > 0) opts.context_margin else 0;
        const keep_bottom: usize = if (e < lines.len) opts.context_margin else 0;
        const run = e - s;
        if (run < keep_top + keep_bottom) continue;
        if (run - keep_top - keep_bottom < opts.min_fold) continue;

        const fold_start = s + keep_top;
        const fold_end = e - keep_bottom;
        try folds.append(allocator, .{ .id = &lines[fold_start], .lines = lines[fold_start..fold_end] });
    }
    return folds.toOwnedSlice(allocator);
}

fn foldStartingAt(folds: []const Fold, line_ptr: *const model.Line) ?Fold {
    for (folds) |f| {
        if (f.id == line_ptr) return f;
    }
    return null;
}

/// Compute intra-line emphasis for every line in a hunk. Returns a slice
/// index-aligned with `lines`; entries default to empty. A maximal run of
/// removed lines immediately followed by a run of added lines is treated as a
/// modification: removed[k] is word-diffed against added[k] (paired by index),
/// and if the two are similar enough both lines get their emphasis segments.
/// Pure adds, pure removes, and context stay empty (whole-line band).
fn computeEmphasis(allocator: std.mem.Allocator, lines: []const model.Line) ![]const []const Segment {
    const out = try allocator.alloc([]const Segment, lines.len);
    for (out) |*e| e.* = &.{};

    var i: usize = 0;
    while (i < lines.len) {
        if (lines[i].kind != .removed) {
            i += 1;
            continue;
        }
        const rem_start = i;
        while (i < lines.len and lines[i].kind == .removed) i += 1;
        const rem_end = i;
        if (i >= lines.len or lines[i].kind != .added) continue;
        const add_start = i;
        while (i < lines.len and lines[i].kind == .added) i += 1;
        const add_end = i;

        const pairs = @min(rem_end - rem_start, add_end - add_start);
        var k: usize = 0;
        while (k < pairs) : (k += 1) {
            const pair = try intraline.diff(allocator, lines[rem_start + k].text, lines[add_start + k].text);
            if (pair.whole_line or intraline.similarity(pair) >= emphasis_threshold) {
                out[rem_start + k] = pair.old;
                out[add_start + k] = pair.new;
            }
        }
    }
    return out;
}

fn isPrLevel(t: Thread) bool {
    return t.scope() == .review;
}

fn isFileOutdated(t: Thread, file: model.File) bool {
    if (t.root.state != .outdated) return false;
    return scopeMatchesFile(t.scope(), file);
}

fn threadCurrentInFile(t: Thread, file: model.File) bool {
    return t.root.state != .outdated and t.scope() == .file and scopeMatchesFile(t.scope(), file);
}

fn threadCurrentOnSide(thread: Thread, file: model.File, side: AnchorSide) bool {
    if (thread.root.state == .outdated or thread.scope() != .@"inline") return false;
    const anchor = thread.scope().@"inline";
    return switch (side) {
        .old => anchor.from != null and std.mem.eql(u8, anchor.path, file.old_path),
        .new => anchor.to != null and std.mem.eql(u8, anchor.path, file.new_path),
    };
}

fn projectedDraftAnchor(draft: *const Draft, opts: BuildOptions) ?review.Anchor {
    return switch (draftResolution(draft, opts)) {
        .unavailable => null,
        .resolved => |resolved| if (resolved.state == .outdated) null else switch (resolved.scope) {
            .@"inline" => |anchor| anchor,
            else => null,
        },
    };
}

fn draftOutdatedInFile(draft: *const Draft, opts: BuildOptions, file: model.File) bool {
    return switch (draftResolution(draft, opts)) {
        .unavailable => false,
        .resolved => |resolved| resolved.state == .outdated and scopeMatchesFile(resolved.scope, file),
    };
}

fn anchorMatchesFile(anchor: review.Anchor, file: model.File) bool {
    return if (anchor.to != null)
        std.mem.eql(u8, anchor.path, file.new_path)
    else
        std.mem.eql(u8, anchor.path, file.old_path);
}

/// Whether a Draft belongs to the current file scope. In the all-files view
/// (`only_file == null`) every Draft is in scope; in the isolate view only a
/// Draft anchored to the focused file is — so a stranded PR-level or other-file
/// Draft never leaks into a single-file projection.
fn draftInScope(d: *const Draft, diff: model.Diff, opts: BuildOptions) bool {
    const only = opts.only_file orelse return true;
    if (only >= diff.files.len) return false;
    return switch (draftResolution(d, opts)) {
        .unavailable => false,
        .resolved => |resolved| scopeMatchesFile(resolved.scope, diff.files[only]),
    };
}

/// Root Drafts (not replies) with no anchor — the PR-level "Pending" section.
fn countPendingRoots(drafts: []const Draft) usize {
    var n: usize = 0;
    for (drafts) |*d| {
        if (d.parent == null and d.effectiveScope() == .review) n += 1;
    }
    return n;
}

fn draftScope(draft: *const Draft, opts: BuildOptions) review.CommentScope {
    return switch (draftResolution(draft, opts)) {
        .unavailable => draft.effectiveScope(),
        .resolved => |resolved| resolved.scope,
    };
}

pub fn draftResolution(draft: *const Draft, opts: BuildOptions) anchor_projection.ScopeResolution {
    if (anchor_projection.findScope(opts.scope_projections, draft.local_id)) |resolution| return resolution;
    if (anchor_projection.find(opts.anchor_projections, draft.local_id)) |legacy| return switch (legacy) {
        .unavailable => .unavailable,
        .resolved => |resolved| .{ .resolved = .{ .state = resolved.state, .scope = .{ .@"inline" = resolved.anchor } } },
    };
    return .{ .resolved = .{ .state = .current, .scope = draft.effectiveScope() } };
}

fn draftCurrentInFile(draft: *const Draft, opts: BuildOptions, file: model.File) bool {
    return switch (draftResolution(draft, opts)) {
        .unavailable => false,
        .resolved => |resolved| resolved.state != .outdated and resolved.scope == .file and scopeMatchesFile(resolved.scope, file),
    };
}

fn draftCurrentOnSide(draft: *const Draft, opts: BuildOptions, file: model.File, side: AnchorSide) bool {
    const anchor = projectedDraftAnchor(draft, opts) orelse return false;
    return switch (side) {
        .old => anchor.from != null and std.mem.eql(u8, anchor.path, file.old_path),
        .new => anchor.to != null and std.mem.eql(u8, anchor.path, file.new_path),
    };
}

pub fn scopeMatchesFile(scope: review.CommentScope, file: model.File) bool {
    return switch (scope) {
        .review => false,
        .file => |value| std.mem.eql(u8, value.path, file.old_path) or std.mem.eql(u8, value.path, file.new_path),
        .@"inline" => |anchor| anchorMatchesFile(anchor, file),
    };
}

pub fn fileTallies(allocator: std.mem.Allocator, diff: model.Diff, threads: []const Thread, drafts: []const Draft, opts: BuildOptions) ![]const FileTally {
    const tallies = try allocator.alloc(FileTally, diff.files.len);
    @memset(tallies, .{});
    for (threads) |thread| for (diff.files, 0..) |file, index| {
        if (scopeMatchesFile(thread.scope(), file)) {
            tallies[index].comments += 1;
            break;
        }
    };
    for (drafts) |*draft| {
        if (draft.parent != null) continue;
        const resolution = draftResolution(draft, opts);
        const scope = switch (resolution) {
            .unavailable => continue,
            .resolved => |resolved| resolved.scope,
        };
        for (diff.files, 0..) |file, index| if (scopeMatchesFile(scope, file)) {
            tallies[index].drafts += 1;
            break;
        };
    }
    return tallies;
}

// ---------------------------------------------------------------------------
// Tests — hermetic; build a Diff via the parser, then flatten it.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "ReviewCard rail storage stays linear in Reply count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const depth = 128;
    const comments = try a.alloc(Comment, depth * 2 + 1);
    comments[0] = .{ .id = 1, .author = "A", .body = "x" };
    for (1..depth + 1) |d| comments[d] = .{ .id = d + 1, .parent_id = d, .author = "A", .body = "x" };
    for (0..depth) |d| comments[depth + 1 + d] = .{ .id = depth + 2 + d, .parent_id = d + 1, .author = "A", .body = "x" };
    const replies = try a.alloc(*const Comment, comments.len - 1);
    for (replies, comments[1..]) |*reply, *comment| reply.* = comment;
    const threads = [_]Thread{.{ .root = &comments[0], .replies = replies, .resolved = false }};
    const buf = try buildWithComments(a, .{ .files = &.{} }, .unified, &threads, .{ .card_width = 60 });
    var stored: std.AutoHashMapUnmanaged(*const review_card.Rail, void) = .empty;
    defer stored.deinit(a);
    for (buf.rows) |row| if (row == .comment and row.comment.part == .header) {
        var rails = row.comment.rails;
        var columns: usize = 0;
        var previous_column: usize = 60;
        while (rails) |rail| : (rails = rail.next) {
            const entry = try stored.getOrPut(a, rail);
            entry.value_ptr.* = {};
            try testing.expect(rail.column < previous_column);
            previous_column = rail.column;
            columns += 1;
        }
        try testing.expect(columns <= 60);
    };
    const rail_bytes = stored.count() * @sizeOf(review_card.Rail);
    try testing.expect(rail_bytes <= comments.len * 2 * @sizeOf(review_card.Rail));
}

test "Active Path lookup needs only the cursor row and shared card geometry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const comments = [_]Comment{
        .{ .id = 1, .author = "Root", .body = "```\n" ++ "x\n" ** 4096 ++ "```" },
        .{ .id = 2, .parent_id = 1, .author = "Reply", .body = "reply" },
    };
    const threads = try bbr.review.buildThreads(a, &comments);
    const buf = try buildWithComments(a, .{ .files = &.{} }, .unified, threads, .{ .collapsed_rows = 0 });
    const cursor = buf.rows.len - 1;
    const own = buf.rows[cursor].comment.card.?;
    try testing.expect(own.rows.start > 4096);
    // No off-screen row is available to the lookup, including the parent body.
    const visible: Buffer = .{ .rows = buf.rows[cursor .. cursor + 1], .layout = .unified };
    const path = try visible.activePath(a, 0);
    try testing.expectEqual(own, path.card.?);
    try testing.expectEqual(own.root, path.root().?);
    try testing.expect(path.holds(own.parent));
    try testing.expectEqual(@as(usize, 2), path.by_depth.len);
    try testing.expectEqual(own.root, path.by_depth[0].?);
    try testing.expectEqual(own, path.by_depth[1].?);
}

test "ReviewCard metadata construction releases every failed arena" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(backing: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const a = arena.allocator();
            const comments = [_]Comment{
                .{ .id = 1, .author = "Root", .body = "x" },
                .{ .id = 2, .parent_id = 1, .author = "First", .body = "x" },
                .{ .id = 3, .parent_id = 2, .author = "Nested", .body = "x" },
                .{ .id = 4, .parent_id = 1, .author = "Last", .body = "x" },
            };
            const threads = try bbr.review.buildThreads(a, &comments);
            const buf = try buildWithComments(a, .{ .files = &.{} }, .unified, threads, .{ .scratch_allocator = backing });
            const path = try buf.activePath(a, buf.rows.len - 1);
            try testing.expect(path.holds(path.root()));
        }
    }.run, .{});
}

test "submitting Draft parents retain separate readable card trees and Active Path ancestry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "submitting first", .state = .submitting },
        .{ .local_id = 2, .kind = .comment, .body = "first", .parent = .{ .draft = 1 } },
        .{ .local_id = 3, .kind = .comment, .body = "submitting second", .state = .submitting },
        .{ .local_id = 4, .kind = .comment, .body = "second", .parent = .{ .draft = 3 } },
        .{ .local_id = 5, .kind = .comment, .body = "nested", .parent = .{ .draft = 2 } },
    };
    const buf = try buildWithComments(a, .{ .files = &.{} }, .unified, &.{}, .{ .drafts = &drafts });
    var roots: [2]*const review_card.Card = undefined;
    var count: usize = 0;
    var root_bodies: usize = 0;
    for (buf.rows) |row| if (row == .draft) {
        const card = row.draft.card.?;
        try testing.expect(!row.draft.sibling_below);
        try testing.expect(row.draft.rails == null);
        if (card.parent == null and row.draft.part == .body) root_bodies += 1;
        if (row.draft.part == .header) {
            var top = card;
            while (top.parent) |parent| top = parent;
            try testing.expectEqual(top, card.root);
        }
        if (row.draft.part == .header and card.parent == null) {
            roots[count] = card;
            count += 1;
            try testing.expectEqualStrings("draft (submitting)", row.draft.plain_label.?);
            try testing.expectEqual(@as(usize, 0), card.depth);
            const path = try buf.activePath(a, card.rows.start);
            try testing.expectEqual(card, path.by_depth[0].?);
            try testing.expectEqual(card, path.root().?);
        }
    };
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(@as(usize, 2), root_bodies);
    var reply_headers: usize = 0;
    for (buf.rows) |row| if (row == .draft and row.draft.part == .header and row.draft.card.?.parent != null) {
        reply_headers += 1;
    };
    try testing.expectEqual(@as(usize, 3), reply_headers);
    const path = try buf.activePath(a, roots[1].rows.start);
    try testing.expect(!path.holds(roots[0]));
}
const parse = bbr.diff.parse;

const two_file_diff =
    \\diff --git a/a.txt b/a.txt
    \\--- a/a.txt
    \\+++ b/a.txt
    \\@@ -1,2 +1,2 @@
    \\ keep
    \\-old
    \\+new
    \\diff --git a/b.txt b/b.txt
    \\--- a/b.txt
    \\+++ b/b.txt
    \\@@ -5 +5,2 @@
    \\ ctx
    \\+extra
    \\
;

test "build flattens files → hunks → lines in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, two_file_diff);
    const buf = try build(a, diff, .unified);

    try testing.expectEqual(Layout.unified, buf.layout);
    // file A: header + hunk header + 3 lines = 5; file B: header + hunk + 2 = 4.
    try testing.expectEqual(@as(usize, 9), buf.rows.len);
    try testing.expectEqual(buf.rows.len, buf.row_kinds.len);
    try testing.expectEqual(RowKind.file_header, buf.kindAt(0));
    try testing.expectEqual(RowKind.line, buf.kindAt(2));

    try testing.expect(buf.rows[0] == .file_header);
    try testing.expectEqualStrings("a.txt", buf.rows[0].file_header.path);
    try testing.expect(buf.rows[1] == .hunk_header);
    try testing.expect(buf.rows[2] == .line);
    try testing.expectEqual(model.LineKind.context, buf.rows[2].line.line.kind);
    try testing.expectEqual(model.LineKind.removed, buf.rows[3].line.line.kind);
    try testing.expectEqual(model.LineKind.added, buf.rows[4].line.line.kind);

    try testing.expect(buf.rows[5] == .file_header);
    try testing.expectEqualStrings("b.txt", buf.rows[5].file_header.path);
    try testing.expect(buf.rows[6] == .hunk_header);
    try testing.expectEqual(model.LineKind.context, buf.rows[7].line.line.kind);
    try testing.expectEqual(model.LineKind.added, buf.rows[8].line.line.kind);
}

test "a modified line pair carries intra-line emphasis; unrelated lines do not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // First hunk: a genuine edit (one word changes). Second: a wholesale
    // replacement (nothing in common) — those must not be emphasized.
    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,4 +1,4 @@
        \\ ctx
        \\-let value = 1;
        \\+let value = 2;
        \\ tail
        \\-aaaaaaaa
        \\+zzzzzzzz
        \\
    ;
    const diff = try parse(a, raw);
    const buf = try build(a, diff, .unified);

    // Rows: header, hunk, ctx, -edit, +edit, tail, -aaaa, +zzzz.
    const removed_edit = buf.rows[3].line;
    const added_edit = buf.rows[4].line;
    try testing.expectEqual(model.LineKind.removed, removed_edit.line.kind);
    try testing.expect(removed_edit.decoration.runs.len > 1);
    try testing.expect(added_edit.decoration.runs.len > 1);
    // The common prefix "let value = " is not emphasized; only "1"/"2" is.
    try testing.expect(!removed_edit.decoration.runs[0].emphasis);

    // The wholesale replacement shares nothing → treated as unrelated, no emphasis.
    try testing.expectEqual(@as(usize, 1), buf.rows[6].line.decoration.runs.len);
    try testing.expectEqual(@as(usize, 1), buf.rows[7].line.decoration.runs.len);
}

test "bounded intraline work keeps whole-line emphasis" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..501) |i| {
        if (i % 2 == 0) {
            try old.print(a, "o{d}", .{i});
            try new.print(a, "n{d}", .{i});
        } else {
            try old.append(a, '+');
            try new.append(a, '+');
        }
    }
    const lines = [_]model.Line{
        .{ .old_no = 1, .new_no = 0, .kind = .removed, .text = old.items },
        .{ .old_no = 0, .new_no = 1, .kind = .added, .text = new.items },
    };

    const emphasis = try computeEmphasis(a, &lines);
    try testing.expectEqual(@as(usize, 1), emphasis[0].len);
    try testing.expectEqual(@as(usize, 1), emphasis[1].len);
    try testing.expect(emphasis[0][0].emphasis);
    try testing.expect(emphasis[1][0].emphasis);
}

test "Session emphasis survives Buffer rebuilds with the same LineDecoration" {
    var session_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer session_arena.deinit();
    const diff = try parse(session_arena.allocator(), "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-let value = 1;\n+let value = 2;\n");
    const cache = try EmphasisCache.build(session_arena.allocator(), diff);
    var buffer_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer buffer_arena.deinit();
    const baseline = try buildWithComments(buffer_arena.allocator(), diff, .unified, &.{}, .{});
    const expected = try session_arena.allocator().dupe(decoration.Run, baseline.rows[2].line.decoration.runs);
    try testing.expect(expected.len > 1);
    for (0..3) |_| {
        _ = buffer_arena.reset(.free_all);
        const rebuilt = try buildWithComments(buffer_arena.allocator(), diff, .unified, &.{}, .{ .emphasis_cache = &cache });
        const actual = rebuilt.rows[2].line.decoration.runs;
        try testing.expectEqual(expected.len, actual.len);
        for (expected, actual) |old, new| {
            try testing.expectEqualStrings(old.text, new.text);
            try testing.expectEqual(old.emphasis, new.emphasis);
        }
    }
}

test "rows borrow the diff (pointer identity, not copies)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, two_file_diff);
    const buf = try build(a, diff, .unified);

    try testing.expectEqual(&diff.files[0], buf.rows[0].file_header.file);
    try testing.expectEqual(&diff.files[0].hunks[0].lines[0], buf.rows[2].line.line);
}

test "empty diff yields no rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const buf = try build(a, .{ .files = &.{} }, .unified);
    try testing.expectEqual(@as(usize, 0), buf.rows.len);
}

test "side_by_side pairs context, aligns a modification, and fills add/remove" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // ctx, then a modified pair (old/new), then a pure add, then a pure remove.
    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,4 +1,4 @@
        \\ ctx
        \\-let x = 1;
        \\+let x = 2;
        \\+brand new
        \\-goodbye
        \\
    ;
    const diff = try parse(a, raw);
    const buf = try build(a, diff, .side_by_side);
    try expectChangedLinesExactlyOnce(diff, buf);
    try testing.expectEqual(Layout.side_by_side, buf.layout);

    // Rows: file_header, hunk_header, then 4 line_pairs.
    try testing.expect(buf.rows[0] == .file_header);
    try testing.expect(buf.rows[1] == .hunk_header);

    // Context: both sides show the same line.
    const ctx = buf.rows[2].line_pair;
    try testing.expect(ctx.left != null and ctx.right != null);
    try testing.expectEqual(ctx.left.?.line, ctx.right.?.line);

    // Modification: left removed, right added, aligned on one row, both emphasized.
    const mod = buf.rows[3].line_pair;
    try testing.expectEqual(model.LineKind.removed, mod.left.?.line.kind);
    try testing.expectEqual(model.LineKind.added, mod.right.?.line.kind);
    try testing.expect(mod.left.?.decoration.runs.len > 1);

    // Pure add: right only.
    const add = buf.rows[4].line_pair;
    try testing.expect(add.left == null);
    try testing.expectEqual(model.LineKind.added, add.right.?.line.kind);

    // Pure remove: left only.
    const rem = buf.rows[5].line_pair;
    try testing.expectEqual(model.LineKind.removed, rem.left.?.line.kind);
    try testing.expect(rem.right == null);

    try testing.expectEqual(@as(usize, 6), buf.rows.len);
}

test "side_by_side leaves an insertion before later related Lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,3 @@
        \\-const host = config.host;
        \\-const port = config.port;
        \\+logger.info("starting");
        \\+const host = settings.host;
        \\+const port = settings.port;
        \\
    ;
    const diff = try parse(a, raw);
    const buf = try build(a, diff, .side_by_side);
    try expectChangedLinesExactlyOnce(diff, buf);

    const insertion = buf.rows[2].line_pair;
    try testing.expect(insertion.left == null);
    try testing.expectEqualStrings("logger.info(\"starting\");", insertion.right.?.line.text);
    try testing.expectEqualStrings("const host = config.host;", buf.rows[3].line_pair.left.?.line.text);
    try testing.expectEqualStrings("const host = settings.host;", buf.rows[3].line_pair.right.?.line.text);
    try testing.expectEqualStrings("const port = config.port;", buf.rows[4].line_pair.left.?.line.text);
    try testing.expectEqualStrings("const port = settings.port;", buf.rows[4].line_pair.right.?.line.text);
}

test "side_by_side leaves a deletion between related Lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,3 +1,2 @@
        \\-client.open(source);
        \\-client.retry(source);
        \\-client.close(source);
        \\+client.open(target);
        \\+client.close(target);
        \\
    ;
    const diff = try parse(a, raw);
    const buf = try build(a, diff, .side_by_side);
    try expectChangedLinesExactlyOnce(diff, buf);

    try testing.expectEqualStrings("client.open(target);", buf.rows[2].line_pair.right.?.line.text);
    try testing.expectEqualStrings("client.retry(source);", buf.rows[3].line_pair.left.?.line.text);
    try testing.expect(buf.rows[3].line_pair.right == null);
    try testing.expectEqualStrings("client.close(source);", buf.rows[4].line_pair.left.?.line.text);
    try testing.expectEqualStrings("client.close(target);", buf.rows[4].line_pair.right.?.line.text);
}

test "side_by_side leaves unrelated Lines unmatched and without IntraLineSegments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,2 @@
        \\-import legacy
        \\-legacy.boot()
        \\+const service = createService()
        \\+return service.run()
        \\
    ;
    const diff = try parse(a, raw);
    const buf = try build(a, diff, .side_by_side);
    try expectChangedLinesExactlyOnce(diff, buf);

    try testing.expectEqual(@as(usize, 6), buf.rows.len);
    try testing.expectEqualStrings("import legacy", buf.rows[2].line_pair.left.?.line.text);
    try testing.expect(buf.rows[2].line_pair.right == null);
    try testing.expectEqualStrings("legacy.boot()", buf.rows[3].line_pair.left.?.line.text);
    try testing.expect(buf.rows[4].line_pair.left == null);
    try testing.expectEqualStrings("const service = createService()", buf.rows[4].line_pair.right.?.line.text);
    for (buf.rows[2..]) |row| {
        const line = row.line_pair.left orelse row.line_pair.right.?;
        try testing.expectEqual(@as(usize, 1), line.decoration.runs.len);
    }
}

test "side_by_side matches the earliest repeated Line and rebuilds stably" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,3 +1,2 @@
        \\-same
        \\-
        \\-same
        \\+same
        \\+
        \\
    ;
    const diff = try parse(a, raw);
    const first = try build(a, diff, .side_by_side);
    const second = try build(a, diff, .side_by_side);
    try expectChangedLinesExactlyOnce(diff, first);

    try testing.expectEqual(&diff.files[0].hunks[0].lines[0], first.rows[2].line_pair.left.?.line);
    try testing.expectEqual(&diff.files[0].hunks[0].lines[3], first.rows[2].line_pair.right.?.line);
    for (first.rows[2..], second.rows[2..]) |first_row, second_row| {
        try testing.expectEqual(if (first_row.line_pair.left) |line| line.line else null, if (second_row.line_pair.left) |line| line.line else null);
        try testing.expectEqual(if (first_row.line_pair.right) |line| line.line else null, if (second_row.line_pair.right) |line| line.line else null);
    }
}

test "side_by_side pairs identical Lines while Unified keeps Diff order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,2 @@
        \\-same
        \\-same
        \\+same
        \\+same
        \\
    ;
    const diff = try parse(a, raw);
    const side_by_side = try build(a, diff, .side_by_side);
    const unified = try build(a, diff, .unified);
    try expectChangedLinesExactlyOnce(diff, side_by_side);

    const lines = diff.files[0].hunks[0].lines;
    try testing.expectEqual(&lines[0], side_by_side.rows[2].line_pair.left.?.line);
    try testing.expectEqual(&lines[2], side_by_side.rows[2].line_pair.right.?.line);
    try testing.expectEqual(&lines[1], side_by_side.rows[3].line_pair.left.?.line);
    try testing.expectEqual(&lines[3], side_by_side.rows[3].line_pair.right.?.line);
    for (lines, unified.rows[2..]) |*line, row| try testing.expectEqual(line, row.line.line);
}

test "side_by_side indexed fallback leaves unrelated pairs without IntraLineSegments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const line_count = 260;
    var raw: std.ArrayList(u8) = .empty;
    try raw.print(a, "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1,{d} +1,{d} @@\n", .{ line_count, line_count });
    for (0..line_count) |i| try raw.print(a, "-line_{d}\n", .{i});
    for (0..line_count) |i| try raw.print(a, "+line_{d}\n", .{(i + 1) % line_count});

    const diff = try parse(a, raw.items);
    const buffer = try build(a, diff, .side_by_side);
    try expectChangedLinesExactlyOnce(diff, buffer);
    try testing.expectEqual(@as(usize, line_count + 2), buffer.rows.len);
    try testing.expectEqualStrings("line_0", buffer.rows[2].line_pair.left.?.line.text);
    try testing.expectEqualStrings("line_1", buffer.rows[2].line_pair.right.?.line.text);
    try testing.expect(!buffer.rows[2].line_pair.left.?.decoration.runs[0].emphasis);
    try testing.expect(!buffer.rows[2].line_pair.right.?.decoration.runs[0].emphasis);
}

fn changeBlockDiff(a: std.mem.Allocator) !model.Diff {
    var raw: std.ArrayList(u8) = .empty;
    try raw.appendSlice(a,
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,14 +1,11 @@
        \\ keep
        \\-const host = config.host;
        \\-const port = config.port;
        \\+const host = settings.host;
        \\+const port = settings.port;
        \\ keep2
        \\-import legacy
        \\-legacy.boot()
        \\+const service = createService()
        \\+return service.run()
        \\ keep3
        \\-client.open(source);
        \\-client.retry(source);
        \\-client.close(source);
        \\+client.open(target);
        \\+client.close(target);
        \\ keep4
        \\-dropped one
        \\-dropped two
        \\ keep5
        \\
    );
    const line_count = 260;
    try raw.print(a, "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,{d} +1,{d} @@\n", .{ line_count, line_count });
    for (0..line_count) |i| try raw.print(a, "-line_{d}\n", .{i});
    for (0..line_count) |i| if (i % 2 == 0) try raw.print(a, "+line_{d}x\n", .{i}) else try raw.print(a, "+other {d}\n", .{i});
    return parse(a, raw.items);
}

fn expectSameRows(expected: Buffer, actual: Buffer) !void {
    try testing.expectEqual(expected.rows.len, actual.rows.len);
    for (expected.rows, actual.rows) |want, got| {
        try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .line_pair => |pair| for ([_]?LineRow{ pair.left, pair.right }, [_]?LineRow{ got.line_pair.left, got.line_pair.right }) |want_side, got_side| {
                try testing.expectEqual(want_side == null, got_side == null);
                const want_line = want_side orelse continue;
                const got_line = got_side.?;
                try testing.expectEqual(want_line.line, got_line.line);
                try testing.expectEqual(want_line.display_version, got_line.display_version);
                try testing.expectEqualDeep(want_line.decoration.runs, got_line.decoration.runs);
            },
            .comment => |card| {
                try testing.expectEqual(card.owner, got.comment.owner);
                try testing.expectEqual(card.part, got.comment.part);
            },
            else => {},
        }
    }
}

test "side_by_side rows with stored change block plans equal rows that plan each block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try changeBlockDiff(a);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "why?", .anchor = .{ .path = "a.txt", .to = 3 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const plans = try SideBySidePlans.build(testing.allocator, diff, null);
    defer plans.destroy();
    try testing.expect(plans.complete);

    const blobs = try a.alloc(model.FileBlob, diff.files.len);
    for (diff.files, blobs) |file, *blob| {
        var old: std.ArrayList(u8) = .empty;
        var new: std.ArrayList(u8) = .empty;
        for (file.hunks[0].lines) |line| {
            if (line.old_no != 0) try old.print(a, "{s}\n", .{line.text});
            if (line.new_no != 0) try new.print(a, "{s}\n", .{line.text});
        }
        blob.* = .{ .old = old.items, .new = new.items };
    }

    for ([_]bool{ false, true }) |whole_file| for ([_]bool{ false, true }) |fold_context| for ([_]?usize{ null, 0, 1 }) |only_file| for ([_]SelectedVersion{ .new, .old }) |selected_version| for ([_][]const model.FileBlob{ &.{}, blobs }) |file_blobs| {
        const options: BuildOptions = .{ .whole_file = whole_file, .fold_context = fold_context, .only_file = only_file, .selected_version = selected_version, .blobs = file_blobs };
        const planned = try buildWithComments(a, diff, .side_by_side, threads, options);
        var with_plans = options;
        with_plans.side_by_side_plans = plans;
        try expectSameRows(planned, try buildWithComments(a, diff, .side_by_side, threads, with_plans));
    };
    const indexed = (try buildWithComments(a, diff, .side_by_side, threads, .{ .side_by_side_plans = plans })).rows;
    var emphasized: usize = 0;
    for (indexed) |row| if (row == .line_pair) if (row.line_pair.right) |right| {
        for (right.decoration.runs) |run| emphasized += @intFromBool(run.emphasis);
    };
    try testing.expect(emphasized > 0);
}

test "side_by_side plans of one File leave the other Files to plan their own blocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try changeBlockDiff(a);
    const plans = try SideBySidePlans.build(testing.allocator, diff, 0);
    defer plans.destroy();
    try testing.expect(!plans.complete);

    const planned = try buildWithComments(a, diff, .side_by_side, &.{}, .{});
    const stored = try buildWithComments(a, diff, .side_by_side, &.{}, .{ .side_by_side_plans = plans });
    try expectSameRows(planned, stored);
}

test "side_by_side weaves an inline thread once, under its anchored pair" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    // anchor_diff new-side line 2 is "+new"; comment anchors there.
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "why?", .anchor = .{ .path = "a.txt", .to = 2 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .side_by_side, threads, .{});

    // Exactly one comment row (not double-woven across the two panes).
    try testing.expectEqual(@as(usize, 1), countKind(buf, .comment));
}

test "side_by_side keeps old-side and new-side Comments and Drafts on their Lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -1,2 +1,2 @@
        \\-old comment
        \\-old draft
        \\+new comment
        \\+new draft
        \\
    ;
    const diff = try parse(a, raw);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "old", .anchor = .{ .path = "a.txt", .from = 1 } },
        .{ .id = 2, .author = "Bo", .body = "new", .anchor = .{ .path = "a.txt", .to = 1 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "old", .anchor = .{ .path = "a.txt", .from = 2, .commit = "base" } },
        .{ .local_id = 2, .kind = .comment, .body = "new", .anchor = .{ .path = "a.txt", .to = 2, .commit = "source" } },
    };
    const buf = try buildWithComments(a, diff, .side_by_side, threads, .{ .drafts = &drafts });

    var latest_pair: ?LinePair = null;
    for (buf.rows) |row| switch (row) {
        .line_pair => |pair| latest_pair = pair,
        .comment => |card| if (card.part == .header) {
            const expected: []const u8 = if (card.commentItem().id == 1) "old comment" else "new comment";
            const line = if (card.commentItem().id == 1) latest_pair.?.left.? else latest_pair.?.right.?;
            try testing.expectEqualStrings(expected, line.line.text);
        },
        .draft => |card| if (card.part == .header) {
            const expected: []const u8 = if (card.draftItem().local_id == 1) "old draft" else "new draft";
            const line = if (card.draftItem().local_id == 1) latest_pair.?.left.? else latest_pair.?.right.?;
            try testing.expectEqualStrings(expected, line.line.text);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), countKind(buf, .comment));
    try testing.expectEqual(@as(usize, 2), countKind(buf, .draft));
}

fn expectStatusPlaceholdersOfEachFile(buf: Buffer, diff: model.Diff) !void {
    for (diff.files, 0..) |*file, file_index| {
        const placeholders = buf.statusPlaceholders(file_index);
        var found: usize = 0;
        for (buf.rows, 0..) |row, index| if (row == .status_placeholder and row.status_placeholder.file == file) {
            try testing.expect(found < placeholders.len);
            try testing.expectEqual(&buf.rows[index], &placeholders[found]);
            found += 1;
        };
        try testing.expectEqual(placeholders.len, found);
    }
}

test "unavailable File sides project non-source Status Placeholders in every Layout and Scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    const content_statuses = [_]model.FileContent{
        .{
            .old = .{ .unavailable = .{ .reason = .{ .acquisition_failed = error.NotFound } } },
            .new = .{ .text = 12 },
        },
    };

    for ([_]Layout{ .unified, .side_by_side }) |layout| {
        for ([_]bool{ false, true }) |whole_file| {
            const projected = try buildWithComments(a, diff, layout, &.{}, .{
                .whole_file = whole_file,
                .fold_context = !whole_file,
                .content_statuses = &content_statuses,
            });
            try testing.expectEqual(@as(usize, 1), countKind(projected, .status_placeholder));
            try expectStatusPlaceholdersOfEachFile(projected, diff);
            for (projected.rows) |row| if (row == .status_placeholder) {
                if (layout == .unified and whole_file) {
                    try testing.expect(row.status_placeholder.old == null);
                    try testing.expectEqual(std.meta.Tag(VersionContentState).loading, std.meta.activeTag(row.status_placeholder.new.?));
                } else if (layout == .side_by_side and whole_file) {
                    try testing.expectEqual(std.meta.Tag(VersionContentState).unavailable, std.meta.activeTag(row.status_placeholder.old.?));
                    try testing.expectEqual(std.meta.Tag(VersionContentState).loading, std.meta.activeTag(row.status_placeholder.new.?));
                } else {
                    try testing.expect(row.status_placeholder.old != null);
                    try testing.expect(row.status_placeholder.new == null);
                }
            };
            if (!whole_file) try testing.expect(countKind(projected, if (layout == .unified) .line else .line_pair) > 0);
        }
    }
}

test "Status Placeholders do not hide Review-level or File-level Comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "review", .scope = .review },
        .{ .id = 2, .author = "Bo", .body = "file", .scope = .{ .file = .{ .path = "a.txt", .source_commit = "abc" } } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const content_statuses = [_]model.FileContent{.{
        .old = .{ .unavailable = .{ .reason = .{ .acquisition_failed = error.NotFound } } },
        .new = .{ .text = 12 },
    }};
    const projected = try buildWithComments(a, diff, .unified, threads, .{ .content_statuses = &content_statuses });

    try testing.expectEqual(@as(usize, 1), countKind(projected, .status_placeholder));
    try testing.expectEqual(@as(usize, 2), countKind(projected, .comment));
}

test "binary Files project independent sides in every Layout and Scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\diff --git a/modified.bin b/modified.bin
        \\GIT binary patch
        \\literal 4
        \\payload
        \\
        \\literal 3
        \\payload
        \\diff --git a/added.bin b/added.bin
        \\new file mode 100644
        \\Binary files /dev/null and b/added.bin differ
        \\diff --git a/removed.bin b/removed.bin
        \\deleted file mode 100644
        \\Binary files a/removed.bin and /dev/null differ
        \\diff --git a/old.bin b/new.bin
        \\rename from old.bin
        \\rename to new.bin
        \\Binary files a/old.bin and b/new.bin differ
    ;
    const diff = try parse(a, raw);
    const content_statuses = [_]model.FileContent{
        diff.files[0].content,
        diff.files[1].content,
        diff.files[2].content,
        diff.files[3].content,
    };
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "review", .scope = .review },
        .{ .id = 2, .author = "Bo", .body = "file", .scope = .{ .file = .{ .path = "modified.bin", .source_commit = "abc" } } },
    };
    const threads = try bbr.review.thread.build(a, &comments);

    for ([_]Layout{ .unified, .side_by_side }) |layout| {
        for ([_]bool{ false, true }) |whole_file| {
            const projected = try buildWithComments(a, diff, layout, threads, .{
                .whole_file = whole_file,
                .fold_context = !whole_file,
                .content_statuses = &content_statuses,
            });
            const expected: usize = if (layout == .unified and whole_file) 4 else if (layout == .unified) 6 else 4;
            try testing.expectEqual(expected, countKind(projected, .status_placeholder));
            try expectStatusPlaceholdersOfEachFile(projected, diff);
            try testing.expectEqual(@as(usize, 2), countKind(projected, .comment));
            const isolated = try buildWithComments(a, diff, layout, threads, .{
                .whole_file = whole_file,
                .fold_context = !whole_file,
                .content_statuses = &content_statuses,
                .only_file = 2,
            });
            try testing.expect(countKind(isolated, .status_placeholder) > 0);
            try expectStatusPlaceholdersOfEachFile(isolated, diff);
            try testing.expectEqual(@as(usize, 0), countKind(projected, .line));
            try testing.expectEqual(@as(usize, 0), countKind(projected, .line_pair));
            for (projected.rows) |row| if (row == .status_placeholder) {
                const placeholder = row.status_placeholder;
                if (layout == .unified and whole_file) {
                    try testing.expect(placeholder.old == null);
                    if (placeholder.file.status == .removed) {
                        try testing.expectEqual(std.meta.Tag(VersionContentState).absent, std.meta.activeTag(placeholder.new.?));
                    } else {
                        try testing.expectEqual(std.meta.Tag(VersionContentState).binary, std.meta.activeTag(placeholder.new.?));
                    }
                    continue;
                }
                switch (placeholder.file.status) {
                    .modified => {
                        if (placeholder.old) |old| try testing.expectEqual(@as(?usize, 3), old.binary);
                        if (placeholder.new) |new| try testing.expectEqual(@as(?usize, 4), new.binary);
                    },
                    .added => {
                        if (whole_file) try testing.expectEqual(std.meta.Tag(VersionContentState).absent, std.meta.activeTag(placeholder.old.?)) else try testing.expect(placeholder.old == null);
                        try testing.expectEqual(@as(?usize, null), placeholder.new.?.binary);
                    },
                    .removed => {
                        try testing.expectEqual(@as(?usize, null), placeholder.old.?.binary);
                        if (whole_file) try testing.expectEqual(std.meta.Tag(VersionContentState).absent, std.meta.activeTag(placeholder.new.?)) else try testing.expect(placeholder.new == null);
                    },
                    .renamed => {
                        if (placeholder.old) |old| try testing.expectEqual(@as(?usize, null), old.binary);
                        if (placeholder.new) |new| try testing.expectEqual(@as(?usize, null), new.binary);
                    },
                }
            };
        }
    }
}

// --- Comment weaving --------------------------------------------------------

/// A one-file diff whose new-side lines are 1 (keep), 1→gone, 2 (new).
const anchor_diff =
    \\diff --git a/a.txt b/a.txt
    \\--- a/a.txt
    \\+++ b/a.txt
    \\@@ -1,2 +1,2 @@
    \\ keep
    \\-old
    \\+new
    \\
;

fn countKind(buf: Buffer, kind: RowKind) usize {
    var n: usize = 0;
    for (buf.rows) |r| {
        if (r != kind) continue;
        switch (r) {
            .comment => |card| if (card.part == .header) {
                n += 1;
            },
            .draft => |card| if (card.part == .header) {
                n += 1;
            },
            else => n += 1,
        }
    }
    return n;
}

fn expectChangedLinesExactlyOnce(diff: model.Diff, buf: Buffer) !void {
    for (diff.files) |file| for (file.hunks) |hunk| for (hunk.lines) |*line| {
        if (line.kind == .context) continue;
        var count: usize = 0;
        for (buf.rows) |row| if (row == .line_pair) {
            if (row.line_pair.left) |left| count += @intFromBool(left.line == line);
            if (row.line_pair.right) |right| count += @intFromBool(right.line == line);
        };
        try testing.expectEqual(@as(usize, 1), count);
    };
}

// A hunk with a long unchanged middle: change, 10 context lines, change.
const long_context_diff =
    \\diff --git a/a.txt b/a.txt
    \\--- a/a.txt
    \\+++ b/a.txt
    \\@@ -1,12 +1,12 @@
    \\-a
    \\+A
    \\ c1
    \\ c2
    \\ c3
    \\ c4
    \\ c5
    \\ c6
    \\ c7
    \\ c8
    \\ c9
    \\ c10
    \\-b
    \\+B
    \\
;

test "a Buffer build without ReviewCards builds its rows in the result storage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, long_context_diff);
    for ([_]Layout{ .unified, .side_by_side }) |layout| for ([_]bool{ false, true }) |fold_context| {
        const buf = try buildWithComments(a, diff, layout, &.{}, .{ .scratch_allocator = testing.failing_allocator, .fold_context = fold_context });
        try testing.expect(buf.rows.len > 0);
    };
}

test "rowCapacity holds every row of a Buffer build" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, long_context_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Root", .body = "First paragraph with **marked** text.\n\nSecond paragraph wraps across the narrow card width.", .anchor = .{ .path = "a.txt", .to = 1 } },
        .{ .id = 2, .parent_id = 1, .author = "Reply", .body = "Reply\n\n```zig\nconst x = 1;\n```" },
        .{ .id = 3, .author = "Resolved", .body = "Resolved body", .resolved = true, .anchor = .{ .path = "a.txt", .to = 12 } },
        .{ .id = 4, .parent_id = 3, .author = "Reply", .body = "Resolved reply" },
        .{ .id = 5, .author = "Old", .body = "Outdated body", .state = .outdated, .anchor = .{ .path = "a.txt", .to = 100 } },
        .{ .id = 6, .author = "Review", .body = "Review body" },
        .{ .id = 7, .author = "Old side", .body = "Old side body", .anchor = .{ .path = "a.txt", .from = 1 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "First Draft paragraph.\n\nSecond Draft paragraph with enough text to wrap.\n\nThird paragraph.", .anchor = .{ .path = "a.txt", .to = 1 } },
        .{ .local_id = 2, .kind = .comment, .body = "Draft Reply", .parent = .{ .comment = 2 } },
        .{ .local_id = 3, .kind = .comment, .body = "Nested Reply", .parent = .{ .draft = 2 } },
        .{ .local_id = 4, .kind = .comment, .body = "Pending Review Draft" },
    };
    const blobs = [_]model.FileBlob{.{ .old = "a\nc1\nc2\nc3\nc4\nc5\nc6\nc7\nc8\nc9\nc10\nb\n", .new = "A\nc1\nc2\nc3\nc4\nc5\nc6\nc7\nc8\nc9\nc10\nB\n" }};
    const statuses = [_]model.FileContent{.{ .old = .{ .unavailable = .{ .reason = .{ .acquisition_failed = error.NotFound } } }, .new = .{ .binary = 48 } }};
    var keys: std.ArrayList(DisclosureKey) = .empty;
    defer keys.deinit(a);
    try keys.appendSlice(a, &.{ .outdated_review, .{ .outdated_file = &diff.files[0] }, .{ .opposite_version = &diff.files[0] }, .{ .resolved_thread = 3 } });
    for (threads) |thread| {
        try keys.append(a, .{ .review_card = .{ .comment = thread.root.id } });
        for (thread.replies) |reply| try keys.append(a, .{ .review_card = .{ .comment = reply.id } });
    }
    for (drafts) |draft| try keys.append(a, .{ .review_card = .{ .draft = draft.local_id } });
    const folded = try buildWithComments(a, diff, .unified, &.{}, .{ .fold_context = true });
    for (folded.rows) |row| if (row == .disclosure and row.disclosure.kind == .fold) try keys.append(a, row.disclosure.key);

    const Mode = enum { collapsed, expanded, semantic, whole_new, whole_old, isolated, statuses, whole_statuses };
    for ([_]Layout{ .unified, .side_by_side }) |layout| for ([_]usize{ 24, 80 }) |width| for (std.meta.tags(Mode)) |mode| {
        const opts: BuildOptions = .{
            .scratch_allocator = testing.allocator,
            .drafts = &drafts,
            .card_width = width,
            .collapsed_rows = if (mode == .semantic) 0 else 3,
            .fold_context = mode != .semantic,
            .expanded_disclosures = if (mode == .collapsed or mode == .statuses) &.{} else keys.items,
            .whole_file = mode == .whole_new or mode == .whole_old or mode == .whole_statuses,
            .selected_version = if (mode == .whole_old) .old else .new,
            .only_file = if (mode == .isolated) 0 else null,
            .blobs = if (mode == .whole_statuses) &.{} else &blobs,
            .content_statuses = if (mode == .statuses or mode == .whole_statuses) &statuses else &.{},
        };
        const buf = try buildWithComments(a, diff, layout, threads, opts);
        try testing.expect(buf.rows.len <= rowCapacity(diff, layout, threads, opts));
    };
}

test "the changes scope folds a long context run, keeping a margin each side" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, long_context_diff);

    // Whole-file scope (the default): no folding.
    const whole = try build(a, diff, .unified);
    try testing.expectEqual(@as(usize, 0), countKind(whole, .disclosure));

    // Changes scope: the 10-line context run keeps 3 lines each side and folds
    // the remaining 4 into a single fold row.
    const folded = try buildWithComments(a, diff, .unified, &.{}, .{ .fold_context = true });
    try testing.expectEqual(@as(usize, 1), countKind(folded, .disclosure));
    var fold_id: *const model.Line = undefined;
    for (folded.rows) |r| {
        if (r == .disclosure and r.disclosure.kind == .fold) {
            try testing.expectEqual(@as(usize, 4), r.disclosure.count);
            fold_id = r.disclosure.key.fold;
        }
    }

    // Expanding that fold (by id) reveals all lines, with no fold row left.
    const expanded = try buildWithComments(a, diff, .unified, &.{}, .{
        .fold_context = true,
        .expanded_disclosures = &.{.{ .fold = fold_id }},
    });
    try testing.expectEqual(@as(usize, 1), countKind(expanded, .disclosure));
    // The persistent disclosure remains and the four hidden lines appear below it.
    try testing.expectEqual(folded.rows.len + 4, expanded.rows.len);
}

test "a short context run is never folded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // anchor_diff has only one context line — nothing to fold.
    const diff = try parse(a, anchor_diff);
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .fold_context = true });
    try testing.expectEqual(@as(usize, 0), countKind(buf, .disclosure));
}

test "folds apply in the side-by-side layout too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, long_context_diff);
    const buf = try buildWithComments(a, diff, .side_by_side, &.{}, .{ .fold_context = true });
    try testing.expectEqual(@as(usize, 1), countKind(buf, .disclosure));
}

test "an inline thread is woven right under its anchored line, replies indented" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    // Anchor to new line 2 (the "+new" line).
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "why?", .anchor = .{ .path = "a.txt", .to = 2 } },
        .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "because" },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .unified, threads, .{});

    // Each ReviewCard has a top border, its projected body, and a bottom
    // border. The Reply header directly follows the parent's bottom border.
    try testing.expectEqual(@as(usize, 11), buf.rows.len);
    try testing.expect(buf.rows[4] == .line);
    try testing.expectEqual(@as(?u32, 2), buf.rows[4].line.line.newNo());
    try testing.expect(buf.rows[5] == .comment);
    try testing.expect(!buf.rows[5].comment.isReply());
    try testing.expectEqual(@as(review.CommentId, 1), buf.rows[5].comment.commentItem().id);
    try testing.expectEqual(review_card.Part.bottom, buf.rows[7].comment.part);
    try testing.expectEqual(review_card.Part.header, buf.rows[8].comment.part);
    try testing.expect(buf.rows[8].comment.isReply());
    try testing.expectEqualStrings("Bo", buf.rows[8].comment.text());
}

test "Deleted Comment tombstone retains its real Thread and neutral role" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "", .deleted = true, .scope = .{ .@"inline" = .{ .path = "a.txt", .to = 2 } } },
        .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "survives" },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .unified, threads, .{});

    try testing.expectEqualStrings("Ada (deleted)", buf.rows[5].comment.text());
    try testing.expectEqual(review_card.CardRole.deleted_comment, buf.rows[5].comment.role);
    try testing.expectEqual(@as(review.CommentId, 1), buf.rows[5].comment.commentItem().id);
    const reply = for (buf.rows) |row| {
        if (row == .comment and row.comment.commentItem().id == 2 and row.comment.part == .header) break row.comment;
    } else unreachable;
    try testing.expectEqual(review_card.CardRole.comment_reply, reply.role);
    try testing.expectEqual(@as(?review.CommentId, 1), reply.commentItem().parent_id);
}

test "PR-level comments get a section at the top" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "overall LGTM" }, // no anchor
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .unified, threads, .{});

    try testing.expect(buf.rows[0] == .section);
    try testing.expectEqual(SectionKind.pr_comments, buf.rows[0].section.kind);
    try testing.expectEqual(@as(usize, 1), buf.rows[0].section.count);
    try testing.expect(buf.rows[1] == .comment);
}

test "resolved threads hide behind the toggle, whole thread revealed when on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "nit", .resolved = true, .anchor = .{ .path = "a.txt", .to = 2 } },
        .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "fixed" },
    };
    const threads = try bbr.review.thread.build(a, &comments);

    // Hidden by default: no comment rows.
    const hidden = try buildWithComments(a, diff, .unified, threads, .{});
    try testing.expectEqual(@as(usize, 0), countKind(hidden, .comment));

    // Revealed: the whole thread (root + reply) appears.
    const shown = try buildWithComments(a, diff, .unified, threads, .{ .expanded_disclosures = &.{.{ .resolved_thread = 1 }} });
    try testing.expectEqual(@as(usize, 2), countKind(shown, .comment));
}

test "M23 ancestry resolved Thread header replaces its disclosure while independently expanded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 41, .author = "Ada", .body = "first", .resolved = true, .anchor = .{ .path = "a.txt", .to = 2 } },
        .{ .id = 42, .author = "Lin", .body = "second", .resolved = true, .anchor = .{ .path = "a.txt", .to = 2 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);

    const collapsed = try buildWithComments(a, diff, .unified, threads, .{});
    try testing.expectEqual(@as(usize, 2), countKind(collapsed, .disclosure));
    try testing.expectEqual(@as(usize, 0), countKind(collapsed, .comment));

    const expanded = try buildWithComments(a, diff, .unified, threads, .{
        .expanded_disclosures = &.{.{ .resolved_thread = 41 }},
    });
    try testing.expectEqual(@as(usize, 1), countKind(expanded, .disclosure));
    try testing.expectEqual(@as(usize, 1), countKind(expanded, .comment));
    for (expanded.rows, 0..) |row, index| if (row == .comment and row.comment.part == .header) {
        try testing.expectEqualDeep(DisclosureKey{ .resolved_thread = 41 }, disclosureKey(row).?);
        try testing.expect(expanded.rows[index - 1] != .disclosure);
    };
}

test "outdated threads remain represented by a per-File disclosure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        // Outdated AND resolved — still shown (outdated wins).
        .{ .id = 1, .author = "Ada", .body = "stale note", .resolved = true, .state = .outdated, .anchor = .{ .path = "a.txt", .from = 99 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);

    const buf = try buildWithComments(a, diff, .unified, threads, .{});
    try testing.expectEqual(@as(usize, 1), countKind(buf, .disclosure));
    var found = false;
    for (buf.rows) |r| {
        if (r == .disclosure and r.disclosure.kind == .outdated) {
            found = true;
            try testing.expectEqual(@as(usize, 1), r.disclosure.count);
            try testing.expectEqualStrings("a.txt", r.disclosure.path);
        }
    }
    try testing.expect(found);
    try testing.expectEqual(@as(usize, 0), countKind(buf, .comment));
}

test "an outdated thread remains under a deleted File's old path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, "diff --git a/gone.txt b/gone.txt\ndeleted file mode 100644\n" ++
        "--- a/gone.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\n");
    const comments = [_]Comment{.{
        .id = 1,
        .author = "Ada",
        .body = "keep this history",
        .state = .outdated,
        .anchor = .{ .path = "gone.txt", .from = 1 },
    }};
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .unified, threads, .{ .expanded_disclosures = &.{.{ .outdated_file = &diff.files[0] }} });

    try testing.expectEqual(@as(usize, 1), countKind(buf, .comment));
    var found = false;
    for (buf.rows) |row| if (row == .disclosure and row.disclosure.kind == .outdated) {
        found = true;
        try testing.expectEqualStrings("gone.txt", row.disclosure.path);
    };
    try testing.expect(found);
}

test "an anchored draft is woven under its line; a PR-level draft gets a pending section" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "overall: needs tests" }, // no anchor
        .{ .local_id = 2, .kind = .comment, .body = "why new?", .anchor = .{ .path = "a.txt", .to = 2, .commit = "c0" } },
    };
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .drafts = &drafts });

    // A pending section at the very top, then the PR-level draft row.
    try testing.expect(buf.rows[0] == .section);
    try testing.expectEqual(SectionKind.pending, buf.rows[0].section.kind);
    try testing.expectEqual(@as(usize, 1), buf.rows[0].section.count);
    try testing.expect(buf.rows[1] == .draft);
    try testing.expectEqual(@as(u64, 1), buf.rows[1].draft.draftItem().local_id);

    // Exactly two draft rows total (one pending, one inline), and the inline one
    // sits right after the "+new" line (new_no == 2).
    try testing.expectEqual(@as(usize, 2), countKind(buf, .draft));
    for (buf.rows, 0..) |r, i| {
        if (r == .draft and r.draft.draftItem().local_id == 2 and r.draft.part == .header) {
            try testing.expect(buf.rows[i - 1] == .line);
            try testing.expectEqual(@as(?u32, 2), buf.rows[i - 1].line.line.newNo());
        }
    }
}

test "a Reply Draft whose Comment parent is absent retains a labelled subtree" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const drafts = [_]Draft{
        // The unavailable parent does not supply a CommentScope.
        .{ .local_id = 1, .kind = .comment, .body = "re", .parent = .{ .comment = 5 } },
    };
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .drafts = &drafts });
    try testing.expectEqual(@as(usize, 1), countKind(buf, .draft));
    for (buf.rows) |row| if (row == .draft and row.draft.part == .header) {
        try testing.expect(std.mem.indexOf(u8, row.draft.text(), "parent unavailable") != null);
        try testing.expectEqualDeep(@as(?Parent, .{ .comment = 5 }), row.draft.draftItem().parent);
    };
}

test "M23 ancestry completes mixed parent subtrees before published siblings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    var comments = [_]Comment{
        .{ .id = 1, .author = "Root", .body = "Root", .anchor = .{ .path = "a.txt", .to = 2 } },
        .{ .id = 2, .parent_id = 1, .author = "A", .body = "A" },
        .{ .id = 3, .parent_id = 1, .author = "B", .body = "B" },
        .{ .id = 4, .parent_id = 2, .author = "C", .body = "C" },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "F", .parent = .{ .comment = 4 } },
        .{ .local_id = 2, .kind = .comment, .body = "D", .parent = .{ .comment = 2 } },
        .{ .local_id = 3, .kind = .comment, .body = "E", .parent = .{ .comment = 1 } },
        .{ .local_id = 4, .kind = .comment, .body = "H", .parent = .{ .draft = 3 } },
    };
    const expected = [_]review_card.Owner{
        .{ .comment = 1 }, .{ .comment = 2 }, .{ .comment = 4 }, .{ .draft = 1 },
        .{ .draft = 2 },   .{ .comment = 3 }, .{ .draft = 3 },   .{ .draft = 4 },
    };
    const depths = [_]usize{ 0, 1, 2, 3, 2, 1, 1, 2 };
    const parent_indices = [_]?usize{ null, 0, 1, 2, 1, 0, 0, 6 };
    for ([_]Layout{ .unified, .side_by_side }) |layout| for (0..3) |disclosure| {
        comments[0].resolved = disclosure == 1;
        threads[0].resolved = disclosure == 1;
        comments[0].state = if (disclosure == 2) .outdated else .current;
        const keys = [_]DisclosureKey{ .{ .resolved_thread = 1 }, .{ .outdated_file = &diff.files[0] } };
        if (disclosure > 0) {
            const hidden = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts });
            try testing.expectEqual(@as(usize, 0), countKind(hidden, .comment));
            try testing.expectEqual(@as(usize, 0), countKind(hidden, .draft));
        }
        const buf = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .expanded_disclosures = &keys });
        var index: usize = 0;
        var geometry: [expected.len]*const review_card.Card = undefined;
        for (buf.rows) |row| switch (row) {
            .comment, .draft => |card| if (card.part == .header) {
                try testing.expect(index < expected.len);
                try testing.expectEqualDeep(expected[index], card.owner);
                try testing.expectEqual(depths[index], card.depth);
                geometry[index] = card.card.?;
                index += 1;
            },
            else => {},
        };
        try testing.expectEqual(expected.len, index);
        for (geometry, parent_indices, 0..) |card, parent, cursor| {
            try testing.expectEqual(if (parent) |p| geometry[p] else null, card.parent);
            try testing.expectEqual(geometry[0], card.root);
            for (buf.rows[card.rows.start..card.rows.end]) |row| try testing.expectEqual(card, cardAt(row).?.card.?);
            const path = try buf.activePath(a, card.rows.start);
            for (geometry, 0..) |candidate, target| {
                var ancestor: ?usize = cursor;
                while (ancestor != null and ancestor.? != target) ancestor = parent_indices[ancestor.?];
                try testing.expectEqual(ancestor != null, path.holds(candidate));
                try testing.expect(!path.banded(buf, candidate.rows.start));
            }
        }
    };
}

test "M23 acceptance mixed Reply subtrees retain combined Markdown at every width breakpoint" {
    const raw = "# ***Heading***\n\nTitle\n=====\n\n**bold** *italic* ~~strike~~ `code` [docs][id] :mask:\n\n4. outer\n    - inner\n        > quote **text**\n        > ```js\n        > const\tx = 1;\n        > ```\n\n```suggestion\nreplacement\n```\n\n| Name | State |\n| --- | --- |\n| Ada | **Ready** |\n\n[id]: https://example.invalid/\n";
    const expected = [_]review_card.Owner{ .{ .comment = 1 }, .{ .comment = 2 }, .{ .comment = 4 }, .{ .draft = 1 }, .{ .draft = 2 }, .{ .comment = 3 } };
    const depths = [_]usize{ 0, 1, 2, 3, 2, 1 };
    const widths = [_]struct { width: usize, unit: usize }{
        .{ .width = 43, .unit = 1 }, .{ .width = 44, .unit = 1 },
        .{ .width = 59, .unit = 1 }, .{ .width = 60, .unit = 2 },
        .{ .width = 79, .unit = 2 }, .{ .width = 80, .unit = 3 },
        .{ .width = 99, .unit = 3 }, .{ .width = 100, .unit = 4 },
    };
    for (widths) |case| for ([_]Layout{ .unified, .side_by_side }) |layout| for ([_]bool{ false, true }) |expanded| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const diff = try parse(a, anchor_diff);
        const scope: review.CommentScope = .{ .@"inline" = .{ .path = "a.txt", .to = 2 } };
        const comments = [_]Comment{
            .{ .id = 1, .author = "Root", .body = raw, .scope = scope },
            .{ .id = 2, .parent_id = 1, .author = "A", .body = raw },
            .{ .id = 3, .parent_id = 1, .author = "B", .body = raw },
            .{ .id = 4, .parent_id = 2, .author = "C", .body = raw },
        };
        const threads = try bbr.review.buildThreads(a, &comments);
        const drafts = [_]Draft{
            .{ .local_id = 1, .kind = .comment, .body = raw, .parent = .{ .comment = 4 } },
            .{ .local_id = 2, .kind = .comment, .body = raw, .parent = .{ .comment = 2 } },
        };
        const keys = [_]DisclosureKey{
            .{ .review_card = expected[0] }, .{ .review_card = expected[1] }, .{ .review_card = expected[2] },
            .{ .review_card = expected[3] }, .{ .review_card = expected[4] }, .{ .review_card = expected[5] },
        };
        const buf = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .card_width = case.width, .collapsed_rows = 1, .expanded_disclosures = if (expanded) &keys else &.{} });
        var headers: usize = 0;
        var footers: usize = 0;
        var kinds = [_][5]bool{.{false} ** 5} ** expected.len;
        var styles = [_][6]bool{.{false} ** 6} ** expected.len;
        var containers = [_][2]bool{.{false} ** 2} ** expected.len;
        for (buf.rows) |row| switch (row) {
            .comment, .draft => |card| {
                try testing.expectEqualDeep(scope, card.scope);
                try testing.expectEqualStrings(raw, card.source.body());
                if (card.part == .header) {
                    try testing.expect(headers < expected.len);
                    try testing.expectEqualDeep(expected[headers], card.owner);
                    try testing.expectEqual(depths[headers], card.depth);
                    try testing.expectEqual(1 + @min(depths[headers] * case.unit, case.width -| 45), card.indent);
                    headers += 1;
                } else if (card.part == .disclosure_footer) {
                    footers += 1;
                    try testing.expectEqual(expanded, card.hidden_rows == 0);
                } else {
                    try testing.expectEqualDeep(expected[headers - 1], card.owner);
                    const card_kinds = &kinds[headers - 1];
                    const card_styles = &styles[headers - 1];
                    const card_containers = &containers[headers - 1];
                    card_kinds[0] = card_kinds[0] or card.block_kind == .heading;
                    card_kinds[1] = card_kinds[1] or card.block_kind == .paragraph;
                    card_kinds[2] = card_kinds[2] or card.block_kind == .code;
                    card_kinds[3] = card_kinds[3] or card.block_kind == .suggestion;
                    card_kinds[4] = card_kinds[4] or card.block_kind == .table;
                    for (card.segments) |segment| {
                        card_styles[0] = card_styles[0] or segment.marks.strong;
                        card_styles[1] = card_styles[1] or segment.marks.emphasis;
                        card_styles[2] = card_styles[2] or segment.marks.strikethrough;
                        card_styles[3] = card_styles[3] or segment.marks.inline_code;
                        card_styles[4] = card_styles[4] or segment.marks.link_destination;
                        card_styles[5] = card_styles[5] or std.mem.eql(u8, segment.text, "😷");
                        if (!segment.authored and card.block_kind != .table) {
                            card_containers[0] = card_containers[0] or std.mem.eql(u8, segment.text, "│");
                            card_containers[1] = card_containers[1] or std.mem.eql(u8, segment.text, "•");
                        }
                    }
                }
            },
            else => {},
        };
        try testing.expectEqual(expected.len, headers);
        try testing.expectEqual(expected.len, footers);
        if (expanded) {
            for (kinds) |card_kinds| for (card_kinds) |found| try testing.expect(found);
            for (styles) |card_styles| for (card_styles) |found| try testing.expect(found);
            for (containers) |card_containers| for (card_containers) |found| try testing.expect(found);
        }
    };
}

test "M23 ancestry shares a width unit and caps indentation at readable body width" {
    const cases = [_]struct { width: usize, depth: usize, unit: usize, indent: usize, body_width: usize }{
        .{ .width = 100, .depth = 3, .unit = 4, .indent = 13, .body_width = 83 },
        .{ .width = 100, .depth = 20, .unit = 2, .indent = 41, .body_width = 55 },
        .{ .width = 80, .depth = 12, .unit = 2, .indent = 25, .body_width = 51 },
        .{ .width = 60, .depth = 12, .unit = 1, .indent = 13, .body_width = 43 },
        .{ .width = 60, .depth = 20, .unit = 1, .indent = 16, .body_width = 40 },
        .{ .width = 40, .depth = 3, .unit = 1, .indent = 1, .body_width = 35 },
        .{ .width = 44, .depth = 3, .unit = 1, .indent = 1, .body_width = 39 },
        .{ .width = 59, .depth = 3, .unit = 1, .indent = 4, .body_width = 51 },
        .{ .width = 60, .depth = 3, .unit = 2, .indent = 7, .body_width = 49 },
        .{ .width = 79, .depth = 3, .unit = 2, .indent = 7, .body_width = 68 },
        .{ .width = 80, .depth = 3, .unit = 3, .indent = 10, .body_width = 66 },
        .{ .width = 99, .depth = 3, .unit = 3, .indent = 10, .body_width = 85 },
    };
    // The body wraps into at least three rows, so one collapsed row hides two or more.
    const body = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnop" ** 3;
    for (cases) |case| for ([_]Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const diff = try parse(a, anchor_diff);
        var drafts: [21]Draft = undefined;
        for (drafts[0 .. case.depth + 1], 0..) |*draft, index| draft.* = .{
            .local_id = index + 1,
            .kind = .comment,
            .body = body,
            .parent = if (index == 0) null else .{ .draft = index },
        };
        const buf = try buildWithComments(a, diff, layout, &.{}, .{ .drafts = drafts[0 .. case.depth + 1], .card_width = case.width, .collapsed_rows = 1 });
        var checked = false;
        for (buf.rows) |row| if (row == .draft) {
            const card = row.draft;
            const depth = card.draftItem().local_id - 1;
            try testing.expectEqual(depth, card.depth);
            try testing.expectEqual(1 + @min(depth * case.unit, case.width -| 45), card.indent);
            if (card.part == .header) {
                try testing.expectEqual(depth * case.unit > case.width -| 45, std.mem.indexOf(u8, card.text(), "depth") != null);
            }
            if (card.draftItem().local_id != case.depth + 1 or card.part != .body) continue;
            if (card.hidden_indicator) continue;
            var columns: usize = 0;
            for (card.segments) |segment| columns += segment.text.len;
            try testing.expectEqual(case.body_width, columns);
            checked = true;
        };
        try testing.expect(checked);
    };
}

test "M23 ancestry reconciles posted Draft aliases at fetched Comment depth" {
    for ([_]Layout{ .unified, .side_by_side }) |layout| for ([_]bool{ false, true }) |fetched_reply| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const diff = try parse(a, anchor_diff);
        const comments = [_]Comment{
            .{ .id = 100, .author = "Root", .body = "root", .anchor = .{ .path = "a.txt", .to = 2 } },
            .{ .id = 101, .parent_id = 100, .author = "A", .body = "posted Reply" },
            .{ .id = 102, .parent_id = 100, .author = "B", .body = "sibling" },
        };
        const partial_comments = [_]Comment{ comments[0], comments[2] };
        const threads = try bbr.review.thread.build(a, if (fetched_reply) &comments else &partial_comments);
        const drafts = [_]Draft{
            .{ .local_id = 1, .kind = .comment, .body = "root", .anchor = .{ .path = "a.txt", .to = 2 }, .state = .{ .posted = 100 } },
            .{ .local_id = 2, .kind = .comment, .body = "posted Reply", .parent = .{ .draft = 1 }, .state = .{ .posted = 101 } },
            .{ .local_id = 3, .kind = .comment, .body = "pending", .parent = .{ .draft = 2 }, .state = .{ .failed = error.ServerError } },
            .{ .local_id = 4, .kind = .comment, .body = "nested pending", .parent = .{ .draft = 3 } },
            .{ .local_id = 5, .kind = .comment, .body = "CommentId parent", .parent = .{ .comment = 101 } },
        };
        const expected = if (fetched_reply)
            [_]review_card.Owner{ .{ .comment = 100 }, .{ .comment = 101 }, .{ .draft = 3 }, .{ .draft = 4 }, .{ .draft = 5 }, .{ .comment = 102 } }
        else
            [_]review_card.Owner{ .{ .comment = 100 }, .{ .comment = 102 }, .{ .draft = 2 }, .{ .draft = 3 }, .{ .draft = 4 }, .{ .draft = 5 } };
        const depths = if (fetched_reply) [_]usize{ 0, 1, 2, 3, 2, 1 } else [_]usize{ 0, 1, 1, 2, 3, 2 };
        const buf = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .card_width = 100 });
        var index: usize = 0;
        for (buf.rows) |row| switch (row) {
            .comment, .draft => |card| if (card.part == .header) {
                try testing.expect(index < expected.len);
                try testing.expectEqualDeep(expected[index], card.owner);
                try testing.expectEqual(depths[index], card.depth);
                index += 1;
            },
            else => {},
        };
        try testing.expectEqual(expected.len, index);
    };
}

test "M23 ancestry labels absent parents and keeps known relative depth" {
    for ([_]Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const diff = try parse(a, anchor_diff);
        const comments = [_]Comment{
            .{ .id = 2, .parent_id = 99, .author = "A", .body = "available", .anchor = .{ .path = "a.txt", .to = 2 } },
            .{ .id = 3, .parent_id = 2, .author = "B", .body = "descendant", .deleted = true },
            .{ .id = 4, .parent_id = 3, .author = "C", .body = "surviving Reply" },
        };
        const threads = try bbr.review.thread.build(a, &comments);
        const drafts = [_]Draft{
            .{ .local_id = 4, .kind = .comment, .body = "younger sibling", .parent = .{ .draft = 2 } },
            .{ .local_id = 3, .kind = .comment, .body = "older sibling", .parent = .{ .draft = 2 } },
            .{ .local_id = 2, .kind = .comment, .body = "missing Draft parent", .parent = .{ .draft = 99 } },
            .{ .local_id = 5, .kind = .comment, .body = "nested", .parent = .{ .draft = 3 } },
        };
        const expected = [_]review_card.Owner{ .{ .comment = 2 }, .{ .comment = 3 }, .{ .comment = 4 }, .{ .draft = 2 }, .{ .draft = 3 }, .{ .draft = 5 }, .{ .draft = 4 } };
        const depths = [_]usize{ 0, 1, 2, 0, 1, 2, 1 };
        const buf = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .card_width = 40 });
        var index: usize = 0;
        for (buf.rows) |row| switch (row) {
            .comment, .draft => |card| if (card.part == .header) {
                try testing.expect(index < expected.len);
                try testing.expectEqualDeep(expected[index], card.owner);
                try testing.expectEqual(depths[index], card.depth);
                try testing.expectEqual(@as(usize, 1), card.indent);
                try testing.expectEqual(depths[index] == 0, std.mem.indexOf(u8, card.text(), "parent unavailable") != null);
                if (depths[index] > 0) try testing.expect(std.mem.indexOf(u8, card.text(), "known relative depth") != null);
                index += 1;
            },
            else => {},
        };
        try testing.expectEqual(expected.len, index);
        try testing.expectEqual(@as(?u64, 99), comments[0].parent_id);
        try testing.expectEqualDeep(@as(?Parent, .{ .draft = 99 }), drafts[2].parent);
        try testing.expectEqual(@as(?review.CommentScope, null), comments[0].scope);
    }
}

test "M23 ancestry attaches a fetched Reply to an unfetched posted parent" {
    for ([_]Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const diff = try parse(a, anchor_diff);
        const comments = [_]Comment{.{ .id = 101, .parent_id = 100, .author = "A", .body = "fetched Reply" }};
        const threads = try bbr.review.thread.build(a, &comments);
        const drafts = [_]Draft{
            .{ .local_id = 1, .kind = .comment, .body = "unfetched parent", .anchor = .{ .path = "a.txt", .to = 2 }, .state = .{ .posted = 100 } },
            .{ .local_id = 2, .kind = .comment, .body = "fetched Reply", .parent = .{ .draft = 1 }, .state = .{ .posted = 101 } },
            .{ .local_id = 3, .kind = .comment, .body = "pending", .parent = .{ .draft = 2 } },
        };
        const expected = [_]review_card.Owner{ .{ .draft = 1 }, .{ .comment = 101 }, .{ .draft = 3 } };
        for ([_]bool{ false, true }) |outdated| {
            const scopes = [_]anchor_projection.ScopeProjectionEntry{.{
                .temp_id = 1,
                .resolution = .{ .resolved = .{ .state = if (outdated) .outdated else .current, .scope = .{ .@"inline" = drafts[0].anchor.? } } },
            }};
            if (outdated) {
                const hidden = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .scope_projections = &scopes });
                try testing.expectEqual(@as(usize, 0), countKind(hidden, .comment));
                try testing.expectEqual(@as(usize, 0), countKind(hidden, .draft));
            }
            const buf = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .scope_projections = &scopes, .card_width = 100, .expanded_disclosures = &.{.{ .outdated_file = &diff.files[0] }} });
            var index: usize = 0;
            for (buf.rows, 0..) |row, row_index| switch (row) {
                .comment, .draft => |card| if (card.part == .header) {
                    try testing.expect(index < expected.len);
                    try testing.expectEqualDeep(expected[index], card.owner);
                    try testing.expectEqual(index, card.depth);
                    try testing.expectEqual(1 + index * 4, card.indent);
                    try testing.expect(std.mem.indexOf(u8, card.text(), "parent unavailable") == null);
                    try testing.expectEqual(@as(?usize, 0), buf.fileIndexForRow(row_index));
                    index += 1;
                },
                .section => |section| try testing.expect(section.kind != .pr_comments),
                else => {},
            };
            try testing.expectEqual(expected.len, index);
        }
    }
}

test "M23 ancestry keeps reattached published siblings in fetched input order" {
    for ([_]Layout{ .unified, .side_by_side }) |layout| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const diff = try parse(a, anchor_diff);
        const comments = [_]Comment{
            .{ .id = 103, .parent_id = 101, .author = "C", .body = "C" },
            .{ .id = 102, .parent_id = 100, .author = "B", .body = "B" },
            .{ .id = 101, .parent_id = 100, .author = "A", .body = "A" },
        };
        const threads = try bbr.review.thread.build(a, &comments);
        const drafts = [_]Draft{.{ .local_id = 1, .kind = .comment, .body = "R", .anchor = .{ .path = "a.txt", .to = 2 }, .state = .{ .posted = 100 } }};
        const expected = [_]review_card.Owner{ .{ .draft = 1 }, .{ .comment = 102 }, .{ .comment = 101 }, .{ .comment = 103 } };
        for ([_]bool{ false, true }) |outdated| {
            const scopes = [_]anchor_projection.ScopeProjectionEntry{.{
                .temp_id = 1,
                .resolution = .{ .resolved = .{ .state = if (outdated) .outdated else .current, .scope = .{ .@"inline" = drafts[0].anchor.? } } },
            }};
            const buf = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .scope_projections = &scopes, .expanded_disclosures = &.{.{ .outdated_file = &diff.files[0] }} });
            var index: usize = 0;
            for (buf.rows) |row| switch (row) {
                .comment, .draft => |card| if (card.part == .header) {
                    try testing.expect(index < expected.len);
                    try testing.expectEqualDeep(expected[index], card.owner);
                    index += 1;
                },
                else => {},
            };
            try testing.expectEqual(expected.len, index);
        }
    }
}

test "a reply draft to a resolved thread hides and reveals with its parent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "nit", .resolved = true, .anchor = .{ .path = "a.txt", .to = 2 } },
        .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "fixed" },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "actually, reopen", .parent = .{ .comment = 1 } },
    };

    // Toggle off: the resolved thread is hidden, and so is the reply to it.
    const hidden = try buildWithComments(a, diff, .unified, threads, .{ .drafts = &drafts });
    try testing.expectEqual(@as(usize, 0), countKind(hidden, .draft));
    try testing.expectEqual(@as(usize, 0), countKind(hidden, .comment));

    // Toggle on: the whole thread reveals, with the reply draft nested under it.
    const shown = try buildWithComments(a, diff, .unified, threads, .{ .drafts = &drafts, .expanded_disclosures = &.{.{ .resolved_thread = 1 }} });
    try testing.expectEqual(@as(usize, 1), countKind(shown, .draft));
    for (shown.rows) |r| {
        if (r == .draft) try testing.expect(r.draft.isReply());
    }
}

test "a reply draft to a PR-level comment nests under it, not in the pending section" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "overall looks good" }, // PR-level (no anchor)
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "one nit though", .parent = .{ .comment = 1 } },
    };
    const buf = try buildWithComments(a, diff, .unified, threads, .{ .drafts = &drafts });

    // Row 0: the PR-comments section. Rows 1 to 3: the comment. Row 4: the
    // header of the reply draft, sitting directly under the comment it answers,
    // not in a pending section.
    try testing.expectEqual(SectionKind.pr_comments, buf.rows[0].section.kind);
    try testing.expect(buf.rows[1] == .comment and buf.rows[1].comment.commentItem().id == 1);
    try testing.expect(buf.rows[3] == .comment and buf.rows[3].comment.part == .bottom);
    try testing.expect(buf.rows[4] == .draft and buf.rows[4].draft.isReply() and buf.rows[4].draft.part == .header);
    try testing.expectEqual(@as(usize, 1), countKind(buf, .draft));
    // No pending section was emitted for the reply.
    for (buf.rows) |r| {
        if (r == .section) try testing.expect(r.section.kind != .pending);
    }
}

test "a reply draft to an inline thread nests right after the thread" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 7, .author = "Ada", .body = "why?", .anchor = .{ .path = "a.txt", .to = 2 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "because X", .parent = .{ .comment = 7 } },
    };
    const buf = try buildWithComments(a, diff, .unified, threads, .{ .drafts = &drafts });

    // The reply draft immediately follows the published comment it answers.
    for (buf.rows, 0..) |r, i| {
        if (r == .comment and r.comment.commentItem().id == 7 and r.comment.part == .bottom) {
            try testing.expect(buf.rows[i + 1] == .draft);
            try testing.expect(buf.rows[i + 1].draft.isReply());
        }
    }
    // Placed inline, so no pending section at the top.
    try testing.expect(buf.rows[0] != .section or buf.rows[0].section.kind != .pending);
}

test "a reply-to-draft chain nests under its root draft" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "root", .anchor = .{ .path = "a.txt", .to = 2, .commit = "c0" } },
        .{ .local_id = 2, .kind = .comment, .body = "reply to my own draft", .parent = .{ .draft = 1 } },
    };
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .drafts = &drafts });

    try testing.expectEqual(@as(usize, 2), countKind(buf, .draft));
    for (buf.rows, 0..) |r, i| {
        if (r == .draft and r.draft.draftItem().local_id == 1 and r.draft.part == .bottom) {
            try testing.expect(buf.rows[i + 1] == .draft);
            try testing.expectEqual(@as(u64, 2), buf.rows[i + 1].draft.draftItem().local_id);
            try testing.expect(buf.rows[i + 1].draft.isReply());
        }
    }
}

test "a posted Draft retains its representation until its Comment is fetched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    // The root posted, but Reconciliation did not fetch its Comment yet.
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "root", .anchor = .{ .path = "a.txt", .to = 2, .commit = "c0" }, .state = .{ .posted = 999 } },
        .{ .local_id = 2, .kind = .comment, .body = "still pending", .parent = .{ .draft = 1 }, .state = .{ .failed = error.ServerError } },
    };
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .drafts = &drafts });

    try testing.expectEqual(@as(usize, 2), countKind(buf, .draft));
    for (buf.rows) |r| {
        if (r == .draft) try testing.expectEqual(r.draft.draftItem().local_id - 1, r.draft.depth);
    }
}

test "only_file projects a single file's rows, nothing else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, two_file_diff);

    // Isolate the second file (b.txt): exactly one file_header, and it's b.txt.
    const only_b = try buildWithComments(a, diff, .unified, &.{}, .{ .only_file = 1 });
    try testing.expectEqual(@as(usize, 1), countKind(only_b, .file_header));
    for (only_b.rows) |r| {
        if (r == .file_header) try testing.expectEqualStrings("b.txt", r.file_header.path);
    }
    try testing.expectEqual(@as(usize, 1), only_b.fileIndexForRow(0));
    try testing.expectEqual(@as(usize, 0), only_b.fileHeaderRow(1));
    // b.txt alone: header + hunk header + 2 lines = 4 rows.
    try testing.expectEqual(@as(usize, 4), only_b.rows.len);

    // Isolating the first file yields a's rows and none of b's.
    const only_a = try buildWithComments(a, diff, .unified, &.{}, .{ .only_file = 0 });
    for (only_a.rows) |r| {
        if (r == .file_header) try testing.expectEqualStrings("a.txt", r.file_header.path);
    }
    try testing.expectEqual(@as(usize, 5), only_a.rows.len);
}

test "the isolate view suppresses PR-level and other-file rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, two_file_diff);
    // A PR-level comment, plus an inline comment on each file.
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "overall LGTM" }, // PR-level
        .{ .id = 2, .author = "Bo", .body = "on a", .anchor = .{ .path = "a.txt", .to = 1 } },
        .{ .id = 3, .author = "Cy", .body = "on b", .anchor = .{ .path = "b.txt", .to = 5 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    // A PR-level draft and one anchored to the other file.
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "needs tests" }, // PR-level
        .{ .local_id = 2, .kind = .comment, .body = "on b", .anchor = .{ .path = "b.txt", .to = 5, .commit = "c0" } },
    };

    // Isolate a.txt: no PR-level comment/pending sections, no b.txt comment/draft.
    const buf = try buildWithComments(a, diff, .unified, threads, .{ .only_file = 0, .drafts = &drafts });
    for (buf.rows) |r| {
        if (r == .section) try testing.expect(r.section.kind != .pr_comments and r.section.kind != .pending);
    }
    // Exactly the one inline comment that anchors to a.txt; b's comment is gone.
    try testing.expectEqual(@as(usize, 1), countKind(buf, .comment));
    for (buf.rows) |r| {
        if (r == .comment) try testing.expectEqual(@as(review.CommentId, 2), r.comment.commentItem().id);
    }
    // The PR-level draft and the b.txt draft are both suppressed.
    try testing.expectEqual(@as(usize, 0), countKind(buf, .draft));
}

// A one-file modification whose hunk covers only new lines 2-4; the full file
// is five lines. Line 1 ("a") and line 5 ("e") live only in the blob.
const whole_file_diff =
    \\diff --git a/a.txt b/a.txt
    \\--- a/a.txt
    \\+++ b/a.txt
    \\@@ -2,3 +2,3 @@
    \\ b
    \\-c
    \\+CHANGED
    \\ d
    \\
;
const whole_file_blob = "a\nb\nCHANGED\nd\ne\n";

const removed_whole_file_diff =
    \\diff --git a/gone.txt b/gone.txt
    \\deleted file mode 100644
    \\--- a/gone.txt
    \\+++ /dev/null
    \\@@ -2,2 +0,0 @@
    \\-b
    \\-c
    \\
;
const removed_whole_file_blob = "a\nb\nc\nd\n";

test "whole_file splices blob gaps around the hunk, hunk lines preserved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, whole_file_diff);
    const blobs = [_]model.FileBlob{.{ .new = whole_file_blob }};
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .whole_file = true, .blobs = &blobs });

    // Continuous file: a header and no hunk headers.
    try testing.expectEqual(@as(usize, 1), countKind(buf, .file_header));
    try testing.expectEqual(@as(usize, 0), countKind(buf, .hunk_header));

    // Rows: file_header, then the five Lines present in the new version.
    try testing.expectEqual(@as(usize, 6), buf.rows.len);
    const first = buf.rows[1].line;
    try testing.expectEqualStrings("a", first.line.text);
    try testing.expectEqual(@as(?u32, 1), first.line.newNo());
    try testing.expect(!first.line.in_hunk); // blob-sourced gap line

    // The hunk's context "b" is a real Hunk line.
    try testing.expectEqualStrings("b", buf.rows[2].line.line.text);
    try testing.expect(buf.rows[2].line.line.in_hunk);

    try testing.expectEqual(model.LineKind.added, buf.rows[3].line.line.kind);
    try testing.expectEqual(&diff.files[0].hunks[0].lines[2], buf.rows[3].line.line);

    // The trailing gap line "e" comes from the blob.
    const last = buf.rows[5].line;
    try testing.expectEqualStrings("e", last.line.text);
    try testing.expectEqual(@as(?u32, 5), last.line.newNo());
    try testing.expect(!last.line.in_hunk);
}

test "Unified WholeFile projects only the selected old version with its path and Hunk identity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try parse(a, whole_file_diff);
    var renamed = parsed.files[0];
    renamed.old_path = "old.txt";
    renamed.new_path = "new.txt";
    renamed.status = .renamed;
    const diff: model.Diff = .{ .files = &.{renamed} };
    const blobs = [_]model.FileBlob{.{ .old = "a\nb\nc\nd\ne\n", .new = whole_file_blob }};
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{
        .whole_file = true,
        .selected_version = .old,
        .blobs = &blobs,
    });

    try testing.expectEqualStrings("old.txt", buf.rows[0].file_header.path);
    try testing.expectEqual(@as(usize, 5), countKind(buf, .line));
    try testing.expectEqual(@as(usize, 0), countKind(buf, .hunk_header));
    try testing.expectEqualStrings("a", buf.rows[1].line.line.text);
    try testing.expectEqual(@as(?u32, 1), buf.rows[1].line.line.oldNo());
    try testing.expectEqual(@as(?u32, null), buf.rows[1].line.line.newNo());
    try testing.expectEqual(&renamed.hunks[0].lines[1], buf.rows[3].line.line);
    try testing.expectEqual(model.LineKind.removed, buf.rows[3].line.line.kind);
    try testing.expectEqual(@as(?u32, 2), buf.rows[2].line.oldNo());
    try testing.expectEqual(@as(?u32, null), buf.rows[2].line.newNo());
    try testing.expectEqualStrings("e", buf.rows[5].line.line.text);
    try testing.expectEqual(@as(?u32, 5), buf.rows[5].line.line.oldNo());

    const new = try buildWithComments(a, diff, .unified, &.{}, .{
        .whole_file = true,
        .selected_version = .new,
        .blobs = &blobs,
    });
    try testing.expectEqualStrings("new.txt", new.rows[0].file_header.path);
    try testing.expectEqual(@as(?u32, 1), new.rows[1].line.line.newNo());
    try testing.expectEqual(@as(?u32, null), new.rows[1].line.line.oldNo());
    try testing.expectEqual(&renamed.hunks[0].lines[2], new.rows[3].line.line);
    try testing.expectEqual(@as(?u32, 5), new.rows[5].line.line.newNo());
}

test "Unified WholeFile fills gaps before between and after Hunks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a,
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -2 +2 @@
        \\-old b
        \\+new b
        \\@@ -4 +4 @@
        \\-old d
        \\+new d
    );
    const blobs = [_]model.FileBlob{.{ .new = "a\nnew b\nc\nnew d\ne\n" }};
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .whole_file = true, .blobs = &blobs });

    try testing.expectEqual(@as(usize, 5), countKind(buf, .line));
    try testing.expectEqualStrings("a", buf.rows[1].line.line.text);
    try testing.expectEqual(&diff.files[0].hunks[0].lines[1], buf.rows[2].line.line);
    try testing.expectEqualStrings("c", buf.rows[3].line.line.text);
    try testing.expectEqual(&diff.files[0].hunks[1].lines[1], buf.rows[4].line.line);
    try testing.expectEqualStrings("e", buf.rows[5].line.line.text);
}

test "Unified WholeFile keeps selected inline ReviewCards and collapses opposite-version ReviewCards once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, whole_file_diff);
    const blobs = [_]model.FileBlob{.{ .old = "a\nb\nc\nd\ne\n", .new = whole_file_blob }};
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "old", .anchor = .{ .path = "a.txt", .from = 3 } },
        .{ .id = 2, .author = "Bo", .body = "new", .anchor = .{ .path = "a.txt", .to = 3 } },
        .{ .id = 3, .author = "Cy", .body = "file", .scope = .{ .file = .{ .path = "a.txt", .source_commit = "c" } } },
        .{ .id = 4, .author = "Di", .body = "outdated", .anchor = .{ .path = "a.txt", .to = 9 }, .state = .outdated },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const collapsed = try buildWithComments(a, diff, .unified, threads, .{ .whole_file = true, .blobs = &blobs });

    try testing.expectEqual(@as(usize, 2), countKind(collapsed, .comment));
    var opposite_key: ?DisclosureKey = null;
    var opposite_count: usize = 0;
    for (collapsed.rows) |row| if (row == .disclosure and row.disclosure.kind == .opposite_version) {
        opposite_key = row.disclosure.key;
        opposite_count += 1;
        try testing.expectEqual(@as(usize, 1), row.disclosure.count);
    };
    try testing.expectEqual(@as(usize, 1), opposite_count);
    try testing.expectEqual(@as(usize, 1), countKind(collapsed, .disclosure) - opposite_count);

    const expanded = try buildWithComments(a, diff, .unified, threads, .{
        .whole_file = true,
        .blobs = &blobs,
        .expanded_disclosures = &.{opposite_key.?},
    });
    try testing.expectEqual(@as(usize, 3), countKind(expanded, .comment));
}

test "SideBySide WholeFile pairs complete versions and preserves Hunk Line identity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try parse(a, whole_file_diff);
    var renamed = parsed.files[0];
    renamed.old_path = "old.txt";
    renamed.new_path = "new.txt";
    renamed.status = .renamed;
    const diff: model.Diff = .{ .files = &.{renamed} };
    const blobs = [_]model.FileBlob{.{ .old = "a\nb\nc\nd\ne\n", .new = whole_file_blob }};
    const projected = try buildWithComments(a, diff, .side_by_side, &.{}, .{
        .whole_file = true,
        .selected_version = .old,
        .blobs = &blobs,
    });

    try testing.expectEqualStrings("old.txt", projected.rows[0].file_header.path);
    try testing.expectEqual(SelectedVersion.old, projected.selected_column.?.version);
    try testing.expectEqual(InnerGutterEdge.right, projected.selected_column.?.inner_gutter_edge);
    try testing.expectEqual(@as(usize, 0), countKind(projected, .hunk_header));
    try testing.expectEqual(@as(usize, 6), countKind(projected, .line_pair));

    const leading = projected.rows[1].line_pair;
    try testing.expectEqualStrings("a", leading.left.?.line.text);
    try testing.expectEqualStrings("a", leading.right.?.line.text);
    try testing.expect(!leading.left.?.line.in_hunk and !leading.right.?.line.in_hunk);
    try testing.expectEqual(@as(?u32, 1), leading.left.?.line.oldNo());
    try testing.expectEqual(@as(?u32, 1), leading.right.?.line.newNo());

    try testing.expectEqual(&renamed.hunks[0].lines[1], projected.rows[3].line_pair.left.?.line);
    try testing.expect(projected.rows[3].line_pair.right == null);
    try testing.expect(projected.rows[4].line_pair.left == null);
    try testing.expectEqual(&renamed.hunks[0].lines[2], projected.rows[4].line_pair.right.?.line);

    const trailing = projected.rows[6].line_pair;
    try testing.expectEqualStrings("e", trailing.left.?.line.text);
    try testing.expectEqualStrings("e", trailing.right.?.line.text);
    try testing.expect(!trailing.left.?.line.in_hunk and !trailing.right.?.line.in_hunk);
}

test "SideBySide Changes publishes Selected Version column accent metadata" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, whole_file_diff);

    const projected = try buildWithComments(a, diff, .side_by_side, &.{}, .{
        .selected_version = .old,
    });

    try testing.expectEqual(SelectedVersion.old, projected.selected_column.?.version);
    try testing.expectEqual(InnerGutterEdge.right, projected.selected_column.?.inner_gutter_edge);
}

test "SideBySide WholeFile pairs gaps before between and after Hunks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a,
        \\diff --git a/a.txt b/a.txt
        \\--- a/a.txt
        \\+++ b/a.txt
        \\@@ -2 +2 @@
        \\-old b
        \\+new b
        \\@@ -4 +4 @@
        \\-old d
        \\+new d
    );
    const blobs = [_]model.FileBlob{.{
        .old = "a\nold b\nc\nold d\ne\n",
        .new = "a\nnew b\nc\nnew d\ne\n",
    }};
    const projected = try buildWithComments(a, diff, .side_by_side, &.{}, .{ .whole_file = true, .blobs = &blobs });

    var paired_gaps: usize = 0;
    for (projected.rows) |row| if (row == .line_pair and row.line_pair.left != null and row.line_pair.right != null) {
        const left = row.line_pair.left.?.line;
        const right = row.line_pair.right.?.line;
        if (!left.in_hunk and !right.in_hunk) {
            paired_gaps += 1;
            try testing.expectEqualStrings(left.text, right.text);
            try testing.expectEqual(left.oldNo(), right.newNo());
        }
    };
    try testing.expectEqual(@as(usize, 3), paired_gaps);
}

test "SideBySide WholeFile keeps usable content beside each independent version state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const modified = try parse(a, whole_file_diff);
    const new_blob = [_]model.FileBlob{.{ .new = whole_file_blob }};
    const unavailable_cases = [_]struct {
        status: ?model.FileContentStatus,
        tag: std.meta.Tag(VersionContentState),
    }{
        .{ .status = null, .tag = .loading },
        .{ .status = .{ .binary = 7 }, .tag = .binary },
        .{ .status = .{ .unavailable = .{ .reason = .invalid_utf8 } }, .tag = .unavailable },
        .{ .status = .{ .unavailable = .{ .reason = .{ .acquisition_failed = error.NotFound } } }, .tag = .unavailable },
    };
    for (unavailable_cases) |case| {
        const statuses = [_]model.FileContent{.{ .old = case.status, .new = .{ .text = whole_file_blob.len } }};
        const projected = try buildWithComments(a, modified, .side_by_side, &.{}, .{
            .whole_file = true,
            .blobs = &new_blob,
            .content_statuses = &statuses,
        });
        try testing.expectEqual(case.tag, std.meta.activeTag(projected.rows[1].status_placeholder.old.?));
        try testing.expectEqual(@as(usize, 6), countKind(projected, .line_pair));
        for (projected.rows) |row| if (row == .line_pair and row.line_pair.left != null) try testing.expect(row.line_pair.left.?.line.in_hunk);
    }

    const old_blob = [_]model.FileBlob{.{ .old = "a\nb\nc\nd\ne\n" }};
    const new_unavailable = [_]model.FileContent{.{
        .old = .{ .text = 10 },
        .new = .{ .unavailable = .{ .byte_size = 9, .reason = .invalid_utf8 } },
    }};
    const old_only = try buildWithComments(a, modified, .side_by_side, &.{}, .{
        .whole_file = true,
        .blobs = &old_blob,
        .content_statuses = &new_unavailable,
    });
    try testing.expectEqual(std.meta.Tag(VersionContentState).unavailable, std.meta.activeTag(old_only.rows[1].status_placeholder.new.?));
    try testing.expectEqual(@as(usize, 6), countKind(old_only, .line_pair));
    for (old_only.rows) |row| if (row == .line_pair and row.line_pair.right != null) try testing.expect(row.line_pair.right.?.line.in_hunk);

    const empty_blobs = [_]model.FileBlob{.{ .old = "", .new = whole_file_blob }};
    const empty = try buildWithComments(a, modified, .side_by_side, &.{}, .{ .whole_file = true, .blobs = &empty_blobs });
    try testing.expectEqual(std.meta.Tag(VersionContentState).empty, std.meta.activeTag(empty.rows[1].status_placeholder.old.?));
    try testing.expectEqual(@as(usize, 6), countKind(empty, .line_pair));
    for (empty.rows) |row| if (row == .line_pair and row.line_pair.left != null) try testing.expect(row.line_pair.left.?.line.in_hunk);

    const added = try parse(a,
        \\diff --git a/new.txt b/new.txt
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/new.txt
        \\@@ -0,0 +1,2 @@
        \\+one
        \\+two
    );
    const added_blobs = [_]model.FileBlob{.{ .new = "one\ntwo\n" }};
    const added_projection = try buildWithComments(a, added, .side_by_side, &.{}, .{ .whole_file = true, .blobs = &added_blobs });
    try testing.expectEqual(std.meta.Tag(VersionContentState).absent, std.meta.activeTag(added_projection.rows[1].status_placeholder.old.?));
    try testing.expectEqual(@as(usize, 2), countKind(added_projection, .line_pair));
    for (added_projection.rows) |row| if (row == .line_pair) {
        try testing.expect(row.line_pair.left == null);
        try testing.expect(row.line_pair.right != null);
    };
}

test "SideBySide WholeFile places native inline File and Outdated ReviewCards once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, whole_file_diff);
    const blobs = [_]model.FileBlob{.{ .old = "a\nb\nc\nd\ne\n", .new = whole_file_blob }};
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "old", .anchor = .{ .path = "a.txt", .from = 3 } },
        .{ .id = 2, .author = "Bo", .body = "new", .anchor = .{ .path = "a.txt", .to = 3 } },
        .{ .id = 3, .author = "Cy", .body = "file", .scope = .{ .file = .{ .path = "a.txt", .source_commit = "c" } } },
        .{ .id = 4, .author = "Di", .body = "outdated", .anchor = .{ .path = "a.txt", .to = 9 }, .state = .outdated },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const projected = try buildWithComments(a, diff, .side_by_side, threads, .{
        .whole_file = true,
        .blobs = &blobs,
        .expanded_disclosures = &.{.{ .outdated_file = &diff.files[0] }},
    });

    var counts = [_]usize{0} ** 4;
    var latest_pair: ?LinePair = null;
    for (projected.rows) |row| switch (row) {
        .line_pair => |pair| latest_pair = pair,
        .comment => |card| if (card.part == .header) {
            const id = card.commentItem().id;
            counts[id - 1] += 1;
            if (id == 1) try testing.expectEqual(&diff.files[0].hunks[0].lines[1], latest_pair.?.left.?.line);
            if (id == 2) try testing.expectEqual(&diff.files[0].hunks[0].lines[2], latest_pair.?.right.?.line);
        },
        else => {},
    };
    try testing.expectEqual([_]usize{ 1, 1, 1, 1 }, counts);

    const new_only = [_]model.FileBlob{.{ .new = whole_file_blob }};
    const statuses = [_]model.FileContent{.{
        .old = .{ .unavailable = .{ .reason = .invalid_utf8 } },
        .new = .{ .text = whole_file_blob.len },
    }};
    const partial = try buildWithComments(a, diff, .side_by_side, threads, .{
        .whole_file = true,
        .blobs = &new_only,
        .content_statuses = &statuses,
        .expanded_disclosures = &.{.{ .outdated_file = &diff.files[0] }},
    });
    counts = [_]usize{0} ** 4;
    latest_pair = null;
    for (partial.rows) |row| switch (row) {
        .line_pair => |pair| latest_pair = pair,
        .comment => |card| if (card.part == .header) {
            const id = card.commentItem().id;
            counts[id - 1] += 1;
            if (id == 1) try testing.expectEqual(&diff.files[0].hunks[0].lines[1], latest_pair.?.left.?.line);
        },
        else => {},
    };
    try testing.expectEqual([_]usize{ 1, 1, 1, 1 }, counts);
}

test "Unified WholeFile names every selected-version content state without fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parse(a, whole_file_diff);
    const file = parsed.files[0];
    const cases = [_]struct { status: model.FileContentStatus, tag: std.meta.Tag(VersionContentState) }{
        .{ .status = .{ .binary = 12 }, .tag = .binary },
        .{ .status = .{ .binary = null }, .tag = .binary },
        .{ .status = .{ .unavailable = .{ .byte_size = 8, .reason = .invalid_utf8 } }, .tag = .unavailable },
        .{ .status = .{ .unavailable = .{ .reason = .{ .acquisition_failed = error.NotFound } } }, .tag = .unavailable },
    };
    for (cases) |case| {
        const statuses = [_]model.FileContent{.{ .old = .{ .text = 5 }, .new = case.status }};
        const projected = try buildWithComments(a, .{ .files = &.{file} }, .unified, &.{}, .{
            .whole_file = true,
            .content_statuses = &statuses,
            .blobs = &.{.{ .old = "other" }},
        });
        try testing.expectEqual(case.tag, std.meta.activeTag(projected.rows[1].status_placeholder.new.?));
        try testing.expectEqual(@as(usize, 0), countKind(projected, .line));
    }

    const old_statuses = [_]model.FileContent{.{ .old = .{ .text = 5 }, .new = .{ .text = 9 } }};
    const old = try buildWithComments(a, .{ .files = &.{file} }, .unified, &.{}, .{
        .whole_file = true,
        .selected_version = .old,
        .content_statuses = &old_statuses,
    });
    try testing.expectEqual(@as(?usize, 5), old.rows[1].status_placeholder.old.?.loading);
}

test "whole_file splices removed Files from old content without changing Hunk Lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, removed_whole_file_diff);
    const blobs = [_]model.FileBlob{.{ .old = removed_whole_file_blob }};
    const comments = [_]Comment{.{ .id = 1, .author = "Ada", .body = "gap?", .anchor = .{ .path = "gone.txt", .from = 1 } }};
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{.{ .local_id = 1, .kind = .comment, .body = "gap draft", .anchor = .{ .path = "gone.txt", .from = 4, .commit = "base" } }};
    const buf = try buildWithComments(a, diff, .unified, threads, .{ .whole_file = true, .selected_version = .old, .blobs = &blobs, .drafts = &drafts });

    try testing.expectEqual(@as(usize, 0), countKind(buf, .hunk_header));
    try testing.expectEqual(@as(usize, 4), countKind(buf, .line));
    try testing.expectEqualStrings("a", buf.rows[1].line.line.text);
    try testing.expectEqual(@as(?u32, 1), buf.rows[1].line.line.oldNo());
    try testing.expect(!buf.rows[1].line.line.in_hunk);
    try testing.expectEqual(diff.files[0].hunks[0].lines[0], buf.rows[2].line.line.*);
    try testing.expectEqual(diff.files[0].hunks[0].lines[1], buf.rows[3].line.line.*);
    try testing.expectEqualStrings("d", buf.rows[4].line.line.text);
    try testing.expectEqual(@as(?u32, 4), buf.rows[4].line.line.oldNo());
    try testing.expect(!buf.rows[4].line.line.in_hunk);
    try testing.expectEqual(@as(usize, 0), countKind(buf, .comment));
    try testing.expectEqual(SectionKind.pending, buf.rows[5].section.kind);
    try testing.expect(buf.rows[6] == .draft);
    for (5..buf.rows.len) |row| try testing.expectEqual(@as(?usize, null), buf.fileIndexForRow(row));

    const split = try buildWithComments(a, diff, .side_by_side, &.{}, .{ .whole_file = true, .blobs = &blobs });
    try testing.expectEqual(std.meta.Tag(VersionContentState).absent, std.meta.activeTag(split.rows[1].status_placeholder.new.?));
    try testing.expect(split.rows[2].line_pair.left != null);
    try testing.expect(split.rows[2].line_pair.right == null);
    try testing.expect(split.rows[5].line_pair.left != null);
    try testing.expect(split.rows[5].line_pair.right == null);
}

test "Unified WholeFile does not fall back when selected content is loading" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, whole_file_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "old", .anchor = .{ .path = "a.txt", .from = 3 } },
        .{ .id = 2, .author = "Bo", .body = "new", .anchor = .{ .path = "a.txt", .to = 3 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .unified, threads, .{ .whole_file = true });
    try testing.expectEqual(@as(usize, 0), countKind(buf, .hunk_header));
    try testing.expectEqual(@as(usize, 0), countKind(buf, .line));
    try testing.expectEqual(std.meta.Tag(VersionContentState).loading, std.meta.activeTag(buf.rows[1].status_placeholder.new.?));
    try testing.expectEqual(@as(usize, 1), countKind(buf, .comment));
    for (buf.rows) |row| if (row == .disclosure and row.disclosure.kind == .opposite_version) {
        try testing.expectEqual(@as(usize, 1), row.disclosure.count);
    };
}

test "whole_file treats empty text content as a complete zero-Line File" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\diff --git a/empty.txt b/empty.txt
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/empty.txt
        \\
    ;
    const diff = try parse(a, raw);
    const blobs = [_]model.FileBlob{.{ .new = "" }};
    const buf = try buildWithComments(a, diff, .unified, &.{}, .{ .whole_file = true, .blobs = &blobs });

    try testing.expectEqual(@as(usize, 1), countKind(buf, .file_header));
    try testing.expectEqual(@as(usize, 0), countKind(buf, .hunk_header));
    try testing.expectEqual(@as(usize, 0), countKind(buf, .line));
    try testing.expectEqual(std.meta.Tag(VersionContentState).empty, std.meta.activeTag(buf.rows[1].status_placeholder.new.?));
}

test "whole_file anchors bind only to hunk lines, never blob gaps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, whole_file_diff);
    const blobs = [_]model.FileBlob{.{ .new = whole_file_blob }};

    // A comment on new line 1 (a blob gap) must not attach; one on new line 3
    // (the added "CHANGED", a real Hunk line) must.
    const on_gap = [_]Comment{.{ .id = 1, .author = "Ada", .body = "gap?", .anchor = .{ .path = "a.txt", .to = 1 } }};
    const gap_threads = try bbr.review.thread.build(a, &on_gap);
    const gap_buf = try buildWithComments(a, diff, .unified, gap_threads, .{ .whole_file = true, .blobs = &blobs });
    try testing.expectEqual(@as(usize, 0), countKind(gap_buf, .comment));

    const on_hunk = [_]Comment{.{ .id = 1, .author = "Ada", .body = "here", .anchor = .{ .path = "a.txt", .to = 3 } }};
    const hunk_threads = try bbr.review.thread.build(a, &on_hunk);
    const hunk_buf = try buildWithComments(a, diff, .unified, hunk_threads, .{ .whole_file = true, .blobs = &blobs });
    try testing.expectEqual(@as(usize, 1), countKind(hunk_buf, .comment));
}

test "an inline thread anchored to a missing current line is not lost silently" {
    // Anchored to new line 999 (not in the diff) but marked current → it simply
    // doesn't attach anywhere. This documents the known gap (Bitbucket would
    // normally mark such a comment outdated); guard so the count stays 0.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "ghost", .anchor = .{ .path = "a.txt", .to = 999 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .unified, threads, .{});
    try testing.expectEqual(@as(usize, 0), countKind(buf, .comment));
}

test "a multi-line body emits one row per visual line, sharing one owner, is_first on the header only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    // A 3-line comment body and a 2-line pending Draft, both anchored on new line 2.
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "line one\nline two\nline three", .anchor = .{ .path = "a.txt", .to = 2 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 1, .kind = .comment, .body = "draft a\ndraft b", .anchor = .{ .path = "a.txt", .to = 2, .commit = "c0" } },
    };
    const buf = try buildWithComments(a, diff, .unified, threads, .{ .drafts = &drafts });

    // Three comment rows, all pointing at the same Comment; is_first only first.
    var comment_rows: usize = 0;
    var first_rows: usize = 0;
    for (buf.rows) |r| {
        if (r != .comment) continue;
        comment_rows += 1;
        try testing.expectEqual(&comments[0], r.comment.commentItem());
        if (r.comment.part == .header) {
            first_rows += 1;
            try testing.expectEqualStrings("Ada", r.comment.text());
        }
    }
    try testing.expectEqual(@as(usize, 3), comment_rows);
    try testing.expectEqual(@as(usize, 1), first_rows);

    // Two draft rows for the 2-line body; only the header is_first.
    var draft_rows: usize = 0;
    var draft_first: usize = 0;
    for (buf.rows) |r| {
        if (r != .draft) continue;
        draft_rows += 1;
        if (r.draft.part == .header) {
            draft_first += 1;
            try testing.expectEqualStrings("✎ draft", r.draft.text());
        }
    }
    try testing.expectEqual(@as(usize, 3), draft_rows);
    try testing.expectEqual(@as(usize, 1), draft_first);
}

test "a trailing newline does not emit a spurious blank last row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diff = try parse(a, anchor_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "solo\n", .anchor = .{ .path = "a.txt", .to = 2 } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const buf = try buildWithComments(a, diff, .unified, threads, .{});
    // "solo\n" trims to one line, not two.
    try testing.expectEqual(@as(usize, 1), countKind(buf, .comment));
}

test "Line decoration selects old Spans for removed and new Spans for added and context Lines" {
    const old_spans = [_]decoration.Span{.{ .line = 4, .start = 0, .end = 3, .capture = decoration.Capture.init(1, "old.capture") }};
    const new_spans = [_]decoration.Span{
        .{ .line = 7, .start = 0, .end = 3, .capture = decoration.Capture.init(2, "new.added") },
        .{ .line = 8, .start = 0, .end = 3, .capture = decoration.Capture.init(3, "new.context") },
    };
    const highlights = [_]bbr.highlight.highlighter.FileHighlights{.{
        .old = .{ .spans = &old_spans },
        .new = .{ .spans = &new_spans },
    }};

    const removed: model.Line = .{ .old_no = 4, .new_no = 0, .kind = .removed, .text = "old" };
    const added: model.Line = .{ .old_no = 0, .new_no = 7, .kind = .added, .text = "new" };
    const context: model.Line = .{ .old_no = 6, .new_no = 8, .kind = .context, .text = "ctx" };
    var cursors = SpanCursors.init(&highlights, 0);
    try testing.expectEqual(@as(u16, 1), cursors.lineSpans(removed)[0].capture.id);
    try testing.expectEqual(@as(u16, 2), cursors.lineSpans(added)[0].capture.id);
    try testing.expectEqual(@as(u16, 3), cursors.lineSpans(context)[0].capture.id);
}

test "an incompatible blob Span leaves only that diff Line plain" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const line: model.Line = .{ .old_no = 0, .new_no = 52, .kind = .added, .text = "short" };
    const incompatible = [_]decoration.Span{.{
        .line = 52,
        .start = 5,
        .end = 6,
        .capture = decoration.Capture.init(0, "punctuation.bracket"),
    }};

    const row = try decoratedLine(arena.allocator(), &line, &incompatible, &.{});
    try testing.expectEqual(@as(usize, 1), row.decoration.runs.len);
    try testing.expect(row.decoration.runs[0].capture == null);
    try testing.expectEqualStrings("short", row.decoration.runs[0].text);
}

test "a moved local Draft is woven at its projected Anchor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    const drafts = [_]Draft{.{
        .local_id = 7,
        .kind = .comment,
        .target = .local,
        .body = "moved note",
        .anchor = .{ .path = "a.txt", .to = 2, .commit = "old" },
    }};
    const projections = [_]anchor_projection.ProjectionEntry{.{
        .temp_id = 7,
        .resolution = .{ .resolved = .{
            .state = .moved,
            .anchor = .{ .path = "a.txt", .to = 1, .commit = "old" },
        } },
    }};

    const buf = try buildWithComments(a, diff, .unified, &.{}, .{
        .drafts = &drafts,
        .anchor_projections = &projections,
    });
    for (buf.rows, 0..) |row, index| if (row == .draft and row.draft.part == .header) {
        try testing.expect(buf.rows[index - 1] == .line);
        try testing.expectEqual(@as(?u32, 1), buf.rows[index - 1].line.line.newNo());
    };
}

test "an outdated local Draft remains visible with its authored snapshot" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    const drafts = [_]Draft{.{
        .local_id = 8,
        .kind = .comment,
        .target = .local,
        .body = "stale note",
        .anchor = .{ .path = "a.txt", .to = 2, .commit = "old" },
        .snapshot = .{ .text = "keep\nold\nnew", .selection_start = 2, .selection_len = 1 },
    }};
    const projections = [_]anchor_projection.ProjectionEntry{.{
        .temp_id = 8,
        .resolution = .{ .resolved = .{
            .state = .outdated,
            .anchor = drafts[0].anchor.?,
        } },
    }};

    const buf = try buildWithComments(a, diff, .unified, &.{}, .{
        .drafts = &drafts,
        .anchor_projections = &projections,
        .expanded_disclosures = &.{.{ .outdated_file = &diff.files[0] }},
    });
    try testing.expectEqual(@as(usize, 3), countKind(buf, .snapshot));
    try testing.expectEqual(@as(usize, 1), countKind(buf, .draft));
    var saw_outdated = false;
    var saw_selected = false;
    for (buf.rows) |row| switch (row) {
        .disclosure => |disclosure| if (disclosure.kind == .outdated) {
            saw_outdated = true;
            try testing.expectEqualStrings("a.txt", disclosure.path);
        },
        .snapshot => |snapshot| if (snapshot.selected) {
            saw_selected = true;
            try testing.expectEqualStrings("new", snapshot.line);
        },
        else => {},
    };
    try testing.expect(saw_outdated and saw_selected);
}

test "a local Draft with unavailable Git evidence remains visible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, anchor_diff);
    const drafts = [_]Draft{.{
        .local_id = 9,
        .kind = .comment,
        .target = .local,
        .body = "cannot resolve",
        .anchor = .{ .path = "missing.txt", .to = 2, .commit = "missing" },
        .snapshot = .{ .text = "remembered", .selection_start = 0, .selection_len = 1 },
    }};
    const projections = [_]anchor_projection.ProjectionEntry{.{ .temp_id = 9, .resolution = .unavailable }};

    const buf = try buildWithComments(a, diff, .unified, &.{}, .{
        .drafts = &drafts,
        .anchor_projections = &projections,
    });
    try testing.expectEqual(@as(usize, 1), countKind(buf, .snapshot));
    try testing.expectEqual(@as(usize, 1), countKind(buf, .draft));
    var saw_unavailable = false;
    for (buf.rows) |row| {
        if (row == .section and row.section.kind == .unavailable) saw_unavailable = true;
    }
    try testing.expect(saw_unavailable);
}

test "single-file scope does not leak another File's outdated local Draft" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, two_file_diff);
    const drafts = [_]Draft{.{
        .local_id = 10,
        .kind = .comment,
        .target = .local,
        .body = "belongs to b",
        .anchor = .{ .path = "b.txt", .to = 5, .commit = "old" },
    }};
    const projections = [_]anchor_projection.ProjectionEntry{.{
        .temp_id = 10,
        .resolution = .{ .resolved = .{ .state = .outdated, .anchor = drafts[0].anchor.? } },
    }};

    const buf = try buildWithComments(a, diff, .unified, &.{}, .{
        .drafts = &drafts,
        .anchor_projections = &projections,
        .only_file = 0,
    });
    try testing.expectEqual(@as(usize, 0), countKind(buf, .draft));
    try testing.expectEqual(@as(usize, 0), countKind(buf, .section));
}

test "ScopeProjection places each root and Replies once and tallies roots per File" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, two_file_diff);
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "file root", .scope = .{ .file = .{ .path = "a.txt", .source_commit = "abc" } } },
        .{ .id = 2, .parent_id = 1, .author = "Bo", .body = "file reply", .scope = null },
        .{ .id = 3, .author = "Cy", .body = "line root", .scope = .{ .@"inline" = .{ .path = "a.txt", .to = 1 } } },
    };
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{
        .{ .local_id = 10, .kind = .comment, .body = "file draft", .scope = .{ .file = .{ .path = "a.txt", .source_commit = "abc" } } },
        .{ .local_id = 11, .kind = .comment, .body = "draft reply", .parent = .{ .draft = 10 }, .scope = null },
    };

    for ([_]Layout{ .unified, .side_by_side }) |layout| {
        const buf = try buildWithComments(a, diff, layout, threads, .{ .drafts = &drafts, .only_file = 0 });
        try testing.expectEqual(@as(usize, 2), buf.file_tallies[0].comments);
        try testing.expectEqual(@as(usize, 1), buf.file_tallies[0].drafts);
        try testing.expectEqual(@as(usize, 0), buf.file_tallies[1].comments);
        try testing.expect(buf.rows[0] == .file_header);
        try testing.expect(buf.rows[1] == .comment and buf.rows[1].comment.commentItem().id == 1);
        try testing.expect(buf.rows[4] == .comment and buf.rows[4].comment.commentItem().id == 2 and buf.rows[4].comment.part == .header);
        try testing.expect(buf.rows[7] == .draft and buf.rows[7].draft.draftItem().local_id == 10 and buf.rows[7].draft.part == .header);
        try testing.expect(buf.rows[10] == .draft and buf.rows[10].draft.draftItem().local_id == 11 and buf.rows[10].draft.part == .header);
        var roots: usize = 0;
        var replies: usize = 0;
        for (buf.rows) |row| switch (row) {
            .comment => |value| if (value.part == .header) {
                if (value.commentItem().id == 1 or value.commentItem().id == 3) roots += 1;
                if (value.commentItem().id == 2) replies += 1;
            },
            else => {},
        };
        try testing.expectEqual(@as(usize, 2), roots);
        try testing.expectEqual(@as(usize, 1), replies);
    }
}

test "scope fallbacks distinguish unmatched outdated from unavailable and do not leak into isolate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diff = try parse(a, two_file_diff);
    const comments = [_]Comment{.{
        .id = 20,
        .author = "Ada",
        .body = "removed file",
        .scope = .{ .file = .{ .path = "gone.txt", .source_commit = "old" } },
        .state = .outdated,
    }};
    const threads = try bbr.review.thread.build(a, &comments);
    const drafts = [_]Draft{.{
        .local_id = 21,
        .kind = .comment,
        .body = "no evidence",
        .scope = .{ .file = .{ .path = "unknown.txt", .source_commit = "missing" } },
    }};
    const projections = [_]anchor_projection.ScopeProjectionEntry{.{ .temp_id = 21, .resolution = .unavailable }};
    const all = try buildWithComments(a, diff, .unified, threads, .{ .drafts = &drafts, .scope_projections = &projections });
    var saw_outdated = false;
    var saw_unavailable = false;
    for (all.rows) |row| {
        if (row == .disclosure and row.disclosure.kind == .outdated) {
            if (row.disclosure.path.len == 0) saw_outdated = true;
        } else if (row == .section and row.section.kind == .unavailable) {
            saw_unavailable = true;
        }
    }
    try testing.expect(saw_outdated and saw_unavailable);
    try testing.expectEqual(@as(usize, 0), countKind(all, .comment));

    const isolated = try buildWithComments(a, diff, .unified, threads, .{ .drafts = &drafts, .scope_projections = &projections, .only_file = 0 });
    try testing.expectEqual(@as(usize, 0), countKind(isolated, .comment));
    try testing.expectEqual(@as(usize, 0), countKind(isolated, .draft));
}

test "M21 kernel Buffer Candidates include hidden semantic content and one shared context identity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const diff = try parse(allocator,
        \\diff --git a/a.zig b/a.zig
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -1,3 +1,3 @@
        \\ same
        \\-old
        \\+new
        \\ tail
    );
    const comments = [_]Comment{
        .{ .id = 1, .author = "Ada", .body = "hidden **review** body", .resolved = true },
        .{ .id = 2, .author = "Ada", .body = "generated ghost", .deleted = true },
    };
    const threads = try bbr.review.thread.build(allocator, &comments);
    const candidates = try buildSearchCandidates(allocator, .{
        .diff = diff,
        .threads = threads,
        .mention_names = &.{},
        .session_epoch = 9,
        .layout = .side_by_side,
        .scope = .hunks,
        .only_file = null,
        .drafts = &.{},
        .scope_projections = &.{},
    });

    var same_count: usize = 0;
    var saw_body = false;
    var saw_deleted = false;
    for (candidates) |candidate| {
        if (std.mem.eql(u8, candidate.text, "same")) same_count += 1;
        if (std.mem.eql(u8, candidate.text, "hidden review body")) saw_body = true;
        if (std.mem.indexOf(u8, candidate.text, "ghost") != null) saw_deleted = true;
        try testing.expectEqual(@as(u64, 9), candidate.session_epoch);
    }
    try testing.expectEqual(@as(usize, 1), same_count);
    try testing.expect(saw_body);
    try testing.expect(!saw_deleted);
}

test "M21 kernel Buffer Candidate corpus follows Layout Scope and File isolation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const diff = try parse(allocator, two_file_diff);
    const blobs = [_]model.FileBlob{
        .{ .old = "before\nkeep\nold\nafter\n", .new = "before\nkeep\nnew\nafter\n" },
        .{ .old = "one\ntwo\nthree\nfour\nctx\n", .new = "one\ntwo\nthree\nfour\nctx\nextra\n" },
    };
    const scopes = [_]SearchCandidateScope{
        .hunks,
        .{ .whole_file = .{ .selected_version = .new, .blobs = &blobs } },
    };
    for ([_]Layout{ .unified, .side_by_side }) |layout| for (scopes) |scope| for ([_]?usize{ null, 0 }) |only_file| {
        const candidates = try buildSearchCandidates(allocator, .{
            .diff = diff,
            .threads = &.{},
            .mention_names = &.{},
            .session_epoch = 1,
            .layout = layout,
            .scope = scope,
            .only_file = only_file,
            .drafts = &.{},
            .scope_projections = &.{},
        });
        try testing.expect(candidates.len > 0);
        var saw_second_file = false;
        var shared_keep_count: usize = 0;
        var saw_whole_file_gap = false;
        for (candidates) |candidate| switch (candidate.location) {
            .source => |source| {
                saw_second_file = saw_second_file or source.file_index == 1;
                if (source.file_index == 0 and std.mem.eql(u8, candidate.text, "keep")) shared_keep_count += 1;
                if (source.file_index == 0 and std.mem.eql(u8, candidate.text, "after")) saw_whole_file_gap = true;
                if (only_file) |index| try testing.expectEqual(index, source.file_index);
            },
            .review_body => return error.UnexpectedReviewBody,
        };
        try testing.expectEqual(@as(usize, 1), shared_keep_count);
        try testing.expectEqual(only_file == null, saw_second_file);
        try testing.expectEqual(scope == .whole_file, saw_whole_file_gap);
    };
}

test "the search candidate key changes with each input that the candidates read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const diff = try parse(arena.allocator(), two_file_diff);
    const anchored: Draft = .{ .local_id = 1, .kind = .comment, .scope = .{ .@"inline" = .{ .path = "a.zig", .to = 1 } }, .body = "root" };
    const reply: Draft = .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "reply" };
    const drafts = [_]Draft{ anchored, reply };
    const blobs = [_]model.FileBlob{ .{ .new = "one\n" }, .{} };
    const base: SearchCandidateInputs = .{
        .diff = diff,
        .threads = &.{},
        .mention_names = &.{},
        .session_epoch = 1,
        .layout = .unified,
        .scope = .{ .whole_file = .{ .selected_version = .new, .blobs = &blobs } },
        .only_file = null,
        .drafts = &drafts,
        .scope_projections = &.{},
    };
    const key = try base.key(arena.allocator());

    var same = base;
    const copied = [_]Draft{ anchored, reply };
    same.drafts = &copied;
    try testing.expect(key.eql(try same.key(arena.allocator())));

    var changed = base;
    changed.session_epoch = 2;
    try testing.expect(!key.eql(try changed.key(arena.allocator())));

    const reparented = [_]Draft{ anchored, .{ .local_id = 2, .kind = .comment, .parent = .{ .comment = 1 }, .body = "reply" } };
    changed = base;
    changed.drafts = &reparented;
    try testing.expect(!key.eql(try changed.key(arena.allocator())));

    const submitting = [_]Draft{ anchored, .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "reply", .state = .submitting } };
    changed = base;
    changed.drafts = &submitting;
    try testing.expect(!key.eql(try changed.key(arena.allocator())));

    const evicted = [_]model.FileBlob{ .{}, .{} };
    changed = base;
    changed.scope = .{ .whole_file = .{ .selected_version = .new, .blobs = &evicted } };
    try testing.expect(!key.eql(try changed.key(arena.allocator())));

    var hunks = base;
    hunks.scope = .hunks;
    try testing.expect(!key.eql(try hunks.key(arena.allocator())));
}
