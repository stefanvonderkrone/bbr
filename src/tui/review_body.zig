//! Pure, width-independent interpretation of authored review Markdown.

const std = @import("std");
const terminal_text = @import("terminal_text.zig");
const emoji = @import("emoji.zig");
const CellMetrics = @import("cell_metrics.zig").CellMetrics;

/// Session-owned account IDs and their display labels, including the leading @.
/// The storage is const, so no write through a published Session compiles.
pub const MentionNames = std.StaticStringMap([]const u8);
/// One account ID and its display label, the input of `MentionNames.init`.
pub const MentionName = struct { []const u8, []const u8 };

test "mentions resolve prose and link labels without changing authored bytes or code" {
    const a = std.testing.allocator;
    const names = try MentionNames.init(&[_]MentionName{.{ "000000000000000000000042", "@Ada von der Lovelace" }}, a);
    defer names.deinit(a);
    const token = "@{000000000000000000000042}";
    const raw = "# **" ++ token ++ "**\n\n> " ++ token ++ "\n\n- [" ++ token ++ "](url/" ++ token ++ ")\n\n| Who |\n| --- |\n| " ++ token ++ " |\n\n\\" ++ token ++ " `" ++ token ++ "` @{missing} @{} @{bad id}\n\n```\n" ++ token ++ "\n```\n\n    " ++ token ++ "\n\n```suggestion\n" ++ token ++ "\n```";
    const body = try ReviewBody.parseWithMentions(a, try terminal_text.sanitize(a, raw), &names);
    defer freeBlocks(a, body.blocks);
    var count: usize = 0;
    for (body.blocks) |block| for (block.spans) |span| {
        try std.testing.expectEqual(span.mention.len > 0, span.marks.mention);
        if (span.mention.len == 0) continue;
        if (std.mem.eql(u8, span.mention, "missing")) {
            try std.testing.expectEqualStrings("@{missing}", span.text);
        } else {
            count += 1;
            try std.testing.expectEqualStrings("@Ada von der Lovelace", span.text);
            try std.testing.expectEqualStrings(token, raw[span.source.start..span.source.end]);
            try std.testing.expect(block.kind != .code and block.kind != .suggestion);
            try std.testing.expect(!span.marks.inline_code and !span.marks.link_destination);
        }
    };
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqualStrings(raw, body.text.visible);
}

test "emoji metadata belongs to its catalog emoji and leaves unsupported text literal" {
    const a = std.testing.allocator;
    const examples = [_]struct { raw: []const u8, converted: bool }{
        .{ .raw = ":pray:{: data-emoji-id='1f64f' data-emoji-text='🙏' }", .converted = true },
        .{ .raw = ":pray:{: data-emoji-id='1F64F' }", .converted = true },
        .{ .raw = ":pray:{: data-emoji-text=\"🙏\" data-emoji-id=\"1f64f\" }", .converted = true },
        .{ .raw = ":thumbsup::skin-tone-2:{: data-emoji-id='1f44d-1f3fb' data-emoji-text='👍🏻' }", .converted = true },
        .{ .raw = ":pray:{: data-emoji-id='custom' data-emoji-text='🙏' }", .converted = false },
        .{ .raw = ":pray:{: data-emoji-id='1f64f' data-emoji-text='😷' }", .converted = false },
        .{ .raw = ":pray:{: data-emoji-id='1f637' }", .converted = false },
        .{ .raw = ":pray:{: data-emoji-text='🙏' }", .converted = false },
        .{ .raw = ":pray:{: data-emoji-id='1f64f' extra='x' }", .converted = false },
        .{ .raw = ":pray:{: data-emoji-id='1f64f' data-emoji-id='1f64f' }", .converted = false },
        .{ .raw = ":pray:{: data-emoji-id='1f64f }", .converted = false },
        .{ .raw = ":pray:{: data-emoji-id='1f64f'", .converted = false },
        .{ .raw = ":pray:{: data-emoji-id='1f64f'\n}", .converted = false },
        .{ .raw = ":pray: {: data-emoji-id='1f64f' }", .converted = false },
    };
    for (examples) |example| {
        const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, example.raw));
        defer freeBlocks(a, body.blocks);
        const span = body.blocks[0].spans[0];
        try std.testing.expectEqual(if (example.converted) example.raw.len else @as(usize, 6), span.source.end);
        try std.testing.expectEqualStrings(example.raw, body.text.visible);
        if (example.converted) try std.testing.expectEqual(@as(usize, 1), body.blocks[0].spans.len);
    }
    for ([_][]const u8{
        "`:pray:{: data-emoji-id='1f64f' }`",
        "\\:pray:{: data-emoji-id='1f64f' }",
        "```\n:pray:{: data-emoji-id='1f64f' }\n```",
        "    :pray:{: data-emoji-id='1f64f' }",
        "```suggestion\n:pray:{: data-emoji-id='1f64f' }\n```",
        "[label](url/:pray:{:data-emoji-id='1f64f'})",
        ":unknown:{: data-emoji-id='1f64f' }",
        "text{: data-emoji-id='1f64f' }",
    }) |raw| {
        const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
        defer freeBlocks(a, body.blocks);
        for (body.blocks) |block| for (block.spans) |span| try std.testing.expectEqual(@as(usize, 0), span.emoji.len);
    }
}

test "mention and emoji metadata parsing releases partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            const names = try MentionNames.init(&[_]MentionName{.{ "id", "@Ada" }}, a);
            defer names.deinit(a);
            const body = try ReviewBody.parseWithMentions(a, try terminal_text.sanitize(a, "**@{id}** :pray:{: data-emoji-id='1f64f' data-emoji-text='🙏' }\n\n| Who |\n| --- |\n| [@{id}][user] |\n\n[user]: /account"), &names);
            defer freeBlocks(a, body.blocks);
        }
    }.run, .{});
}

test "M23 highlighting keeps only the first fence information token" {
    const body = try ReviewBody.parse(std.testing.allocator, try terminal_text.sanitize(std.testing.allocator, "```TS extra\nconst a = 1;\n```\n\n> ~~~javascript extra\n> let b = 2;\n> ~~~"));
    defer freeBlocks(std.testing.allocator, body.blocks);
    try std.testing.expectEqualStrings("TS", body.blocks[0].fence_identifier);
    try std.testing.expectEqualStrings("javascript", body.blocks[2].fence_identifier);
    // VT and FF are filtered before Markdown reads the fence.
    const text = try terminal_text.sanitize(std.testing.allocator, "```\x0bTS\x0cextra\nx\n```");
    defer text.deinit(std.testing.allocator);
    const whitespace = try ReviewBody.parse(std.testing.allocator, text);
    defer freeBlocks(std.testing.allocator, whitespace.blocks);
    try std.testing.expectEqualStrings("TSextra", whitespace.blocks[0].fence_identifier);
}

test "M23 emoji converts fixture sequences with emoji-style symbols through shared prose rules" {
    const raw = "## **:heart: :one: :flag_gb: :woman_technologist::skin-tone-2:**\n\n- :mask:\n\n> [:thumbsup::skin-tone-2:](url/:mask:)\n\n| :white_check_mark: |\n| --- |\n| :mask: |";
    const body = try ReviewBody.parse(std.testing.allocator, try terminal_text.sanitize(std.testing.allocator, raw));
    defer freeBlocks(std.testing.allocator, body.blocks);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (body.blocks) |block| for (block.spans) |span| {
        if (!span.hidden and !span.generated) try text.appendSlice(std.testing.allocator, span.text);
    };
    try std.testing.expectEqualStrings("❤️ 1️⃣ 🇬🇧 👩🏻‍💻😷👍🏻url/:mask:✅😷", text.items);
    try std.testing.expectEqualStrings(raw, body.text.visible);
}

test "M23 emoji every pinned fixture entry and variation keeps exact catalog bytes and source ownership" {
    const Entry = struct {
        shortName: []const u8,
        fallback: []const u8,
        skinVariations: []const @This() = &.{},

        fn check(self: @This()) !void {
            const body = try ReviewBody.parse(std.testing.allocator, try terminal_text.sanitize(std.testing.allocator, self.shortName));
            defer freeBlocks(std.testing.allocator, body.blocks);
            try std.testing.expectEqual(@as(usize, 1), body.blocks.len);
            try std.testing.expectEqual(@as(usize, 1), body.blocks[0].spans.len);
            const span = body.blocks[0].spans[0];
            const converted = emoji.at(self.shortName).?;
            try std.testing.expectEqualStrings(self.fallback, converted.fallback);
            try std.testing.expectEqualStrings(converted.text, span.text);
            try std.testing.expectEqualStrings(self.shortName, span.emoji);
            try std.testing.expectEqual(SourceRange{ .start = 0, .end = self.shortName.len }, span.source);
            for (self.skinVariations) |variation| try variation.check();
        }
    };
    const fixture = try std.json.parseFromSlice(struct { emojis: []const Entry }, std.testing.allocator, @embedFile("emoji-fixture/service-data-standard.json"), .{ .ignore_unknown_fields = true });
    defer fixture.deinit();
    for (fixture.value.emojis) |entry| try entry.check();
}

test "M23 emoji keeps escapes unknown names aliases ASCII and code literal" {
    const raw = "\\:mask: :MASK: :Mask: :unknown: :+1: :thumbs_up: :gb: (y) :-) :white\\_check_mark: `:mask:` [label](dest/:mask: \"title :mask:\")\n\n```\n:mask:\n```\n\n    :mask:\n\n```suggestion\n:mask:\n```";
    const body = try ReviewBody.parse(std.testing.allocator, try terminal_text.sanitize(std.testing.allocator, raw));
    defer freeBlocks(std.testing.allocator, body.blocks);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (body.blocks) |block| for (block.spans) |span| {
        try std.testing.expectEqual(@as(usize, 0), span.emoji.len);
        if (!span.hidden and !span.generated) try text.appendSlice(std.testing.allocator, span.text);
    };
    try std.testing.expectEqualStrings(":mask: :MASK: :Mask: :unknown: :+1: :thumbs_up: :gb: (y) :-) :white_check_mark: :mask: labeldest/:mask:\"title :mask:\":mask:\n:mask:\n:mask:\n", text.items);
}

pub const SourceRange = struct {
    start: usize,
    end: usize,
};

pub const Marks = packed struct {
    emphasis: bool = false,
    strong: bool = false,
    inline_code: bool = false,
    strikethrough: bool = false,
    link_label: bool = false,
    link_destination: bool = false,
    link_title: bool = false,
    heading_marker: bool = false,
    divider: bool = false,
    mention: bool = false,
};

pub const LinkTarget = struct {
    destination: []const u8,
    /// Authored link-use offset, shared by its label and destination spans.
    start: usize,
};

pub const Span = struct {
    text: []const u8,
    source: SourceRange,
    marks: Marks = .{},
    link: ?LinkTarget = null,
    /// Hidden syntax keeps exact authored ownership but supplies no semantic text.
    hidden: bool = false,
    /// Strikethrough syntax can be restored by a terminal without that attribute.
    strike_delimiter: bool = false,
    hard_break: bool = false,
    join: bool = false,
    generated: bool = false,
    boundary: bool = false,
    /// One indivisible conversion with an exact authored matching alternative.
    emoji: []const u8 = "",
    /// The account ID inside an authored @{ID} mention. Code never has one.
    mention: []const u8 = "",
    destination_brackets: bool = true,
    /// Reference text retains definition bytes apart from visible-use coordinates.
    definition_source: ?SourceRange = null,
    required_definition: ?SourceRange = null,
};

pub const BlockKind = union(enum) {
    table: TableRow,
    paragraph,
    heading: u3,
    suggestion,
    code,
    literal,
    spacer,
};

pub const Alignment = enum { left, center, right };
pub const TableCell = struct { spans: SourceRange, alignment: Alignment };
pub const TableRow = struct {
    header: SourceRange,
    cells: []const TableCell,
};

pub const Block = struct {
    kind: BlockKind,
    source: SourceRange,
    spans: []const Span = &.{},
    hidden_line: ?SourceRange = null,
    fences: ?[2]SourceRange = null,
    quotes: usize = 0,
    indent: usize = 0,
    outer_indent: usize = 0,
    quote_path: []const u8 = "",
    marker: ?ListMarker = null,
    marker_padding: usize = 0,
    marker_group: ?usize = null,
    indent_alignment: ?ListAlignment = null,
    outer_alignment: ?ListAlignment = null,
    fence_identifier: []const u8 = "",
};

pub const ListMarker = union(enum) { bullet, number: usize };
const ListAlignment = struct { group: usize, width: usize };
const ListState = struct {
    marker: ListMarker,
    group: usize,

    fn alignment(self: ListState) ?ListAlignment {
        return if (self.marker == .number) .{ .group = self.group, .width = markerWidth(self.marker) } else null;
    }
};

pub const ReviewBody = struct {
    /// Borrowed. `text.raw` is the authored Review storage, byte for byte.
    /// Every Block, Span, and row range is an offset in `text.visible`.
    text: terminal_text.Sanitized,
    blocks: []const Block,

    pub fn parseWithMentions(allocator: std.mem.Allocator, text: terminal_text.Sanitized, names: *const MentionNames) !ReviewBody {
        const body = try parse(allocator, text);
        body.applyMentionNames(names);
        return body;
    }

    /// Labels borrow Session storage. Authored ranges and source never change.
    pub fn applyMentionNames(self: ReviewBody, names: *const MentionNames) void {
        if (names.keys().len == 0) return;
        for (self.blocks) |block| for (@constCast(block.spans)) |*span| {
            if (span.mention.len == 0) continue;
            if (names.get(span.mention)) |label| if (label.len > 0) {
                span.text = label;
            };
        };
    }

    pub fn parse(allocator: std.mem.Allocator, text: terminal_text.Sanitized) !ReviewBody {
        const source = text.visible;
        const first = try parseBlocks(allocator, text, &.{});
        var definitions: std.ArrayList(Definition) = .empty;
        defer definitions.deinit(allocator);
        errdefer freeBlocks(allocator, first.blocks);
        for (first.blocks) |block| {
            if (block.kind != .literal or block.spans.len != 1) continue;
            const span = block.spans[0];
            const line = nextLine(source, span.source.start);
            if (readDefinition(source, span.source.start, span.source.start + line.text.len)) |definition| {
                var value = definition;
                value.line = block.source;
                try definitions.append(allocator, value);
            }
        }
        if (definitions.items.len == 0) return first;
        var references: ReferenceDefinitions = .{ .items = definitions.items };
        defer references.index.deinit(allocator);
        for (references.items, 0..) |definition, ordinal| {
            const entry = try references.index.getOrPut(allocator, definition.name);
            if (!entry.found_existing) entry.value_ptr.* = ordinal;
        }
        const resolved = try parseBlocks(allocator, text, &references);
        freeBlocks(allocator, first.blocks);
        return resolved;
    }

    fn parseBlocks(allocator: std.mem.Allocator, text: terminal_text.Sanitized, references: *const ReferenceDefinitions) !ReviewBody {
        const source = text.visible;
        var blocks: std.ArrayList(Block) = .empty;
        errdefer {
            for (blocks.items) |block| freeBlock(allocator, block);
            blocks.deinit(allocator);
        }
        var pos: usize = 0;
        var pending_spacer: ?SourceRange = null;
        var spacer_quotes: usize = 0;
        var spacer_outer_indent: usize = 0;
        var spacer_outer_alignment: ?ListAlignment = null;
        var spacer_quote_path: []const u8 = "";
        var after_table = false;
        var containers: Containers = .{};
        defer containers.lists.deinit(allocator);
        while (pos < source.len) {
            const line = nextLine(source, pos);
            const context = containers.quoteContext(line.text);
            const quote = context.prefix;
            if (isBlank(line.text[quote.bytes..])) {
                if (quote.levels > 0 and blocks.items.len == 0) {
                    try blocks.append(allocator, .{ .kind = .paragraph, .source = .{ .start = pos, .end = line.next }, .quotes = quote.levels, .quote_path = line.text[0..quote.bytes] });
                    pos = line.next;
                    continue;
                }
                if (pending_spacer == null) {
                    spacer_quotes = quote.levels;
                    spacer_quote_path = line.text[0..quote.bytes];
                    const base = context.leading_spaces / 4;
                    spacer_outer_indent = if (base > 0) (base - 1) * 2 + markerWidth(containers.lists.items[base - 1].marker) else 0;
                    spacer_outer_alignment = if (base > 0) containers.lists.items[base - 1].alignment() else null;
                }
                if (pending_spacer) |*range| range.end = line.next else pending_spacer = .{ .start = pos, .end = line.next };
                pos = line.next;
                continue;
            }
            const after_blank = pending_spacer != null;
            const table_boundary = after_table;
            after_table = false;
            if (blocks.items.len > 0) if (pending_spacer) |range| {
                try blocks.append(allocator, .{ .kind = .spacer, .source = range, .quotes = spacer_quotes, .outer_indent = spacer_outer_indent, .outer_alignment = spacer_outer_alignment, .quote_path = spacer_quote_path });
            };
            pending_spacer = null;

            if (try tableStart(allocator, source, pos)) |table| {
                defer allocator.free(table.alignments);
                var scan = pos;
                while (scan < source.len) {
                    if (scan == table.separator.start) {
                        scan = table.separator.end;
                        continue;
                    }
                    const candidate = nextLine(source, scan);
                    if (isBlank(candidate.text) or tableBoundary(source, scan)) break;
                    const block = try tableBlock(allocator, source, scan, table, references);
                    errdefer freeBlock(allocator, block);
                    try blocks.append(allocator, block);
                    scan = candidate.next;
                }
                pos = scan;
                after_table = true;
                continue;
            }

            if (try containers.read(allocator, line.text, after_blank or table_boundary or blocks.items.len == 0, blocks.items.len)) |container| {
                const block = try containerBlock(allocator, source, pos, container, references);
                errdefer allocator.free(block.spans);
                try blocks.append(allocator, block);
                if (block.marker_group) |group| {
                    const first = &blocks.items[group];
                    first.marker_padding = @max(first.marker_padding, markerWidth(block.marker.?) -| markerWidth(first.marker.?));
                }
                pos = block.source.end;
                continue;
            }

            if (fenceOpen(line.text)) |fence| {
                const start = pos;
                const content_start = line.next;
                var scan = line.next;
                while (scan < source.len) {
                    const candidate = nextLine(source, scan);
                    if (fence.closes(candidate.text)) {
                        const spans = try codeSpans(allocator, source, content_start, scan, fence.indent);
                        errdefer allocator.free(spans);
                        try blocks.append(allocator, .{ .kind = if (fence.suggestion) .suggestion else .code, .source = .{ .start = start, .end = candidate.next }, .spans = spans, .fence_identifier = fence.identifier, .fences = .{ .{ .start = start, .end = content_start }, .{ .start = scan, .end = candidate.next } } });
                        pos = candidate.next;
                        break;
                    }
                    scan = candidate.next;
                }
                if (scan >= source.len) {
                    const spans = try codeSpans(allocator, source, content_start, source.len, fence.indent);
                    errdefer allocator.free(spans);
                    try blocks.append(allocator, .{ .kind = if (fence.suggestion) .suggestion else .code, .source = .{ .start = start, .end = source.len }, .spans = spans, .fence_identifier = fence.identifier, .fences = .{ .{ .start = start, .end = content_start }, .{ .start = source.len, .end = source.len } } });
                    pos = source.len;
                }
                continue;
            }

            if (codeIndent(line.text) != null) {
                const start = pos;
                var end = line.next;
                var scan = line.next;
                while (scan < source.len) {
                    const candidate = nextLine(source, scan);
                    if (!isBlank(candidate.text) and codeIndent(candidate.text) == null) break;
                    if (!isBlank(candidate.text)) end = candidate.next;
                    scan = candidate.next;
                }
                const spans = try codeSpans(allocator, source, start, end, null);
                errdefer allocator.free(spans);
                try blocks.append(allocator, .{ .kind = .code, .source = .{ .start = start, .end = end }, .spans = spans });
                pos = end;
                continue;
            }

            if (readDefinition(source, pos, pos + line.text.len) != null) {
                const spans = try allocator.alloc(Span, 1);
                errdefer allocator.free(spans);
                spans[0] = .{ .text = line.text, .source = .{ .start = pos, .end = pos + line.text.len } };
                try blocks.append(allocator, .{ .kind = .literal, .source = .{ .start = pos, .end = line.next }, .spans = spans });
                pos = line.next;
                continue;
            }
            const heading = headingPrefix(line.text);
            if (heading) |prefix| {
                const text_start = pos + prefix.bytes;
                const spans = try parseInline(allocator, source, text_start, pos + headingEnd(line.text, prefix.bytes), .{ .references = references });
                errdefer allocator.free(spans);
                try blocks.append(allocator, .{ .kind = .{ .heading = prefix.level }, .source = .{ .start = pos, .end = line.next }, .spans = spans });
                pos = line.next;
                continue;
            }

            const start = pos;
            var end = pos + line.text.len;
            var next = line.next;
            var underline: ?SourceRange = null;
            var level: u3 = 0;
            while (next < source.len) {
                const candidate = nextLine(source, next);
                if (quotePrefix(candidate.text).levels > 0) break;
                if (isBlank(candidate.text) or fenceOpen(candidate.text) != null or headingPrefix(candidate.text) != null or readDefinition(source, next, next + candidate.text.len) != null) break;
                if (try tableStart(allocator, source, next)) |table| {
                    allocator.free(table.alignments);
                    break;
                }
                if (setextLevel(candidate.text)) |heading_level| {
                    level = heading_level;
                    underline = .{ .start = next, .end = candidate.next };
                    next = candidate.next;
                    break;
                }
                end = next + candidate.text.len;
                next = candidate.next;
            }
            const spans = try parseInline(allocator, source, start, end, .{ .references = references });
            errdefer allocator.free(spans);
            try blocks.append(allocator, .{ .kind = if (level == 0) .paragraph else .{ .heading = level }, .source = .{ .start = start, .end = end }, .spans = spans, .hidden_line = underline });
            pos = next;
        }
        // Resolve group widths before reference-definition removal changes block indices.
        for (blocks.items, 0..) |*block, ordinal| {
            if (block.marker_group) |group| if (group != ordinal) {
                const first = blocks.items[group];
                block.marker_padding = markerWidth(first.marker.?) + first.marker_padding - markerWidth(block.marker.?);
            };
            if (block.indent_alignment) |alignment| {
                const first = blocks.items[alignment.group];
                block.indent += markerWidth(first.marker.?) + first.marker_padding - alignment.width;
            }
            if (block.outer_alignment) |alignment| {
                const first = blocks.items[alignment.group];
                block.outer_indent += markerWidth(first.marker.?) + first.marker_padding - alignment.width;
            }
            block.marker_group = null;
            block.indent_alignment = null;
            block.outer_alignment = null;
        }
        var kept: usize = 0;
        for (blocks.items) |block| {
            var used = false;
            if (block.kind == .literal and block.spans.len == 1) {
                const span = block.spans[0];
                if (readDefinition(source, span.source.start, span.source.end)) |value| if (references.find(value.name)) |definition| {
                    used = definition.used and definition.line.start == block.source.start;
                };
            }
            if (used) allocator.free(block.spans) else {
                blocks.items[kept] = block;
                kept += 1;
            }
        }
        blocks.items.len = kept;
        return .{ .text = text, .blocks = try blocks.toOwnedSlice(allocator) };
    }
};

const ExcerptSource = enum { prose, suggestion, code, none };

fn excerptSource(kind: BlockKind) ExcerptSource {
    return switch (kind) {
        .paragraph, .heading, .table => .prose,
        .suggestion => .suggestion,
        .code, .literal => .code,
        .spacer => .none,
    };
}

/// One excerpt line. Each whitespace run becomes one space, and the ends
/// carry no space.
const ExcerptLine = struct {
    const max_scalar_bytes = 4;

    bytes: std.ArrayList(u8) = .empty,
    space: bool = false,
    max_bytes: usize,

    /// True when a line with text ends inside `text` or reaches the limit.
    fn append(self: *ExcerptLine, allocator: std.mem.Allocator, text: []const u8) !bool {
        for (text) |byte| switch (byte) {
            '\n' => if (self.end()) return true,
            ' ', '\t', '\r', 0x0b, 0x0c => self.separate(),
            else => {
                // One whole scalar past the limit settles the grapheme boundary at the limit.
                if (self.bytes.items.len > self.max_bytes + max_scalar_bytes) return true;
                if (self.space) try self.bytes.append(allocator, ' ');
                self.space = false;
                try self.bytes.append(allocator, byte);
            },
        };
        return false;
    }

    fn separate(self: *ExcerptLine) void {
        self.space = self.bytes.items.len > 0;
    }

    fn end(self: *ExcerptLine) bool {
        self.space = false;
        return self.bytes.items.len > 0;
    }

    fn finish(self: *ExcerptLine, allocator: std.mem.Allocator, metrics: CellMetrics) ![]const u8 {
        const text = self.bytes.items;
        if (text.len <= self.max_bytes) return self.bytes.toOwnedSlice(allocator);
        var len: usize = 0;
        while (len < text.len) {
            const grapheme = metrics.next(text[len..]).byte_len;
            if (len + grapheme > self.max_bytes) break;
            len += grapheme;
        }
        while (len > 0 and text[len - 1] == ' ') len -= 1;
        self.bytes.shrinkRetainingCapacity(len);
        try self.bytes.appendSlice(allocator, "…");
        return self.bytes.toOwnedSlice(allocator);
    }
};

/// The first non-blank line of visible prose. A longer line keeps the whole
/// graphemes of `metrics` within `max_bytes`, then `…`. A body without prose
/// gives "suggestion" for a Suggestion, else the first line of code. The
/// caller owns the result.
pub fn excerpt(allocator: std.mem.Allocator, body: ReviewBody, max_bytes: usize, metrics: CellMetrics) ![]const u8 {
    var line: ExcerptLine = .{ .max_bytes = max_bytes };
    errdefer line.bytes.deinit(allocator);
    var suggestion = false;
    for (body.blocks) |block| switch (excerptSource(block.kind)) {
        .prose => {
            for (block.spans) |span| {
                // A table cell ends with a hard break, but its row is one line.
                if (span.hard_break and block.kind == .table) {
                    line.separate();
                } else if (span.join or span.hard_break) {
                    if (line.end()) return line.finish(allocator, metrics);
                } else if (span.marks.link_destination and span.destination_brackets) {
                    if (span.text.len == 0) continue;
                    line.separate();
                    if (try line.append(allocator, "‹") or try line.append(allocator, span.text) or try line.append(allocator, "›")) return line.finish(allocator, metrics);
                } else if (!span.hidden and !span.generated) {
                    if (span.marks.link_title) line.separate();
                    if (try line.append(allocator, span.text)) return line.finish(allocator, metrics);
                }
            }
            if (line.end()) return line.finish(allocator, metrics);
        },
        .suggestion => suggestion = true,
        .code, .none => {},
    };
    if (suggestion) return allocator.dupe(u8, "suggestion");
    for (body.blocks) |block| if (excerptSource(block.kind) == .code) {
        for (block.spans) |span| {
            if (!span.hidden and !span.generated and try line.append(allocator, span.text)) return line.finish(allocator, metrics);
        }
        if (line.end()) return line.finish(allocator, metrics);
    };
    return line.finish(allocator, metrics);
}

fn freeBlocks(allocator: std.mem.Allocator, blocks: []const Block) void {
    for (blocks) |block| freeBlock(allocator, block);
    allocator.free(blocks);
}

fn freeBlock(allocator: std.mem.Allocator, block: Block) void {
    if (block.kind == .table) allocator.free(block.kind.table.cells);
    allocator.free(block.spans);
}

const TableStart = struct { header: SourceRange, separator: SourceRange, alignments: []const Alignment };

fn hasTablePipe(text: []const u8) bool {
    return nextTablePipe(text, 0, text.len) != null;
}

fn tableCells(allocator: std.mem.Allocator, source: []const u8, start: usize) ![]const SourceRange {
    const line = nextLine(source, start);
    var left = start;
    var right = start + line.text.len;
    while (left < right and (source[left] == ' ' or source[left] == '\t')) left += 1;
    while (right > left and (source[right - 1] == ' ' or source[right - 1] == '\t')) right -= 1;
    if (left < right and source[left] == '|') left += 1;
    var ranges: std.ArrayList(SourceRange) = .empty;
    errdefer ranges.deinit(allocator);
    var cell_start = left;
    while (nextTablePipe(source, cell_start, right)) |pipe| {
        try appendTableCell(allocator, source, &ranges, cell_start, pipe);
        cell_start = pipe + 1;
    }
    if (cell_start < right or ranges.items.len == 0) try appendTableCell(allocator, source, &ranges, cell_start, right);
    return ranges.toOwnedSlice(allocator);
}

fn nextTablePipe(source: []const u8, left: usize, right: usize) ?usize {
    var pos = left;
    while (pos < right) {
        if (source[pos] == '\\' and pos + 1 < right) {
            pos += 2;
            continue;
        }
        if (source[pos] == '`') {
            var run = pos + 1;
            while (run < right and source[run] == '`') run += 1;
            var scan = run;
            while (scan < right) {
                if (source[scan] != '`') {
                    scan += 1;
                    continue;
                }
                var end = scan + 1;
                while (end < right and source[end] == '`') end += 1;
                if (end - scan == run - pos) {
                    pos = end;
                    break;
                }
                scan = end;
            }
            if (scan < right) continue;
            pos = run;
            continue;
        }
        if (source[pos] == '|') return pos;
        pos += 1;
    }
    return null;
}

fn appendTableCell(allocator: std.mem.Allocator, source: []const u8, ranges: *std.ArrayList(SourceRange), start: usize, end: usize) !void {
    var left = start;
    var right = end;
    while (left < right and (source[left] == ' ' or source[left] == '\t')) left += 1;
    while (right > left and (source[right - 1] == ' ' or source[right - 1] == '\t')) right -= 1;
    try ranges.append(allocator, .{ .start = left, .end = right });
}

fn tableStart(allocator: std.mem.Allocator, source: []const u8, start: usize) !?TableStart {
    const header = nextLine(source, start);
    if (tableBoundary(source, start)) return null;
    if (header.next >= source.len) return null;
    const separator = nextLine(source, header.next);
    if (!hasTablePipe(header.text) and !hasTablePipe(separator.text)) return null;
    const cells = try tableCells(allocator, source, header.next);
    defer allocator.free(cells);
    const headers = try tableCells(allocator, source, start);
    defer allocator.free(headers);
    if (cells.len != headers.len or cells.len == 0) return null;
    const alignments = try allocator.alloc(Alignment, cells.len);
    errdefer allocator.free(alignments);
    for (cells, 0..) |cell, index| {
        var left = cell.start;
        var right = cell.end;
        const leading = left < right and source[left] == ':';
        const trailing = left < right and source[right - 1] == ':';
        if (leading) left += 1;
        if (trailing and right > left) right -= 1;
        var valid = right - left >= 3;
        for (source[left..right]) |byte| if (byte != '-') {
            valid = false;
        };
        if (!valid) {
            allocator.free(alignments);
            return null;
        }
        alignments[index] = if (leading and trailing) .center else if (trailing) .right else .left;
    }
    return .{ .header = .{ .start = start, .end = header.next }, .separator = .{ .start = header.next, .end = separator.next }, .alignments = alignments };
}

fn tableBoundary(source: []const u8, start: usize) bool {
    const text = nextLine(source, start).text;
    return fenceOpen(text) != null or headingPrefix(text) != null or quotePrefix(text).levels > 0 or codeIndent(text) != null or itemPrefix(text) != null or readDefinition(source, start, start + text.len) != null;
}

fn tableBlock(allocator: std.mem.Allocator, source: []const u8, start: usize, table: TableStart, references: *const ReferenceDefinitions) !Block {
    const line = nextLine(source, start);
    const ranges = try tableCells(allocator, source, start);
    defer allocator.free(ranges);
    if (ranges.len > table.alignments.len) {
        const spans = try allocator.alloc(Span, 1);
        spans[0] = .{ .text = line.text, .source = .{ .start = start, .end = start + line.text.len } };
        return .{ .kind = .literal, .source = .{ .start = start, .end = line.next }, .spans = spans };
    }
    const cells = try allocator.alloc(TableCell, table.alignments.len);
    errdefer allocator.free(cells);
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(allocator);
    for (cells, 0..) |*cell, index| {
        const first = spans.items.len;
        if (index < ranges.len) {
            const parsed = try parseInline(allocator, source, ranges[index].start, ranges[index].end, .{ .references = references });
            defer allocator.free(parsed);
            try spans.appendSlice(allocator, parsed);
        }
        cell.* = .{ .spans = .{ .start = first, .end = spans.items.len }, .alignment = table.alignments[index] };
        try spans.append(allocator, .{ .text = "", .source = .{ .start = start, .end = start }, .hidden = true, .hard_break = true });
    }
    return .{ .kind = .{ .table = .{ .header = table.header, .cells = cells } }, .source = .{ .start = start, .end = line.next }, .spans = try spans.toOwnedSlice(allocator), .hidden_line = table.separator };
}

const Line = struct { text: []const u8, next: usize };

const QuotePrefix = struct { bytes: usize = 0, levels: usize = 0 };

fn quotePrefix(text: []const u8) QuotePrefix {
    var result: QuotePrefix = .{};
    while (result.bytes < text.len and text[result.bytes] == '>') {
        result.bytes += 1;
        result.levels += 1;
        if (result.bytes < text.len and text[result.bytes] == ' ') result.bytes += 1;
    }
    return result;
}

const ItemPrefix = struct { bytes: usize, spaces: usize, marker: ListMarker };

fn itemPrefix(text: []const u8) ?ItemPrefix {
    var spaces: usize = 0;
    while (spaces < text.len and text[spaces] == ' ') spaces += 1;
    if (spaces % 4 != 0 or spaces == text.len) return null;
    var end = spaces;
    var marker: ListMarker = .bullet;
    if (text[end] == '-' or text[end] == '*' or text[end] == '+') {
        end += 1;
    } else {
        while (end < text.len and text[end] >= '0' and text[end] <= '9') end += 1;
        if (end == spaces or end >= text.len or text[end] != '.') return null;
        marker = .{ .number = std.fmt.parseInt(usize, text[spaces..end], 10) catch |err| switch (err) {
            error.InvalidCharacter, error.Overflow => return null,
        } };
        end += 1;
    }
    if (end >= text.len or text[end] != ' ') return null;
    return .{ .bytes = end + 1, .spaces = spaces, .marker = marker };
}

const Container = struct {
    quotes: usize,
    bytes: usize,
    continuation: usize,
    indent: usize,
    outer_indent: usize = 0,
    quote_path: []const u8 = "",
    marker: ?ListMarker = null,
    marker_group: ?usize = null,
    indent_alignment: ?ListAlignment = null,
    outer_alignment: ?ListAlignment = null,

    fn strip(self: Container, text: []const u8) ?usize {
        const prefix_bytes = self.structural(text) orelse return null;
        var removed: usize = 0;
        while (removed < self.continuation and prefix_bytes + removed < text.len and text[prefix_bytes + removed] == ' ') removed += 1;
        if (removed < self.continuation and !isBlank(text[prefix_bytes..])) return null;
        return prefix_bytes + removed;
    }

    fn structural(self: Container, text: []const u8) ?usize {
        var pos: usize = 0;
        var expected: usize = 0;
        while (expected < self.quote_path.len) {
            if (pos >= text.len or text[pos] != self.quote_path[expected]) return null;
            const quote = self.quote_path[expected] == '>';
            pos += 1;
            expected += 1;
            if (quote) {
                if (pos < text.len and text[pos] == ' ') pos += 1;
                if (expected < self.quote_path.len and self.quote_path[expected] == ' ') expected += 1;
            }
        }
        return pos;
    }
};

const Containers = struct {
    lists: std.ArrayList(ListState) = .empty,
    quotes: usize = 0,
    quote_base: usize = 0,

    fn quoteContext(self: Containers, text: []const u8) struct { prefix: QuotePrefix = .{}, base: usize = 0, leading_spaces: usize = 0 } {
        var pos: usize = 0;
        while (pos < text.len and text[pos] == ' ') pos += 1;
        const leading = pos;
        if (pos == text.len or text[pos] != '>' or leading % 4 != 0 or leading / 4 > self.lists.items.len) return .{};
        var base = leading / 4;
        var levels: usize = 0;
        while (pos < text.len and text[pos] == '>') {
            pos += 1;
            levels += 1;
            if (pos < text.len and text[pos] == ' ') pos += 1;
            var next = pos;
            while (next < text.len and text[next] == ' ') next += 1;
            const spaces = next - pos;
            if (next == text.len or text[next] != '>' or spaces % 4 != 0 or base + spaces / 4 > self.lists.items.len) break;
            base += spaces / 4;
            pos = next;
        }
        return .{ .prefix = .{ .bytes = pos, .levels = levels }, .base = base, .leading_spaces = leading };
    }

    fn read(self: *Containers, allocator: std.mem.Allocator, text: []const u8, boundary: bool, ordinal: usize) !?Container {
        const context = self.quoteContext(text);
        const quote_indent = context.leading_spaces;
        const quote = context.prefix;
        const base = context.base;
        const changed_quote = quote.levels != self.quotes or base != self.quote_base;
        if (changed_quote) self.lists.items.len = @min(self.lists.items.len, @max(base, @min(self.quote_base, self.lists.items.len)));
        self.quotes = quote.levels;
        self.quote_base = base;
        const leading_base = quote_indent / 4;
        const outer_indent = if (leading_base > 0) (leading_base - 1) * 2 + markerWidth(self.lists.items[leading_base - 1].marker) else 0;
        const outer_alignment = if (leading_base > 0) self.lists.items[leading_base - 1].alignment() else null;
        const structural = quote.bytes;
        const rest = text[structural..];
        if (itemPrefix(rest)) |item| {
            const level = base + item.spaces / 4;
            const sibling = level < self.lists.items.len;
            const same_type = sibling and ((item.marker == .bullet) == (self.lists.items[level].marker == .bullet));
            if (level <= self.lists.items.len and (level > base or boundary or sibling or changed_quote) and (!sibling or same_type or boundary)) {
                var marker = item.marker;
                if (same_type and marker == .number) marker = .{ .number = self.lists.items[level].marker.number +| 1 };
                const group = if (same_type) self.lists.items[level].group else ordinal;
                self.lists.items.len = @min(level, self.lists.items.len);
                try self.lists.append(allocator, .{ .marker = marker, .group = group });
                return .{ .quotes = quote.levels, .bytes = structural + item.bytes, .continuation = (level - base + 1) * 4, .indent = (level - base) * 2, .marker = marker, .marker_group = if (marker == .number) group else null, .outer_indent = outer_indent, .outer_alignment = outer_alignment, .quote_path = text[0..structural] };
            }
        }
        var spaces: usize = 0;
        while (spaces < rest.len and rest[spaces] == ' ') spaces += 1;
        while (self.lists.items.len > base and spaces < (self.lists.items.len - base) * 4) self.lists.items.len -= 1;
        if (self.lists.items.len > base) {
            const level = self.lists.items.len - 1;
            const state = self.lists.items[level];
            return .{ .quotes = quote.levels, .bytes = structural + (self.lists.items.len - base) * 4, .continuation = (self.lists.items.len - base) * 4, .indent = (level - base) * 2 + markerWidth(state.marker), .indent_alignment = state.alignment(), .outer_indent = outer_indent, .outer_alignment = outer_alignment, .quote_path = text[0..structural] };
        }
        if (quote.levels > 0) return .{ .quotes = quote.levels, .bytes = structural, .continuation = 0, .indent = 0, .outer_indent = outer_indent, .outer_alignment = outer_alignment, .quote_path = text[0..structural] };
        return null;
    }
};

pub fn markerWidth(marker: ListMarker) usize {
    if (marker == .bullet) return 2;
    var number = marker.number;
    var digits: usize = 1;
    while (number >= 10) : (number /= 10) digits += 1;
    return digits + 2;
}

fn containerBlock(allocator: std.mem.Allocator, source: []const u8, start: usize, container: Container, references: *const ReferenceDefinitions) !Block {
    const first = nextLine(source, start);
    const text = first.text[container.bytes..];
    var result: Block = .{ .kind = .paragraph, .source = .{ .start = start, .end = first.next }, .quotes = container.quotes, .indent = container.indent, .outer_indent = container.outer_indent, .quote_path = container.quote_path, .marker = container.marker, .marker_group = container.marker_group, .indent_alignment = container.indent_alignment, .outer_alignment = container.outer_alignment };
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(allocator);
    if (readDefinition(source, start + container.bytes, start + first.text.len) != null) {
        result.kind = .literal;
        try spans.append(allocator, .{ .text = text, .source = .{ .start = start + container.bytes, .end = start + first.text.len } });
        result.spans = try spans.toOwnedSlice(allocator);
        return result;
    }
    const fence = fenceOpen(text);
    const indented = codeIndent(text) != null;
    if (fence != null or indented) {
        var pos = if (fence != null) first.next else start;
        while (pos < source.len) {
            const line = nextLine(source, pos);
            const removed = if (pos == start) container.bytes else container.strip(line.text) orelse break;
            const content = line.text[removed..];
            if (fence) |opening| {
                if (opening.closes(content)) {
                    result.fences = .{ .{ .start = start, .end = first.next }, .{ .start = pos, .end = line.next } };
                    result.source.end = line.next;
                    break;
                }
            } else if (!isBlank(content) and codeIndent(content) == null) break;
            var code_removed: usize = 0;
            if (fence) |opening| {
                while (code_removed < content.len and code_removed < opening.indent and content[code_removed] == ' ') code_removed += 1;
            } else code_removed = codeIndent(content) orelse content.len;
            try spans.append(allocator, .{ .text = source[pos + removed + code_removed .. line.next], .source = .{ .start = pos + removed + code_removed, .end = line.next } });
            if (fence != null or !isBlank(content)) result.source.end = line.next;
            pos = line.next;
        }
        while (spans.items.len > 0 and spans.items[spans.items.len - 1].source.end > result.source.end) spans.items.len -= 1;
        result.kind = if (fence != null and fence.?.suggestion) .suggestion else .code;
        result.fence_identifier = if (fence) |opening| opening.identifier else "";
        // A display-only closing fence owns no authored bytes.
        if (fence != null and result.fences == null) result.fences = .{ .{ .start = start, .end = first.next }, .{ .start = result.source.end, .end = result.source.end } };
        result.spans = try spans.toOwnedSlice(allocator);
        return result;
    }
    var prefixes: std.ArrayList(SourceRange) = .empty;
    defer prefixes.deinit(allocator);
    const heading = headingPrefix(text);
    if (heading) |prefix| result.kind = .{ .heading = prefix.level };
    const inline_start = start + container.bytes + if (heading) |prefix| prefix.bytes else @as(usize, 0);
    var inline_end = inline_start;
    var pos = start;
    while (pos < source.len) {
        const line = nextLine(source, pos);
        const removed = if (pos == start) container.bytes else container.strip(line.text) orelse break;
        const content = line.text[removed..];
        if (pos != start) {
            if (setextLevel(content)) |level| {
                result.kind = .{ .heading = level };
                result.hidden_line = .{ .start = pos, .end = line.next };
                result.source.end = line.next;
                break;
            }
            if (isBlank(content) or itemPrefix(line.text[container.structural(line.text).?..]) != null or quotePrefix(content).levels > 0 or fenceOpen(content) != null or codeIndent(content) != null or headingPrefix(content) != null or readDefinition(source, pos + removed, pos + line.text.len) != null) break;
            try prefixes.append(allocator, .{ .start = pos, .end = pos + removed });
        }
        inline_end = pos + removed + if (heading) |prefix| headingEnd(content, prefix.bytes) else content.len;
        result.source.end = line.next;
        pos = line.next;
        if (heading != null) break;
    }
    const inline_spans = try parseInline(allocator, source, inline_start, inline_end, .{ .references = references });
    defer allocator.free(inline_spans);
    var prefix_index: usize = 0;
    for (inline_spans) |span| {
        var visible = span;
        while (prefix_index < prefixes.items.len and prefixes.items[prefix_index].end <= span.source.start) prefix_index += 1;
        if (!span.hidden and !span.join and !span.hard_break and prefix_index < prefixes.items.len) {
            const prefix = prefixes.items[prefix_index];
            if (span.source.start >= prefix.start and span.source.start < prefix.end) {
                const removed = @min(prefix.end, span.source.end) - span.source.start;
                visible.text = visible.text[removed..];
                visible.source.start += removed;
            }
        }
        if (visible.hidden or visible.join or visible.hard_break or visible.text.len > 0) try spans.append(allocator, visible);
    }
    result.spans = try spans.toOwnedSlice(allocator);
    return result;
}

fn nextLine(source: []const u8, start: usize) Line {
    const newline = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
    const end = if (newline > start and source[newline - 1] == '\r') newline - 1 else newline;
    return .{ .text = source[start..end], .next = if (newline < source.len) newline + 1 else source.len };
}

fn trimmed(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

fn isBlank(line: []const u8) bool {
    return trimmed(line).len == 0;
}

const Fence = struct {
    character: u8,
    length: usize,
    indent: usize,
    suggestion: bool,
    identifier: []const u8,

    fn closes(self: Fence, line: []const u8) bool {
        var indent: usize = 0;
        while (indent < line.len and line[indent] == ' ') indent += 1;
        if (indent > 3 or indent == line.len or line[indent] != self.character) return false;
        const length = runLength(line, indent, line.len);
        return length >= self.length and isBlank(line[indent + length ..]);
    }
};

fn fenceOpen(line: []const u8) ?Fence {
    var indent: usize = 0;
    while (indent < line.len and line[indent] == ' ') indent += 1;
    if (indent > 3 or indent == line.len or (line[indent] != '`' and line[indent] != '~')) return null;
    const length = runLength(line, indent, line.len);
    if (length < 3) return null;
    const info = trimmed(line[indent + length ..]);
    if (line[indent] == '`' and std.mem.indexOfScalar(u8, info, '`') != null) return null;
    var start: usize = 0;
    while (start < info.len and infoWhitespace(info[start])) start += 1;
    var end = start;
    while (end < info.len and !infoWhitespace(info[end])) end += 1;
    const identifier = info[start..end];
    return .{ .character = line[indent], .length = length, .indent = indent, .suggestion = std.mem.eql(u8, info, "suggestion"), .identifier = identifier };
}

fn infoWhitespace(byte: u8) bool {
    return byte == ' ' or (byte >= '\t' and byte <= '\r');
}

fn codeIndent(line: []const u8) ?usize {
    var pos: usize = 0;
    while (pos < line.len and pos < 4) : (pos += 1) {
        if (line[pos] == '\t') return pos + 1;
        if (line[pos] != ' ') return null;
    }
    return if (pos == 4) pos else null;
}

fn codeSpans(allocator: std.mem.Allocator, source: []const u8, start: usize, end: usize, fence_indent: ?usize) ![]const Span {
    if (fence_indent == 0) {
        const spans = try allocator.alloc(Span, 1);
        spans[0] = .{ .text = source[start..end], .source = .{ .start = start, .end = end } };
        return spans;
    }
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(allocator);
    var pos = start;
    while (pos < end) {
        const line = nextLine(source, pos);
        var removed: usize = 0;
        if (fence_indent) |indent| {
            while (removed < line.text.len and removed < indent and line.text[removed] == ' ') removed += 1;
        } else removed = codeIndent(line.text) orelse line.text.len;
        try spans.append(allocator, .{ .text = source[pos + removed .. line.next], .source = .{ .start = pos + removed, .end = line.next } });
        pos = line.next;
    }
    return spans.toOwnedSlice(allocator);
}

const HeadingPrefix = struct { level: u3, bytes: usize };
fn headingPrefix(line: []const u8) ?HeadingPrefix {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') indent += 1;
    var bytes = indent;
    while (bytes < line.len and bytes - indent < 6 and line[bytes] == '#') bytes += 1;
    const count = bytes - indent;
    if (count == 0 or (bytes < line.len and line[bytes] != ' ' and line[bytes] != '\t')) return null;
    while (bytes < line.len and (line[bytes] == ' ' or line[bytes] == '\t')) bytes += 1;
    return .{ .level = @intCast(count), .bytes = bytes };
}

fn headingEnd(line: []const u8, start: usize) usize {
    var end = line.len;
    while (end > start and (line[end - 1] == ' ' or line[end - 1] == '\t')) end -= 1;
    var hashes = end;
    while (hashes > start and line[hashes - 1] == '#') hashes -= 1;
    if (hashes < end and (hashes == start or line[hashes - 1] == ' ' or line[hashes - 1] == '\t')) {
        end = hashes;
        while (end > start and (line[end - 1] == ' ' or line[end - 1] == '\t')) end -= 1;
    }
    return end;
}

fn setextLevel(line: []const u8) ?u3 {
    var indent: usize = 0;
    while (indent < line.len and line[indent] == ' ') indent += 1;
    if (indent > 3 or (indent < line.len and line[indent] == '\t')) return null;
    const text = trimmed(line[indent..]);
    if (text.len == 0 or (text[0] != '=' and text[0] != '-')) return null;
    for (text) |byte| if (byte != text[0]) return null;
    return if (text[0] == '=') 1 else 2;
}

fn appendSpan(list: *std.ArrayList(Span), allocator: std.mem.Allocator, source: []const u8, start: usize, end: usize, marks: Marks) !void {
    if (end <= start) return;
    var pos = start;
    while (pos < end) {
        const newline = std.mem.indexOfScalarPos(u8, source[0..end], pos, '\n') orelse end;
        const content_end = if (newline > pos and source[newline - 1] == '\r') newline - 1 else newline;
        const hard = !marks.inline_code and newline < end and content_end >= pos + 2 and std.mem.endsWith(u8, source[pos..content_end], "  ");
        const text_end = if (hard) content_end - 2 else content_end;
        if (text_end > pos) try list.append(allocator, .{ .text = source[pos..text_end], .source = .{ .start = pos, .end = text_end }, .marks = marks });
        if (newline < end) try list.append(allocator, .{ .text = if (hard or marks.inline_code) "" else " ", .source = .{ .start = text_end, .end = newline + 1 }, .marks = marks, .hard_break = hard or marks.inline_code, .join = !hard and !marks.inline_code });
        pos = if (newline < end) newline + 1 else end;
    }
}

const InlineContext = struct { references: *const ReferenceDefinitions = &.{}, links: bool = true };

fn parseInline(allocator: std.mem.Allocator, source: []const u8, start: usize, end: usize, context: InlineContext) ![]const Span {
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(allocator);
    var delimiters: std.ArrayList(Delimiter) = .empty;
    defer delimiters.deinit(allocator);
    var url_delimiters = [_]usize{ 0, 0, 0 };
    var pos = start;
    var plain = start;
    while (pos < end) {
        if (mentionAt(source[pos..end])) |id| {
            try appendSpan(&spans, allocator, source, plain, pos, .{});
            const next = pos + id.len + 3;
            try spans.append(allocator, .{ .text = source[pos..next], .source = .{ .start = pos, .end = next }, .marks = .{ .mention = true }, .mention = id });
            pos = next;
            plain = pos;
            continue;
        }
        if (source[pos] == ':') if (emoji.at(source[pos..end])) |converted| {
            try appendSpan(&spans, allocator, source, plain, pos, .{});
            const length = converted.authored_len + emoji.metadataLen(source[pos + converted.authored_len .. end], converted);
            try spans.append(allocator, .{ .text = converted.text, .source = .{ .start = pos, .end = pos + length }, .emoji = converted.name });
            pos += length;
            plain = pos;
            continue;
        };
        if (source[pos] == '\\' and pos + 1 < end and isEscapable(source[pos + 1])) {
            try appendSpan(&spans, allocator, source, plain, pos, .{});
            try appendHidden(&spans, allocator, pos, pos + 1, false);
            try appendSpan(&spans, allocator, source, pos + 1, pos + 2, .{});
            pos += 2;
            plain = pos;
            continue;
        }
        const image = source[pos] == '!' and pos + 1 < end and source[pos + 1] == '[';
        const label_start = pos + @intFromBool(image);
        if (context.links and source[label_start] == '[') if (labelClose(source, label_start + 1, end)) |close_label| {
            const explicit = close_label + 1 < end and source[close_label + 1] == '(';
            if (if (explicit) readDestination(source, close_label + 2, end, true) else readReference(source, label_start + 1, close_label, end, context.references)) |link| {
                try appendSpan(&spans, allocator, source, plain, pos, .{});
                try appendHidden(&spans, allocator, pos, label_start + 1, false);
                spans.items[spans.items.len - 1].boundary = true;
                if (image) try spans.append(allocator, .{ .text = "image: ", .source = .{ .start = pos, .end = pos }, .generated = true });
                const label = try parseInline(allocator, source, label_start + 1, close_label, .{ .links = false });
                defer allocator.free(label);
                const target: LinkTarget = .{ .destination = source[link.destination.start..link.destination.end], .start = pos };
                for (label) |span| {
                    var marked = span;
                    marked.marks.link_label = true;
                    marked.link = target;
                    try spans.append(allocator, marked);
                }
                try appendHidden(&spans, allocator, close_label, if (explicit) close_label + 2 else link.next, false);
                spans.items[spans.items.len - 1].boundary = true;
                const navigation = SourceRange{ .start = close_label, .end = link.next };
                try spans.append(allocator, .{ .text = target.destination, .source = if (explicit) link.destination else navigation, .marks = .{ .link_destination = true }, .link = target, .definition_source = if (explicit) null else link.destination, .required_definition = link.definition });
                if (link.title) |title| try spans.append(allocator, .{ .text = source[title.start..title.end], .source = if (explicit) title else navigation, .marks = .{ .link_title = true }, .boundary = true, .definition_source = if (explicit) null else title, .required_definition = link.definition });
                if (explicit) try appendHidden(&spans, allocator, link.next - 1, link.next, false) else try spans.append(allocator, .{ .text = "", .source = .{ .start = link.next, .end = link.next }, .hidden = true });
                spans.items[spans.items.len - 1].boundary = true;
                pos = link.next;
                plain = pos;
                continue;
            }
            const literal_end = literalLinkEnd(source, close_label, end);
            try appendSpan(&spans, allocator, source, plain, pos, .{});
            try appendSpan(&spans, allocator, source, pos, literal_end, .{});
            pos = literal_end;
            plain = pos;
            continue;
        };
        if (source[pos] == '`') {
            const length = runLength(source, pos, end);
            if (codeClose(source, pos + length, end, length)) |close| {
                try appendSpan(&spans, allocator, source, plain, pos, .{});
                try appendHidden(&spans, allocator, pos, pos + length, false);
                try appendSpan(&spans, allocator, source, pos + length, close, .{ .inline_code = true });
                try appendHidden(&spans, allocator, close, close + length, false);
                pos = close + length;
                plain = pos;
                continue;
            }
            pos += length;
            continue;
        }
        if (if (context.links) bareUrlEnd(source, pos, start, end, url_delimiters) else null) |url_end| {
            try appendSpan(&spans, allocator, source, plain, pos, .{});
            try spans.append(allocator, .{ .text = source[pos..url_end], .source = .{ .start = pos, .end = url_end }, .marks = .{ .link_destination = true }, .link = .{ .destination = source[pos..url_end], .start = pos }, .boundary = true, .destination_brackets = false });
            pos = url_end;
            plain = pos;
            try spans.append(allocator, .{ .text = "", .source = .{ .start = pos, .end = pos }, .hidden = true, .boundary = true });
            continue;
        }
        // HTML stays authored text, including punctuation inside its tags.
        if (source[pos] == '<') if (std.mem.indexOfScalarPos(u8, source[0..end], pos + 1, '>')) |close| {
            pos = close + 1;
            continue;
        };
        if (source[pos] == '*' or source[pos] == '_' or source[pos] == '~') {
            const length = runLength(source, pos, end);
            const before: u8 = if (pos > start) source[pos - 1] else ' ';
            const after: u8 = if (pos + length < end) source[pos + length] else ' ';
            const left = !std.ascii.isWhitespace(after) and (!std.ascii.isPunctuation(after) or std.ascii.isWhitespace(before) or std.ascii.isPunctuation(before));
            const right = !std.ascii.isWhitespace(before) and (!std.ascii.isPunctuation(before) or std.ascii.isWhitespace(after) or std.ascii.isPunctuation(after));
            const opens = left and (source[pos] != '_' or !right or std.ascii.isPunctuation(before));
            const closes = right and (source[pos] != '_' or !left or std.ascii.isPunctuation(after));
            if (source[pos] != '~' or length == 2) {
                const index: usize = switch (source[pos]) {
                    '*' => 0,
                    '_' => 1,
                    else => 2,
                };
                const consumed = if (closes) @min(url_delimiters[index], length) else 0;
                url_delimiters[index] -= consumed;
                if (opens) url_delimiters[index] += length - consumed;
            }
            try appendSpan(&spans, allocator, source, plain, pos, .{});
            try delimiters.append(allocator, .{
                .index = spans.items.len,
                .byte = source[pos],
                .length = length,
                .open = opens,
                .close = closes,
            });
            try appendSpan(&spans, allocator, source, pos, pos + length, .{});
            pos += length;
            plain = pos;
            continue;
        }
        pos += 1;
    }
    try appendSpan(&spans, allocator, source, plain, end, .{});
    for (delimiters.items, 0..) |*closer, close_index| {
        while (closer.close and closer.remaining() >= closer.minimum()) {
            var open_index = close_index;
            var matched = false;
            while (open_index > 0) {
                open_index -= 1;
                const opener = &delimiters.items[open_index];
                if (!opener.open or opener.byte != closer.byte or opener.remaining() < opener.minimum()) continue;
                if (opener.byte == '~' and (opener.length != 2 or closer.length != 2)) continue;
                if (opener.byte != '~' and (opener.close or closer.open) and (opener.remaining() + closer.remaining()) % 3 == 0 and (opener.remaining() % 3 != 0 or closer.remaining() % 3 != 0)) continue;
                const used: usize = if (opener.remaining() >= 2 and closer.remaining() >= 2) 2 else 1;
                opener.hidden_end += used;
                closer.hidden_start += used;
                for (spans.items[opener.index + 1 .. closer.index]) |*span| {
                    if (opener.byte == '~') span.marks.strikethrough = true else if (used == 2) span.marks.strong = true else span.marks.emphasis = true;
                }
                // A paired closer cannot also open a crossing construct.
                for (delimiters.items[open_index + 1 .. close_index]) |*inner| inner.open = false;
                matched = true;
                break;
            }
            if (!matched) break;
        }
    }
    var result: std.ArrayList(Span) = .empty;
    errdefer result.deinit(allocator);
    var delimiter_index: usize = 0;
    for (spans.items, 0..) |span, index| {
        if (delimiter_index < delimiters.items.len and delimiters.items[delimiter_index].index == index) {
            const delimiter = delimiters.items[delimiter_index];
            const visible_start = span.source.start + delimiter.hidden_start;
            const visible_end = span.source.end - delimiter.hidden_end;
            try appendHidden(&result, allocator, span.source.start, visible_start, delimiter.byte == '~');
            try appendSpan(&result, allocator, source, visible_start, visible_end, span.marks);
            try appendHidden(&result, allocator, visible_end, span.source.end, delimiter.byte == '~');
            delimiter_index += 1;
        } else try result.append(allocator, span);
    }
    return result.toOwnedSlice(allocator);
}

fn mentionAt(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "@{")) return null;
    var pos: usize = 2;
    while (pos < text.len) : (pos += 1) {
        if (text[pos] == '}') return if (pos > 2) text[2..pos] else null;
        if (!std.ascii.isAlphanumeric(text[pos]) and text[pos] != '-' and text[pos] != ':') return null;
    }
    return null;
}

const Delimiter = struct {
    index: usize,
    byte: u8,
    length: usize,
    open: bool,
    close: bool,
    hidden_start: usize = 0,
    hidden_end: usize = 0,

    fn remaining(self: Delimiter) usize {
        return self.length - self.hidden_start - self.hidden_end;
    }
    fn minimum(self: Delimiter) usize {
        return if (self.byte == '~') 2 else 1;
    }
};

fn appendHidden(spans: *std.ArrayList(Span), allocator: std.mem.Allocator, start: usize, end: usize, strike: bool) !void {
    if (start == end) return;
    try spans.append(allocator, .{ .text = "", .source = .{ .start = start, .end = end }, .hidden = true, .strike_delimiter = strike });
}

fn runLength(source: []const u8, start: usize, end: usize) usize {
    var pos = start;
    while (pos < end and source[pos] == source[start]) : (pos += 1) {}
    return pos - start;
}

fn codeClose(source: []const u8, start: usize, end: usize, length: usize) ?usize {
    var pos = start;
    while (pos < end) {
        if (source[pos] == '`') {
            const run = runLength(source, pos, end);
            if (run == length) return pos;
            pos += run;
        } else pos += 1;
    }
    return null;
}

fn labelClose(source: []const u8, start: usize, end: usize) ?usize {
    var pos = start;
    var depth: usize = 0;
    while (pos < end) {
        if (source[pos] == '\\' and pos + 1 < end and isEscapable(source[pos + 1])) {
            pos += 2;
            continue;
        }
        if (source[pos] == '`') {
            const length = runLength(source, pos, end);
            if (codeClose(source, pos + length, end, length)) |close| {
                pos = close + length;
                continue;
            }
        }
        if (source[pos] == '[') depth += 1;
        if (source[pos] == ']') {
            if (depth == 0) return pos;
            depth -= 1;
        }
        pos += 1;
    }
    return null;
}

fn isEscapable(byte: u8) bool {
    return std.ascii.isPunctuation(byte);
}

const LinkDestination = struct { destination: SourceRange, title: ?SourceRange = null, next: usize, definition: ?SourceRange = null };

const Definition = struct { name: []const u8, link: LinkDestination, line: SourceRange, used: bool = false };

const ReferenceDefinitions = struct {
    items: []Definition = &.{},
    index: std.HashMapUnmanaged([]const u8, usize, NameContext, std.hash_map.default_max_load_percentage) = .empty,

    fn find(self: *const ReferenceDefinitions, name: []const u8) ?*Definition {
        return &self.items[self.index.get(name) orelse return null];
    }

    const NameContext = struct {
        pub fn hash(_: @This(), name: []const u8) u64 {
            var hasher = std.hash.Wyhash.init(0);
            const view = std.unicode.Utf8View.init(name) catch |err| switch (err) {
                error.InvalidUtf8 => {
                    hasher.update(name);
                    return hasher.final();
                },
            };
            var iterator = view.iterator();
            while (iterator.nextCodepoint()) |scalar| {
                const folded: u32 = @import("unicode_case.zig").fold(scalar);
                hasher.update(std.mem.asBytes(&folded));
            }
            return hasher.final();
        }

        pub fn eql(_: @This(), left: []const u8, right: []const u8) bool {
            return @import("unicode_case.zig").eqlIgnoreCase(left, right);
        }
    };
};

fn readDefinition(source: []const u8, start: usize, end: usize) ?Definition {
    var pos = start;
    while (pos < end and source[pos] == ' ' and pos - start < 3) pos += 1;
    if (pos == end or source[pos] != '[') return null;
    const close = labelClose(source, pos + 1, end) orelse return null;
    if (close == pos + 1 or close + 1 >= end or source[close + 1] != ':') return null;
    const link = readDestination(source, close + 2, end, false) orelse return null;
    return .{ .name = source[pos + 1 .. close], .link = link, .line = .{ .start = start, .end = end } };
}

fn readReference(source: []const u8, label_start: usize, close: usize, end: usize, references: *const ReferenceDefinitions) ?LinkDestination {
    var name = source[label_start..close];
    var next = close + 1;
    if (next < end and source[next] == '[') {
        const reference_close = labelClose(source, next + 1, end) orelse return null;
        if (reference_close > next + 1) name = source[next + 1 .. reference_close];
        next = reference_close + 1;
    }
    const definition = references.find(name) orelse return null;
    definition.used = true;
    var link = definition.link;
    link.next = next;
    link.definition = definition.line;
    return link;
}

fn literalLinkEnd(source: []const u8, close: usize, end: usize) usize {
    const next = close + 1;
    if (next == end or (source[next] != '(' and source[next] != '[')) return next;
    const closing: u8 = if (source[next] == '(') ')' else ']';
    var pos = next + 1;
    while (pos < end and source[pos] != '\n' and source[pos] != '\r') : (pos += 1) {
        if (source[pos] == closing) return pos + 1;
        if (source[pos] == '\\' and pos + 1 < end) pos += 1;
    }
    pos = next + 1;
    while (pos < end and !std.ascii.isWhitespace(source[pos])) pos += 1;
    return pos;
}

fn readDestination(source: []const u8, start: usize, end: usize, inline_link: bool) ?LinkDestination {
    var pos = start;
    while (pos < end and (source[pos] == ' ' or source[pos] == '\t')) pos += 1;
    const angle = pos < end and source[pos] == '<';
    if (angle) pos += 1;
    const destination_start = pos;
    var depth: usize = 0;
    while (pos < end) : (pos += 1) {
        const byte = source[pos];
        if (byte == '\n' or byte == '\r') return null;
        if (byte == '\\' and pos + 1 < end and isEscapable(source[pos + 1])) {
            pos += 1;
            continue;
        }
        if (angle) {
            if (byte == '>') break;
            if (byte == '<') return null;
        } else {
            if (std.ascii.isWhitespace(byte)) break;
            if (byte == '(') depth += 1;
            if (byte == ')') {
                if (depth == 0) break;
                depth -= 1;
            }
        }
    }
    if (depth != 0 or (angle and (pos == end or source[pos] != '>'))) return null;
    var result: LinkDestination = .{ .destination = .{ .start = destination_start, .end = pos }, .next = pos };
    if (angle) pos += 1;
    const gap_start = pos;
    while (pos < end and (source[pos] == ' ' or source[pos] == '\t')) pos += 1;
    if (pos > gap_start and pos < end and (source[pos] == '"' or source[pos] == '\'' or source[pos] == '(')) {
        const title_start = pos;
        const close: u8 = if (source[pos] == '(') ')' else source[pos];
        pos += 1;
        while (pos < end and source[pos] != close) : (pos += 1) {
            if (source[pos] == '\n' or source[pos] == '\r') return null;
            if (source[pos] == '\\' and pos + 1 < end) pos += 1;
        }
        if (pos == end) return null;
        pos += 1;
        result.title = .{ .start = title_start, .end = pos };
        while (pos < end and (source[pos] == ' ' or source[pos] == '\t')) pos += 1;
    }
    if (inline_link) {
        if (pos == end or source[pos] != ')') return null;
        pos += 1;
    } else if (pos != end or result.destination.start == result.destination.end) return null;
    result.next = pos;
    return result;
}

fn bareUrlEnd(source: []const u8, start: usize, region_start: usize, end: usize, delimiters: [3]usize) ?usize {
    if (start > region_start and !std.ascii.isWhitespace(source[start - 1]) and !std.ascii.isPunctuation(source[start - 1])) return null;
    const prefix: usize = if (std.mem.startsWith(u8, source[start..end], "https://")) 8 else if (std.mem.startsWith(u8, source[start..end], "http://")) 7 else return null;
    var pos = start + prefix;
    var balance = [_]isize{ 0, 0, 0 };
    while (pos < end and !std.ascii.isWhitespace(source[pos]) and source[pos] != '<' and source[pos] != '>' and source[pos] != '"' and source[pos] != '`') : (pos += 1) {
        switch (source[pos]) {
            '(' => balance[0] += 1,
            ')' => balance[0] -= 1,
            '[' => balance[1] += 1,
            ']' => balance[1] -= 1,
            '{' => balance[2] += 1,
            '}' => balance[2] -= 1,
            else => {},
        }
    }
    while (pos > start + prefix) {
        const last = source[pos - 1];
        if (last == '*' or last == '_' or last == '~') {
            var run_start = pos - 1;
            while (run_start > start + prefix and source[run_start - 1] == last) run_start -= 1;
            const opener = delimiters[
                switch (last) {
                    '*' => @as(usize, 0),
                    '_' => 1,
                    else => 2,
                }
            ];
            if (opener > 0) {
                pos = run_start;
                continue;
            }
        }
        if (last == ':') {
            var name_start = pos - 1;
            while (name_start > start + prefix) {
                const byte = source[name_start - 1];
                if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '+') break;
                name_start -= 1;
            }
            if (name_start < pos - 1 and name_start > start + prefix and source[name_start - 1] == ':') break;
        }
        if (last == '.' or last == ',' or last == '!' or last == '?' or last == ':' or last == ';' or last == '\'') {
            pos -= 1;
            continue;
        }
        const bracket: usize = switch (last) {
            ')' => 0,
            ']' => 1,
            '}' => 2,
            else => break,
        };
        if (balance[bracket] >= 0) break;
        balance[bracket] += 1;
        pos -= 1;
    }
    return if (pos > start + prefix) pos else null;
}

const testing = std.testing;

test "M23 tables recognize aligned cells without splitting protected pipes as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = try ReviewBody.parse(arena.allocator(), try terminal_text.sanitize(arena.allocator(), "| Name | State |\n| :--- | ---: |\n| **Ada** | `a|b` \\| ready |\n| Bo |\n| extra | cells | stay |\n\n*after*"));
    try testing.expect(body.blocks[0].kind == .table);
    try testing.expectEqual(@as(usize, 2), body.blocks[1].kind.table.cells.len);
    try testing.expectEqual(Alignment.right, body.blocks[1].kind.table.cells[1].alignment);
    try testing.expect(body.blocks[1].spans[1].marks.strong);
    try testing.expect(body.blocks[3].kind == .literal);
    try testing.expect(body.blocks[5].spans[1].marks.emphasis);
}

test "M23 tables release table and reference allocations on failure" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const body = try ReviewBody.parse(allocator, try terminal_text.sanitize(allocator, "before\n\n| Name | State |\n| :---: | ---: |\n| [Ada][id] | `a|b` \\| Ready |\n| Bo |\n| extra | cells | literal |\n\n[id]: /host"));
            defer freeBlocks(allocator, body.blocks);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "M23 tables stop at lists and reference definitions as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = try ReviewBody.parse(arena.allocator(), try terminal_text.sanitize(arena.allocator(), "| A | B |\n| --- | --- |\n| [docs][id] | ready |\n[id]: /path\n\n- **after**"));
    try testing.expect(body.blocks[1].spans[1].marks.link_label);
    try testing.expectEqualStrings("/path", body.blocks[1].spans[3].text);
    const list = try ReviewBody.parse(arena.allocator(), try terminal_text.sanitize(arena.allocator(), "| A | B |\n| --- | --- |\n| x | y |\n- **after**"));
    try testing.expect(list.blocks[2].marker != null);
}

test "M23 tables do not consume code headings or quotes as headers as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "    | A | B |\n    | --- | --- |", "# A | B\n--- | ---", "> A | B\n> --- | ---", "``` A | B\n--- | ---\n```" }) |raw| {
        const body = try ReviewBody.parse(arena.allocator(), try terminal_text.sanitize(arena.allocator(), raw));
        for (body.blocks) |block| try testing.expect(block.kind != .table);
    }
    const missing = try ReviewBody.parse(arena.allocator(), try terminal_text.sanitize(arena.allocator(), "| A | B |\n| --- | --- |\none cell\n\n# after"));
    try testing.expectEqual(@as(usize, 2), missing.blocks[1].kind.table.cells.len);
    try testing.expectEqual(missing.blocks[1].kind.table.cells[1].spans.start, missing.blocks[1].kind.table.cells[1].spans.end);
}

test "M23 tables protected pipes do not replace Setext headings as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "a\\|b\n---\ntail", "`a|b`\n---\ntail" }) |raw| {
        const body = try ReviewBody.parse(arena.allocator(), try terminal_text.sanitize(arena.allocator(), raw));
        try testing.expect(body.blocks[0].kind == .heading);
        try testing.expectEqualStrings("tail", body.blocks[1].spans[0].text);
        try testing.expect(body.blocks[1].hidden_line == null);
    }
}

test "M23 links handle large definition sets and unmatched URL brackets as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var raw: std.ArrayList(u8) = .empty;
    for (0..2048) |index| try raw.print(a, "[id-{d}]: /path/{d}\n", .{ index, index });
    for (0..2048) |index| try raw.print(a, "[id-{d}] [missing-{d}]\n", .{ index, index });
    try raw.appendSlice(a, "\nhttps://x/path");
    for (0..100_000) |_| try raw.append(a, ')');
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw.items));
    var destinations: usize = 0;
    for (body.blocks) |block| for (block.spans) |span| if (span.marks.link_destination) {
        destinations += 1;
        if (span.definition_source == null) try testing.expectEqualStrings("https://x/path", span.text);
    };
    try testing.expectEqual(@as(usize, 2049), destinations);
}

test "M23 links style URL text in labels and enclosing emphasis as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "[**https://x**](/target)", "**https://x**" }) |raw| {
        const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
        var styled_url = false;
        for (body.blocks[0].spans) |span| if (std.mem.eql(u8, span.text, "https://x")) {
            try testing.expect(span.marks.strong);
            styled_url = true;
        };
        try testing.expect(styled_url);
        for (body.blocks[0].spans) |span| try testing.expect(std.mem.indexOf(u8, span.text, "**") == null);
    }
}

test "M23 links bare URLs keep destination shortcodes and trim unmatched punctuation as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const examples = [_]struct { raw: []const u8, destination: []const u8 }{
        .{ .raw = "https://x/:mask:", .destination = "https://x/:mask:" },
        .{ .raw = "(http://x/a_(b)).", .destination = "http://x/a_(b)" },
        .{ .raw = "https://x/a[b]]!", .destination = "https://x/a[b]" },
        .{ .raw = "https://x/a{b}},", .destination = "https://x/a{b}" },
        .{ .raw = "https://x/path: ", .destination = "https://x/path" },
        .{ .raw = "_done_ https://x/path_", .destination = "https://x/path_" },
        .{ .raw = "**done** https://x/path*", .destination = "https://x/path*" },
        .{ .raw = "~~done~~ https://x/path~", .destination = "https://x/path~" },
    };
    for (examples) |example| {
        const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, example.raw));
        var found = false;
        for (body.blocks[0].spans) |span| if (span.marks.link_destination) {
            found = true;
            try testing.expectEqualStrings(example.destination, span.text);
        };
        try testing.expect(found);
    }
}

test "M23 links release both reference parsing passes on allocation failure" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const body = try ReviewBody.parse(allocator, try terminal_text.sanitize(allocator, "[id]: /first \"Title\"\n[ID]: /duplicate\n\n> [**Docs**][ID]\n> ![art][id]\n\n[missing][none]"));
            defer {
                for (body.blocks) |block| allocator.free(block.spans);
                allocator.free(body.blocks);
            }
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "M23 links resolve Unicode reference names before their uses and ignore code definitions as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "[σ]: /first\n\n> [Σ][Σ]\n>\n> [inner]: /inside\n> [inner]\n\n    [code]: /hidden\n\n[code]";
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
    var destinations: std.ArrayList([]const u8) = .empty;
    for (body.blocks) |block| for (block.spans) |span| if (span.marks.link_destination) try destinations.append(a, span.text);
    try testing.expectEqual(@as(usize, 2), destinations.items.len);
    try testing.expectEqualStrings("/first", destinations.items[0]);
    try testing.expectEqualStrings("/inside", destinations.items[1]);
}

test "M23 links malformed constructs and missing references stay locally literal as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "[**bad**](https://x \"unclosed)", "![*bad*](a_(b)", "[**missing**][none]", "[**missing**][unclosed" }) |raw| {
        const source = try std.fmt.allocPrint(a, "{s} **valid**", .{raw});
        const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, source));
        var visible: std.ArrayList(u8) = .empty;
        for (body.blocks[0].spans) |span| {
            try visible.appendSlice(a, span.text);
            if (span.source.start < raw.len) try testing.expect(!span.marks.strong and !span.marks.emphasis and !span.marks.link_destination);
        }
        const expected = try std.fmt.allocPrint(a, "{s} valid", .{raw});
        try testing.expectEqualStrings(expected, visible.items);
    }
}

test "M23 links resolve body local references with first definition and literal unused definitions as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "[Docs][ID]\n![art][id]\n[id][]\n[id]\n[missing][no]\n\n[id]: ../first \"Title\"\n[ID]: /duplicate\n[unused]: /other\n\n```\n[no]: /code\n```";
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
    var count: usize = 0;
    var duplicate = false;
    var unused = false;
    var missing = false;
    for (body.blocks) |block| for (block.spans) |span| {
        if (span.marks.link_destination) {
            count += 1;
            try testing.expectEqualStrings("../first", span.text);
            try testing.expect(span.definition_source != null and span.required_definition != null);
            try testing.expectEqualStrings("[id]: ../first \"Title\"\n", raw[span.required_definition.?.start..span.required_definition.?.end]);
            try testing.expect(span.source.start < span.definition_source.?.start);
        }
        duplicate = duplicate or std.mem.indexOf(u8, span.text, "[ID]: /duplicate") != null;
        unused = unused or std.mem.indexOf(u8, span.text, "[unused]: /other") != null;
        missing = missing or std.mem.indexOf(u8, span.text, "[missing][no]") != null;
        try testing.expect(std.mem.indexOf(u8, span.text, "[id]: ../first") == null);
    };
    try testing.expectEqual(@as(usize, 4), count);
    try testing.expect(duplicate and unused and missing);
}

test "M23 links parse image text titles balanced destinations and bare URL punctuation as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "[**Docs**](../a_(b)/:mask: \"Guide *literal*\") ![diagram](images/a.png 'Title') https://x/a_(b)). `https://code` ABC-123";
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
    var destinations: std.ArrayList([]const u8) = .empty;
    var titles: std.ArrayList([]const u8) = .empty;
    var image = false;
    for (body.blocks) |block| for (block.spans) |span| {
        if (span.marks.link_destination) try destinations.append(a, span.text);
        if (span.marks.link_title) try titles.append(a, span.text);
        if (std.mem.eql(u8, span.text, "image: ")) image = span.generated;
        if (std.mem.eql(u8, span.text, "Docs")) try testing.expect(span.marks.strong and span.marks.link_label);
    };
    try testing.expectEqual(@as(usize, 3), destinations.items.len);
    try testing.expectEqualStrings("../a_(b)/:mask:", destinations.items[0]);
    try testing.expectEqualStrings("images/a.png", destinations.items[1]);
    try testing.expectEqualStrings("https://x/a_(b)", destinations.items[2]);
    try testing.expectEqualStrings("\"Guide *literal*\"", titles.items[0]);
    try testing.expectEqualStrings("'Title'", titles.items[1]);
    try testing.expect(image);
}

test "M23 containers project mixed list nesting and quote paragraphs as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, "4. first\n    continuation\n    - child\n        8. grandchild\n1. second\n\n> quoted\n> continuation\n>> deeper\n\n1) literal"));
    const expected = [_][]const u8{ "first continuation", "child", "grandchild", "second", "", "quoted continuation", "deeper", "", "1) literal" };
    try testing.expectEqual(expected.len, body.blocks.len);
    for (body.blocks, expected) |block, text| {
        var visible: std.ArrayList(u8) = .empty;
        for (block.spans) |span| try visible.appendSlice(a, span.text);
        try testing.expectEqualStrings(text, visible.items);
    }
}

test "M23 containers keep blank line rules malformed markers and code boundaries as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "prose\n- literal\n\n- item\n1. literal switch\n\n7. ordered\n2. next\n\n> - quoted\n>     ~~~zig\n>     a\tb **literal**\n>     ~~~\n>     continuation\n>\n>         indented\n>\n>     ```\n>     unfinished\n\noutside";
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
    var codes: usize = 0;
    var seven = false;
    var eight = false;
    for (body.blocks) |block| {
        if (block.marker) |marker| if (marker == .number) {
            seven = seven or marker.number == 7;
            eight = eight or marker.number == 8;
        };
        if (block.kind == .code) {
            codes += 1;
            try testing.expectEqual(@as(usize, 1), block.quotes);
            if (codes == 1) {
                try testing.expectEqualStrings("a\tb **literal**\n", block.spans[0].text);
                try testing.expectEqualStrings(">     ~~~zig\n", raw[block.fences.?[0].start..block.fences.?[0].end]);
            } else if (codes == 2) try testing.expectEqualStrings("indented\n", block.spans[0].text) else {
                try testing.expectEqualStrings("unfinished\n", block.spans[0].text);
                try testing.expectEqual(block.fences.?[1].start, block.fences.?[1].end);
            }
        }
    }
    try testing.expect(seven and eight);
    try testing.expectEqual(@as(usize, 3), codes);
    var first: std.ArrayList(u8) = .empty;
    for (body.blocks[0].spans) |span| try first.appendSlice(a, span.text);
    try testing.expectEqualStrings("prose - literal", first.items);
    try testing.expectEqualStrings("1. literal switch", body.blocks[3].spans[0].text);
}

test "M23 containers keep inline styles across joined authored lines as project behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, "> - **first\n>     second**\n>\n> Title\n> ====="));
    var visible: std.ArrayList(u8) = .empty;
    for (body.blocks[0].spans) |span| if (!span.hidden) {
        try testing.expect(span.marks.strong);
        try visible.appendSlice(a, span.text);
    };
    try testing.expectEqualStrings("first second", visible.items);
    try testing.expect(body.blocks[2].kind == .heading);
    try testing.expect(body.blocks[2].hidden_line != null);
}

test "M23 literal fences hide only valid delimiters and retain code bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, "**before**\n\n  ~~~~zig extra\r\n  \t*x* :mask: <b>  \r\n  ~~~\n  ````\n  ~~~~~ \r\n**after**"));
    var visible: std.ArrayList(u8) = .empty;
    for (body.blocks[2].spans) |span| try visible.appendSlice(a, span.text);
    try testing.expectEqualStrings("\t*x* :mask: <b>  \n~~~\n````\n", visible.items);
    try testing.expect(body.blocks[3].spans[1].marks.strong);
}

test "M23 literal unclosed fences close for display without adding authored bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "```text\n:mask: **literal**", "~~~text\n:mask: **literal**", "> ```text\n> :mask: **literal**\noutside", "- ```text\n    :mask: **literal**\noutside" }) |raw| {
        const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, raw));
        const block = body.blocks[0];
        try testing.expect(block.kind == .code);
        try testing.expectEqualStrings("text", block.fence_identifier);
        const end = std.mem.indexOf(u8, raw, "outside") orelse raw.len;
        try testing.expectEqual(end, block.fences.?[1].start);
        try testing.expectEqual(end, block.fences.?[1].end);
        var visible: std.ArrayList(u8) = .empty;
        for (block.spans) |span| {
            try visible.appendSlice(a, span.text);
            try testing.expect(!span.marks.strong and !span.marks.emphasis);
        }
        try testing.expectEqualStrings(if (end == raw.len) ":mask: **literal**" else ":mask: **literal**\n", visible.items);
        try testing.expectEqualStrings(raw, body.text.visible);
        if (end < raw.len) try testing.expectEqualStrings("outside", body.blocks[1].spans[0].text);
    }
}

test "terminal text: a control sequence at a line start leaves block-level Markdown as without it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "\x1b[31m# Title\nbody", "# Title\nbody" },
        .{ "\x1b]0;x\x07    code\n\nafter", "    code\n\nafter" },
        .{ "\u{9b}m- item\n\x1bPx\x07y\x1b\\- next", "- item\n- next" },
        .{ "\u{9d}t\x07```\ncode\n\x1b[0m```", "```\ncode\n```" },
        .{ "> quote\n\x1b]0;x\u{85}y\x07> more", "> quote\n> more" },
        .{ "Title\n\x1b[m===", "Title\n===" },
        .{ "\u{98}one\x1b]x\u{9c}- end\n\n\u{98}two\x1b]y\x07# end", "one- end\n\ntwo# end" },
    };
    for (cases) |case| {
        errdefer std.debug.print("raw {any}\n", .{case[0]});
        const filtered = try ReviewBody.parse(a, try terminal_text.sanitize(a, case[0]));
        const plain = try ReviewBody.parse(a, try terminal_text.sanitize(a, case[1]));
        try testing.expectEqualStrings(plain.text.visible, filtered.text.visible);
        try testing.expectEqual(plain.blocks.len, filtered.blocks.len);
        for (plain.blocks, filtered.blocks) |expected, actual| {
            try testing.expectEqual(std.meta.activeTag(expected.kind), std.meta.activeTag(actual.kind));
            try testing.expectEqual(expected.spans.len, actual.spans.len);
            for (expected.spans, actual.spans) |want, got| try testing.expectEqualStrings(want.text, got.text);
        }
    }
}

test "M23 literal indented code removes four columns and preserves remaining whitespace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, "\t\tfirst  \r\n  \t  second\n    \tthird\n \t\r\n    fourth\n\n**after**"));
    var visible: std.ArrayList(u8) = .empty;
    for (body.blocks[0].spans) |span| try visible.appendSlice(a, span.text);
    try testing.expectEqualStrings("\tfirst  \n  second\n\tthird\n\nfourth\n", visible.items);
    try testing.expect(body.blocks[0].fences == null);
    try testing.expect(body.blocks[2].spans[1].marks.strong);
    const malformed = try ReviewBody.parse(a, try terminal_text.sanitize(a, "**before**\n~~~~zig\n**literal**\n```\n~~~"));
    try testing.expect(malformed.blocks[0].spans[1].marks.strong);
    visible.items.len = 0;
    for (malformed.blocks[1].spans) |span| try visible.appendSlice(a, span.text);
    try testing.expectEqualStrings("**literal**\n```\n~~~", visible.items);
    try testing.expect(malformed.blocks[1].kind == .code);
    try testing.expectEqual(malformed.text.visible.len, malformed.blocks[1].fences.?[1].start);
    try testing.expectEqual(malformed.text.visible.len, malformed.blocks[1].fences.?[1].end);
}

test "M23 inline emphasis respects delimiter runs, escapes, and intraword underscores" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const examples = [_]struct { authored: []const u8, visible: []const u8, combined: []const u8 = "" }{
        .{ .authored = "snake_case_name __bold__ _italic_", .visible = "snake_case_name bold italic" },
        .{ .authored = "*outer **both** end*", .visible = "outer both end", .combined = "both" },
        .{ .authored = "**outer *both* end**", .visible = "outer both end", .combined = "both" },
        .{ .authored = "***both***", .visible = "both", .combined = "both" },
        .{ .authored = "\\*literal\\* **valid** *broken", .visible = "*literal* valid *broken" },
        .{ .authored = "plain * spaced * and a_b_c", .visible = "plain * spaced * and a_b_c" },
        .{ .authored = "\\:mask: <tag> &amp; ABC-123 {color:red}", .visible = ":mask: <tag> &amp; ABC-123 {color:red}" },
        .{ .authored = "[**a\\]b**](url)", .visible = "a]burl" },
        .{ .authored = "[`a]b`](url)", .visible = "a]burl" },
    };
    for (examples) |example| {
        const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, example.authored));
        var visible: std.ArrayList(u8) = .empty;
        var combined = example.combined.len == 0;
        for (body.blocks) |block| for (block.spans) |span| {
            try visible.appendSlice(a, span.text);
            if (std.mem.eql(u8, span.text, example.combined) and span.marks.strong and span.marks.emphasis) combined = true;
        };
        try testing.expectEqualStrings(example.visible, visible.items);
        try testing.expect(combined);
        try testing.expectEqualStrings(example.authored, body.text.visible);
    }
}

test "M23 inline code and styled links keep literal text and complete authored ranges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "**_~~[`  *literal* <b> &amp; :mask:  `](https://x)~~_**";
    const body = try ReviewBody.parse(a, try terminal_text.sanitize(a, source));
    var visible: std.ArrayList(u8) = .empty;
    var offset: usize = 0;
    var saw_code = false;
    for (body.blocks[0].spans) |span| {
        try testing.expectEqual(offset, span.source.start);
        offset = span.source.end;
        try visible.appendSlice(a, span.text);
        if (span.marks.inline_code) {
            try testing.expect(span.marks.strong and span.marks.emphasis and span.marks.strikethrough and span.marks.link_label);
            try testing.expectEqualStrings("  *literal* <b> &amp; :mask:  ", span.text);
            saw_code = true;
        }
    }
    try testing.expectEqual(source.len, offset);
    try testing.expect(saw_code);
    try testing.expectEqualStrings("  *literal* <b> &amp; :mask:  https://x", visible.items);
    const malformed = try ReviewBody.parse(a, try terminal_text.sanitize(a, "``with `tick` inside`` **valid** `unclosed"));
    var text: std.ArrayList(u8) = .empty;
    for (malformed.blocks[0].spans) |span| try text.appendSlice(a, span.text);
    try testing.expectEqualStrings("with `tick` inside valid `unclosed", text.items);
}

test "M23 inline parsing releases partial bodies after allocation failure" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const text = try terminal_text.sanitize(allocator, "# *Heading* ##\n\nSetext\n=====\n\nfirst\r\nsecond  \nthird\n\n**_~~[`literal`](url)~~_**\n\n```suggestion\ncode\n```\n\n  ~~~~zig\n  \tcode\n  ~~~~~\n\n    code\n\n    more\n\n> 4. item\n>     **continued**\n>     - child\n>         ~~~zig\n>         code\n>         ~~~\n>         ```\n>         unclosed\n\n```suggestion\nunclosed");
            defer text.deinit(allocator);
            const body = try ReviewBody.parse(allocator, text);
            defer {
                for (body.blocks) |block| allocator.free(block.spans);
                allocator.free(body.blocks);
            }
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "ReviewBody parses supported structure while retaining authored ranges" {
    const source = "\n# Heading\n\nA **strong and _nested_** [link](https://x).\n\n```suggestion\n*x*\n\n```\n";
    const body = try ReviewBody.parse(testing.allocator, try terminal_text.sanitize(testing.allocator, source));
    defer {
        for (body.blocks) |block| if (block.spans.len > 0) testing.allocator.free(block.spans);
        testing.allocator.free(body.blocks);
    }
    try testing.expectEqual(@as(usize, 5), body.blocks.len);
    try testing.expect(body.blocks[0].kind == .heading);
    try testing.expectEqual(@as(u3, 1), body.blocks[0].kind.heading);
    try testing.expect(body.blocks[1].kind == .spacer);
    try testing.expect(body.blocks[2].kind == .paragraph);
    try testing.expect(body.blocks[4].kind == .suggestion);
    try testing.expectEqualStrings("*x*\n\n", body.blocks[4].spans[0].text);
    try testing.expectEqualStrings(source, body.text.visible);
    var saw_nested = false;
    var saw_destination = false;
    for (body.blocks[2].spans) |span| {
        if (span.marks.strong and span.marks.emphasis) saw_nested = true;
        if (span.marks.link_destination and std.mem.eql(u8, span.text, "https://x")) saw_destination = true;
    }
    try testing.expect(saw_nested);
    try testing.expect(saw_destination);
}

test "M23 inline unclosed Suggestion keeps earlier formatting and literal code content" {
    const source = "**before**\n```suggestion\n**still literal**";
    const body = try ReviewBody.parse(testing.allocator, try terminal_text.sanitize(testing.allocator, source));
    defer {
        for (body.blocks) |block| testing.allocator.free(block.spans);
        testing.allocator.free(body.blocks);
    }
    try testing.expectEqual(@as(usize, 2), body.blocks.len);
    try testing.expect(body.blocks[0].kind == .paragraph);
    try testing.expect(body.blocks[0].spans[1].marks.strong);
    try testing.expect(body.blocks[1].kind == .suggestion);
    try testing.expectEqualStrings("**still literal**", body.blocks[1].spans[0].text);
    try testing.expectEqualStrings(source, body.text.visible);
    try testing.expectEqual(source.len, body.blocks[1].fences.?[1].start);
    try testing.expectEqual(source.len, body.blocks[1].fences.?[1].end);
}

/// One grapheme for each UTF-8 scalar.
const scalar_metrics: CellMetrics = .{ .ptr = &scalar_context, .vtable = &.{ .next = scalarNext } };
const scalar_context: u8 = 0;
fn scalarNext(_: *const anyopaque, text: []const u8) @import("cell_metrics.zig").Measurement {
    return .{ .byte_len = std.unicode.utf8ByteSequenceLength(text[0]) catch |err| switch (err) {
        error.Utf8InvalidStartByte => 1,
    }, .cell_width = 1 };
}

fn expectExcerpt(expected: []const u8, raw: []const u8, names: *const MentionNames, max_bytes: usize) !void {
    const sanitized = try terminal_text.sanitize(testing.allocator, raw);
    defer sanitized.deinit(testing.allocator);
    const body = try ReviewBody.parseWithMentions(testing.allocator, sanitized, names);
    defer freeBlocks(testing.allocator, body.blocks);
    const text = try excerpt(testing.allocator, body, max_bytes, scalar_metrics);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "M29 overview the excerpt applies mention names and collapses whitespace" {
    const names = try MentionNames.init(&[_]MentionName{.{ "id", "@Ada" }}, testing.allocator);
    defer names.deinit(testing.allocator);
    try expectExcerpt("Ask @Ada about this", "\n\n  Ask   @{id}\t about this  \nsecond line", &names, 200);
    try expectExcerpt("Title", "# **Title**\n\nbody", &names, 200);
    try expectExcerpt("Who Role", "| Who | Role |\n| --- | --- |\n| Ada | Lead |", &names, 200);
    try expectExcerpt("alt", "![alt](<>)", &names, 200);
}

test "M29 overview the excerpt separates a link destination and title like the ReviewCard" {
    try expectExcerpt("See docs ‹/guide› \"Guide\" now", "See [docs](/guide \"Guide\") now", &.{}, 200);
    try expectExcerpt("See https://example.com now", "See https://example.com now", &.{}, 200);
}

test "M29 overview the excerpt stops at the byte limit on a grapheme boundary and ends with …" {
    const raw = "a" ** 199 ++ "é and more";
    try expectExcerpt("a" ** 199 ++ "…", raw, &.{}, 200);
    try expectExcerpt("a" ** 199 ++ "é…", raw, &.{}, 201);
    try expectExcerpt("ab…", "ab cd", &.{}, 3);
    try expectExcerpt("ab cd", "ab cd", &.{}, 5);
    try expectExcerpt("red text", "\x1b[31mred\x1b[0m text\x07", &.{}, 200);
}

test "M29 overview the excerpt names a Suggestion and falls back to code" {
    try expectExcerpt("suggestion", "```suggestion\nconst a = 1;\n```", &.{}, 200);
    try expectExcerpt("const a = 1;", "```zig\n\n   const   a = 1;\nnext\n```", &.{}, 200);
    try expectExcerpt("prose", "```zig\ncode\n```\n\nprose", &.{}, 200);
    try expectExcerpt("", "", &.{}, 200);
    try expectExcerpt("", "  \n\n ", &.{}, 200);
}
