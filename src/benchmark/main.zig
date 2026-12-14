const std = @import("std");
const bbr = @import("bbr");
const builtin = @import("builtin");
const harness = @import("harness.zig");
const synthetic = @import("synthetic.zig");
const diff_parse = @import("diff_parse.zig");
const buffer_projection = @import("buffer_projection.zig");
const buffer_navigation = @import("buffer_navigation.zig");
const comment_anchors = @import("comment_anchors.zig");
const intraline = @import("intraline.zig");
const side_by_side_matching = @import("side_by_side_matching.zig");
const span_projection = @import("span_projection.zig");
const highlight = @import("highlight.zig");
const cell_width = @import("cell_width.zig");
const frame_paint = @import("frame_paint.zig");
const p1_actions = @import("p1_actions.zig");
const tui = @import("benchmark_tui");
const TreeSitterHighlighter = @import("benchmark_highlight").TreeSitterHighlighter;

pub fn main(init: std.process.Init) !void {
    bbr.stdout.write(init.io, run, .{init}) catch |err| switch (err) {
        error.StdoutClosed => {},
        else => return err,
    };
}

fn run(writer: *std.Io.Writer, init: std.process.Init) !void {
    errdefer writer.flush() catch |err| switch (err) {
        error.WriteFailed => {},
    };

    var arguments = init.minimal.args.iterate();
    _ = arguments.next();
    var selected = arguments.next();
    var repeat_count: ?usize = null;
    if (selected != null and std.mem.eql(u8, selected.?, "--repeat")) {
        repeat_count = try std.fmt.parseInt(usize, arguments.next() orelse return error.MissingRepeatCount, 10);
        if (repeat_count.? == 0) return error.InvalidRepeatCount;
        selected = arguments.next() orelse return error.MissingBenchmark;
    }
    if (arguments.next() != null) return error.TooManyArguments;

    const calibrations = try harness.calibrate(init.gpa, init.io);
    const host_cpu = try hostCpu(init.gpa, init.io);
    defer init.gpa.free(host_cpu);
    try writer.print(
        "host_os={s} host_arch={s} host_cpu={s} target_cpu={s} zig={s} mode={s} samples={d} warmups={d} instruction_ceiling={d:.2} memory_ceiling_bytes_per_second={d:.2} sizeof_line={d} sizeof_span={d} sizeof_row={d} sizeof_visual_row={d}\n",
        .{
            @tagName(builtin.os.tag),
            @tagName(builtin.cpu.arch),
            host_cpu,
            builtin.cpu.model.name,
            builtin.zig_version_string,
            @tagName(builtin.mode),
            harness.sample_count,
            harness.warmup_count,
            calibrations.instruction_units_per_second,
            calibrations.memory_bytes_per_second,
            p1_actions.line_size,
            p1_actions.span_size,
            p1_actions.row_size,
            p1_actions.visual_row_size,
        },
    );

    const raw = try synthetic.largeDiff(init.gpa);
    defer init.gpa.free(raw);
    var parsed_arena = std.heap.ArenaAllocator.init(init.gpa);
    defer parsed_arena.deinit();
    const parsed = try bbr.diff.parse(parsed_arena.allocator(), raw);
    const projection_context: buffer_projection.Context = .{ .diff = parsed };
    const span_raw = try synthetic.highlightedDiff(init.gpa, 5_000);
    defer init.gpa.free(span_raw);
    var span_arena = std.heap.ArenaAllocator.init(init.gpa);
    defer span_arena.deinit();
    const span_diff = try bbr.diff.parse(span_arena.allocator(), span_raw);
    const sparse_spans = try fixtureSpans(span_arena.allocator(), 5_000, 20);
    const dense_spans = try fixtureSpans(span_arena.allocator(), 5_000, 1);
    const sparse_highlights = [_]bbr.highlight.FileHighlights{.{ .old = .{ .spans = sparse_spans }, .new = .{ .spans = sparse_spans } }};
    const dense_highlights = [_]bbr.highlight.FileHighlights{.{ .old = .{ .spans = dense_spans }, .new = .{ .spans = dense_spans } }};
    var navigation_arena = std.heap.ArenaAllocator.init(init.gpa);
    defer navigation_arena.deinit();
    const navigation_context: buffer_navigation.Context = .{
        .buffer = try buffer_projection.run(navigation_arena.allocator(), init.gpa, &projection_context),
    };
    var comment_arena = std.heap.ArenaAllocator.init(init.gpa);
    defer comment_arena.deinit();
    const comment_contexts = try commentAnchorContexts(comment_arena.allocator(), parsed);
    const highlight_javascript_4k = try sourceFixture(init.gpa, 4 * 1024, "export function calculate(value) { return value + 1; }\n");
    defer init.gpa.free(highlight_javascript_4k);
    const highlight_javascript_100k = try sourceFixture(init.gpa, 100 * 1024, "export function calculate(value) { return value + 1; }\n");
    defer init.gpa.free(highlight_javascript_100k);
    const highlight_javascript_1m = try sourceFixture(init.gpa, 1024 * 1024, "export function calculate(value) { return value + 1; }\n");
    defer init.gpa.free(highlight_javascript_1m);
    const highlight_javascript_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, "export function calculate(value) { return value + 1; }\n");
    defer init.gpa.free(highlight_javascript_2m);
    const highlight_typescript_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, "interface Value { count: number }\nconst value: Value = { count: 1 };\n");
    defer init.gpa.free(highlight_typescript_2m);
    const highlight_tsx_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, "const App = ({name}: {name: string}) => <main>{name}</main>;\n");
    defer init.gpa.free(highlight_tsx_2m);
    const highlight_css_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, ".card:hover { color: rgb(1, 2, 3); }\n");
    defer init.gpa.free(highlight_css_2m);
    const highlight_go_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, "package main\nfunc value() int { return 1 }\n");
    defer init.gpa.free(highlight_go_2m);
    const highlight_bash_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, "name=world\necho \"hello ${name}\"\n");
    defer init.gpa.free(highlight_bash_2m);
    const highlight_json_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, "{\"nested\": {\"ready\": true}, \"items\": [1, 2]}\n");
    defer init.gpa.free(highlight_json_2m);
    const highlight_yaml_2m = try sourceFixture(init.gpa, 2 * 1024 * 1024, "service:\n  enabled: true\n  ports: [80, 443]\n");
    defer init.gpa.free(highlight_yaml_2m);
    const highlight_markdown_1m = try sourceFixture(init.gpa, 1024 * 1024, "## Part\n\nA paragraph with `code`, [a link](https://example.com), and *emphasis*.\n\n");
    defer init.gpa.free(highlight_markdown_1m);
    const cell_width_content = try asciiFixture(init.gpa, 1024 * 1024);
    defer init.gpa.free(cell_width_content);
    const search_query = try sourceFixture(init.gpa, 256, "a");
    defer init.gpa.free(search_query);
    const search_ascii = try sourceFixture(init.gpa, 1024, "a");
    defer init.gpa.free(search_ascii);
    const search_long = try sourceFixture(init.gpa, 4096, "a");
    defer init.gpa.free(search_long);
    const search_unicode_query = try sourceFixture(init.gpa, 256 * "界".len, "界");
    defer init.gpa.free(search_unicode_query);
    const search_unicode = try sourceFixture(init.gpa, 1024 * "界".len, "界");
    defer init.gpa.free(search_unicode);
    var frame_paint_context = try frame_paint.Context.init(init.gpa);
    defer frame_paint_context.deinit(init.gpa);
    var tree_sitter_highlighter = TreeSitterHighlighter.init(init.gpa, init.io, null, null, .{});
    defer tree_sitter_highlighter.deinit();
    const highlight_benchmarks = [_]struct { name: []const u8, context: highlight.Context }{
        .{ .name = "highlight_javascript_4k", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.js", .content = highlight_javascript_4k } },
        .{ .name = highlight.name, .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.js", .content = highlight_javascript_100k } },
        .{ .name = "highlight_javascript_1m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.js", .content = highlight_javascript_1m } },
        .{ .name = "highlight_javascript_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.js", .content = highlight_javascript_2m } },
        .{ .name = "highlight_typescript_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.ts", .content = highlight_typescript_2m } },
        .{ .name = "highlight_tsx_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.tsx", .content = highlight_tsx_2m } },
        .{ .name = "highlight_css_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.css", .content = highlight_css_2m } },
        .{ .name = "highlight_go_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.go", .content = highlight_go_2m } },
        .{ .name = "highlight_bash_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.sh", .content = highlight_bash_2m } },
        .{ .name = "highlight_json_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.json", .content = highlight_json_2m } },
        .{ .name = "highlight_yaml_2m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.yaml", .content = highlight_yaml_2m } },
        .{ .name = "highlight_markdown_1m", .context = .{ .highlighter = &tree_sitter_highlighter, .path = "benchmark.md", .content = highlight_markdown_1m } },
    };
    const whole_file_blob = try sourceFixture(init.gpa, 100 * 1024, "const value = 1;\n");
    defer init.gpa.free(whole_file_blob);
    const whole_file_blobs = [_]bbr.diff.FileBlob{.{ .new = whole_file_blob }};
    const whole_file_context: p1_actions.WholeFileContext = .{ .diff = span_diff, .blobs = &whole_file_blobs };
    const review_bodies_context: p1_actions.ReviewBodiesContext = .{
        .body = "## Review\n\nThis **change** keeps [the contract](https://example.test).\n\n```suggestion\nconst value = 2;\n```\n",
        .count = 4_000,
    };
    var visual_rows_arena = std.heap.ArenaAllocator.init(init.gpa);
    defer visual_rows_arena.deinit();
    const unified_source_rows = try p1_actions.sourceRows(visual_rows_arena.allocator(), &ascii_source_texts, 50_000, .unified);
    const side_by_side_source_rows = try p1_actions.sourceRows(visual_rows_arena.allocator(), &ascii_source_texts, 50_000, .side_by_side);
    const unicode_source_rows = try p1_actions.sourceRows(visual_rows_arena.allocator(), &unicode_source_texts, 50_000, .unified);
    const file_tree_tallies = try tui.buffer.fileTallies(comment_arena.allocator(), parsed, comment_contexts[2].threads, comment_contexts[2].drafts, .{ .drafts = comment_contexts[2].drafts });
    const file_tree_reads = try comment_arena.allocator().alloc(tui.file_tree.FileReadEntry, parsed.files.len);
    @memset(file_tree_reads, .{});
    const file_tree_context: p1_actions.FileTreeContext = .{ .diff = parsed, .tallies = file_tree_tallies, .reads = file_tree_reads };
    var matched = false;
    if (selected == null or std.mem.eql(u8, selected.?, frame_paint.name)) {
        matched = true;
        if (repeat_count) |count| try harness.repeat(
            writer,
            init.gpa,
            frame_paint.name,
            count,
            &frame_paint_context,
            frame_paint.run,
            frame_paint.checksum,
        ) else try harness.run(
            writer,
            init.io,
            init.gpa,
            calibrations,
            frame_paint.name,
            .instruction_throughput,
            @as(usize, frame_paint_context.screen.width) * frame_paint_context.screen.height,
            &frame_paint_context,
            frame_paint.run,
            frame_paint.checksum,
        );
    }
    if (selected == null or std.mem.eql(u8, selected.?, cell_width.name)) {
        matched = true;
        if (repeat_count) |count| try harness.repeat(
            writer,
            init.gpa,
            cell_width.name,
            count,
            cell_width_content,
            cell_width.run,
            cell_width.checksum,
        ) else try harness.run(
            writer,
            init.io,
            init.gpa,
            calibrations,
            cell_width.name,
            .instruction_throughput,
            cell_width_content.len,
            cell_width_content,
            cell_width.run,
            cell_width.checksum,
        );
    }
    for (&highlight_benchmarks) |*benchmark| {
        if (selected == null or std.mem.eql(u8, selected.?, benchmark.name)) {
            matched = true;
            if (repeat_count) |count| try harness.repeatSplit(
                writer,
                init.gpa,
                benchmark.name,
                count,
                .arena,
                &benchmark.context,
                highlight.runSplit,
                highlight.checksum,
            ) else try harness.runSplit(
                writer,
                init.io,
                init.gpa,
                calibrations,
                benchmark.name,
                .instruction_throughput,
                benchmark.context.content.len,
                .arena,
                &benchmark.context,
                highlight.runSplit,
                highlight.checksum,
            );
        }
    }
    if (selected == null or std.mem.eql(u8, selected.?, "highlight_equal_javascript_100k")) {
        matched = true;
        if (repeat_count) |count| try harness.repeat(writer, init.gpa, "highlight_equal_javascript_100k", count, &highlight_benchmarks[1].context, highlight.runEqualPair, highlight.pairChecksum) else try harness.run(writer, init.io, init.gpa, calibrations, "highlight_equal_javascript_100k", .instruction_throughput, highlight_javascript_100k.len * 2, &highlight_benchmarks[1].context, highlight.runEqualPair, highlight.pairChecksum);
    }
    if (selected == null or std.mem.eql(u8, selected.?, "review_body_parse_4000")) {
        matched = true;
        if (repeat_count) |count| try harness.repeat(writer, init.gpa, "review_body_parse_4000", count, &review_bodies_context, p1_actions.reviewBodies, p1_actions.scalarChecksum) else try harness.run(writer, init.io, init.gpa, calibrations, "review_body_parse_4000", .instruction_throughput, review_bodies_context.body.len * review_bodies_context.count, &review_bodies_context, p1_actions.reviewBodies, p1_actions.scalarChecksum);
    }
    if (selected == null or std.mem.eql(u8, selected.?, "whole_file_line_starts_5000")) {
        matched = true;
        if (repeat_count) |count| try harness.repeatSplit(writer, init.gpa, "whole_file_line_starts_5000", count, .reclaimable, &whole_file_context, p1_actions.wholeFile, p1_actions.bufferChecksum) else try harness.runSplit(writer, init.io, init.gpa, calibrations, "whole_file_line_starts_5000", .memory_bandwidth, whole_file_blob.len, .reclaimable, &whole_file_context, p1_actions.wholeFile, p1_actions.bufferChecksum);
    }
    const visual_benchmarks = [_]struct { name: []const u8, context: p1_actions.VisualRowsContext }{
        .{ .name = "visual_rows_terminal_wide_50000", .context = .{ .rows = unified_source_rows } },
        .{ .name = "visual_rows_terminal_narrow_50000", .context = .{ .rows = unified_source_rows, .width = 40 } },
        .{ .name = "visual_rows_terminal_side_by_side_50000", .context = .{ .rows = side_by_side_source_rows, .layout = .side_by_side, .width = 160 } },
        .{ .name = "visual_rows_terminal_unicode_50000", .context = .{ .rows = unicode_source_rows } },
    };
    for (&visual_benchmarks) |*benchmark| {
        if (selected == null or std.mem.eql(u8, selected.?, benchmark.name)) {
            matched = true;
            if (repeat_count) |count| try harness.repeat(writer, init.gpa, benchmark.name, count, &benchmark.context, p1_actions.visualRows, p1_actions.visualRowsChecksum) else try harness.run(writer, init.io, init.gpa, calibrations, benchmark.name, .instruction_throughput, benchmark.context.rows.len, &benchmark.context, p1_actions.visualRows, p1_actions.visualRowsChecksum);
        }
    }
    const search_benchmarks = [_]struct { name: []const u8, context: p1_actions.SearchContext }{
        .{ .name = "search_fuzzy_ascii_256x1024", .context = .{ .query = search_query, .candidate = search_ascii } },
        .{ .name = "search_fuzzy_unicode_256x1024", .context = .{ .query = search_unicode_query, .candidate = search_unicode } },
        .{ .name = "search_fuzzy_fallback_256x4096", .context = .{ .query = search_query, .candidate = search_long } },
    };
    for (&search_benchmarks) |*benchmark| {
        if (selected == null or std.mem.eql(u8, selected.?, benchmark.name)) {
            matched = true;
            if (repeat_count) |count| try harness.repeat(writer, init.gpa, benchmark.name, count, &benchmark.context, p1_actions.fuzzySearch, p1_actions.scalarChecksum) else try harness.run(writer, init.io, init.gpa, calibrations, benchmark.name, .instruction_throughput, benchmark.context.candidate.len, &benchmark.context, p1_actions.fuzzySearch, p1_actions.scalarChecksum);
        }
    }
    if (selected == null or std.mem.eql(u8, selected.?, "file_tree_tallies_2000")) {
        matched = true;
        if (repeat_count) |count| try harness.repeat(writer, init.gpa, "file_tree_tallies_2000", count, &file_tree_context, p1_actions.fileTree, p1_actions.fileTreeChecksum) else try harness.run(writer, init.io, init.gpa, calibrations, "file_tree_tallies_2000", .instruction_throughput, parsed.files.len, &file_tree_context, p1_actions.fileTree, p1_actions.fileTreeChecksum);
    }
    if (selected == null or std.mem.eql(u8, selected.?, diff_parse.name)) {
        matched = true;
        if (repeat_count) |count|
            try harness.repeat(writer, init.gpa, diff_parse.name, count, raw, diff_parse.run, diff_parse.checksum)
        else
            try harness.run(writer, init.io, init.gpa, calibrations, diff_parse.name, .memory_bandwidth, raw.len, raw, diff_parse.run, diff_parse.checksum);
    }
    if (selected == null or std.mem.eql(u8, selected.?, buffer_projection.name)) {
        matched = true;
        if (repeat_count) |count| try harness.repeatSplit(
            writer,
            init.gpa,
            buffer_projection.name,
            count,
            .reclaimable,
            &projection_context,
            buffer_projection.run,
            buffer_projection.checksum,
        ) else try harness.runSplit(
            writer,
            init.io,
            init.gpa,
            calibrations,
            buffer_projection.name,
            .memory_bandwidth,
            raw.len,
            .reclaimable,
            &projection_context,
            buffer_projection.run,
            buffer_projection.checksum,
        );
    }
    if (selected == null or std.mem.eql(u8, selected.?, buffer_navigation.name)) {
        matched = true;
        if (repeat_count) |count| try harness.repeat(
            writer,
            init.gpa,
            buffer_navigation.name,
            count,
            &navigation_context,
            buffer_navigation.run,
            buffer_navigation.checksum,
        ) else try harness.run(
            writer,
            init.io,
            init.gpa,
            calibrations,
            buffer_navigation.name,
            .instruction_throughput,
            1_000,
            &navigation_context,
            buffer_navigation.run,
            buffer_navigation.checksum,
        );
    }
    for (&comment_contexts) |*context| {
        var name_buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "comment_anchors_{d}", .{context.threads.len});
        if (selected == null or std.mem.eql(u8, selected.?, name)) {
            matched = true;
            if (repeat_count) |count| try harness.repeatSplit(
                writer,
                init.gpa,
                name,
                count,
                .reclaimable,
                context,
                comment_anchors.run,
                comment_anchors.checksum,
            ) else try harness.runSplit(
                writer,
                init.io,
                init.gpa,
                calibrations,
                name,
                .instruction_throughput,
                parsed.files.len * (context.threads.len + context.drafts.len),
                .reclaimable,
                context,
                comment_anchors.run,
                comment_anchors.checksum,
            );
        }
    }
    const span_benchmarks = [_]struct { name: []const u8, context: span_projection.Context }{
        .{ .name = "span_projection_unified_sparse", .context = .{ .diff = span_diff, .highlights = &sparse_highlights, .layout = .unified } },
        .{ .name = "span_projection_unified_dense", .context = .{ .diff = span_diff, .highlights = &dense_highlights, .layout = .unified } },
        .{ .name = "span_projection_side_by_side_sparse", .context = .{ .diff = span_diff, .highlights = &sparse_highlights, .layout = .side_by_side } },
        .{ .name = "span_projection_side_by_side_dense", .context = .{ .diff = span_diff, .highlights = &dense_highlights, .layout = .side_by_side } },
    };
    for (&span_benchmarks) |*benchmark| {
        if (selected == null or std.mem.eql(u8, selected.?, benchmark.name)) {
            matched = true;
            if (repeat_count) |count| try harness.repeatSplit(
                writer,
                init.gpa,
                benchmark.name,
                count,
                .reclaimable,
                &benchmark.context,
                span_projection.run,
                span_projection.checksum,
            ) else try harness.runSplit(
                writer,
                init.io,
                init.gpa,
                calibrations,
                benchmark.name,
                .instruction_throughput,
                benchmark.context.highlights[0].new.?.spans.len * 5_000,
                .reclaimable,
                &benchmark.context,
                span_projection.run,
                span_projection.checksum,
            );
        }
    }
    for ([_]usize{ 10, 100, 250, 500, 550, 575, 600, 1_000, 2_000, 4_000 }) |part_count| {
        var name_buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "intraline_{d}_parts", .{part_count});
        if (selected == null or std.mem.eql(u8, selected.?, name)) {
            matched = true;
            const line_pair = try synthetic.minifiedLinePair(init.gpa, part_count);
            defer line_pair.deinit(init.gpa);
            if (repeat_count) |count| try harness.repeat(
                writer,
                init.gpa,
                name,
                count,
                &line_pair,
                intraline.run,
                intraline.checksum,
            ) else try harness.run(
                writer,
                init.io,
                init.gpa,
                calibrations,
                name,
                .instruction_throughput,
                part_count * part_count,
                &line_pair,
                intraline.run,
                intraline.checksum,
            );
        }
    }
    for ([_]usize{ 10, 100, 500 }) |line_count| {
        var name_buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "side_by_side_matching_{d}x{d}", .{ line_count, line_count });
        if (selected == null or std.mem.eql(u8, selected.?, name)) {
            matched = true;
            const replacement = try synthetic.replacementBlock(init.gpa, line_count);
            defer init.gpa.free(replacement);
            var replacement_arena = std.heap.ArenaAllocator.init(init.gpa);
            defer replacement_arena.deinit();
            const replacement_diff = try bbr.diff.parse(replacement_arena.allocator(), replacement);
            const context: side_by_side_matching.Context = .{ .diff = replacement_diff };
            if (repeat_count) |count| try harness.repeat(
                writer,
                init.gpa,
                name,
                count,
                &context,
                side_by_side_matching.run,
                side_by_side_matching.checksum,
            ) else try harness.run(
                writer,
                init.io,
                init.gpa,
                calibrations,
                name,
                .instruction_throughput,
                line_count * line_count,
                &context,
                side_by_side_matching.run,
                side_by_side_matching.checksum,
            );
        }
    }
    if (!matched) return error.UnknownBenchmark;
}

fn sourceFixture(allocator: std.mem.Allocator, minimum_bytes: usize, line: []const u8) ![]u8 {
    const line_count = (minimum_bytes + line.len - 1) / line.len;
    const content = try allocator.alloc(u8, line_count * line.len);
    for (0..line_count) |index| @memcpy(content[index * line.len ..][0..line.len], line);
    return content;
}

/// Printable ASCII source of the lengths a review shows, so some Lines wrap
/// at 120 columns and more at 40.
const ascii_source_texts = [_][]const u8{
    "",
    "}",
    "    const value = try allocator.alloc(u8, count);",
    "    if (options.layout == .unified and options.width <= unified_gutter_cols) return buildUnwrappedVisualRows(allocator, rows);",
    "        // A faulty adapter must not make projection loop forever or step beyond the source it was asked to measure, so clamp it.",
    "export const selectReviewSummary = createSelector([selectReview, selectComments, selectDrafts], (review, comments, drafts) => ({ review, total: comments.length + drafts.length }));",
};

/// Source with tabs, combining marks, wide characters, and emoji, so the
/// benchmark shows the grapheme measurement of non-ASCII text.
const unicode_source_texts = [_][]const u8{
    "\tconst name = \"Gr\u{fc}\u{df}e\"; // caf\u{65}\u{301} na\u{ef}ve r\u{e9}sum\u{e9}",
    "    label: \"\u{754c}\u{9762}\u{306e}\u{8a2d}\u{5b9a}\u{3092}\u{4fdd}\u{5b58}\u{3057}\u{307e}\u{3057}\u{305f}\", // \u{4fdd}\u{5b58}\u{5b8c}\u{4e86}\u{306e}\u{30e1}\u{30c3}\u{30bb}\u{30fc}\u{30b8}\u{3092}\u{8868}\u{793a}\u{3059}\u{308b}",
    "    status: \"\u{2705} ready \u{1F469}\u{200D}\u{1F4BB} \u{1F1EC}\u{1F1E7} \u{270C}\u{FE0F}\", // emoji keep two cells in the terminal and never split",
    "\t\treturn x \u{2264} y \u{2014} \u{201C}quoted\u{201D} \u{2026} \u{00A0}non-breaking\u{00A0}space",
};

fn asciiFixture(allocator: std.mem.Allocator, byte_count: usize) ![]u8 {
    const content = try allocator.alloc(u8, byte_count);
    for (content, 0..) |*byte, index| byte.* = "abcdefghijklmnopqrstuvwxyz0123456789"[index % 36];
    return content;
}

fn fixtureSpans(allocator: std.mem.Allocator, line_count: usize, stride: usize) ![]bbr.highlight.Span {
    const spans = try allocator.alloc(bbr.highlight.Span, (line_count + stride - 1) / stride);
    for (spans, 0..) |*span, index| span.* = .{
        .line = @intCast(index * stride + 1),
        .start = 0,
        .end = 5,
        .capture = bbr.highlight.Capture.init(1, "keyword"),
    };
    return spans;
}

fn commentAnchorContexts(allocator: std.mem.Allocator, diff: bbr.diff.Diff) ![3]comment_anchors.Context {
    var contexts: [3]comment_anchors.Context = undefined;
    for ([_]usize{ 0, 100, 2_000 }, 0..) |count, context_index| {
        const comments = try allocator.alloc(bbr.review.Comment, count);
        const threads = try allocator.alloc(bbr.review.Thread, count);
        const drafts = try allocator.alloc(bbr.review.Draft, count);
        const disclosures = try allocator.alloc(comment_anchors.DisclosureKey, count * 2);
        for (0..count) |index| {
            const file = &diff.files[index % diff.files.len];
            const line_count = file.hunks[0].lines.len;
            const line: u32 = @intCast(index % line_count + 1);
            const id: u64 = @intCast(index + 1);
            comments[index] = .{ .id = id, .author = "A", .body = "comment", .anchor = .{ .path = file.new_path, .to = line } };
            threads[index] = .{ .root = &comments[index], .replies = &.{}, .resolved = false };
            drafts[index] = .{ .local_id = id, .kind = .comment, .body = "draft", .anchor = .{ .path = file.new_path, .to = line } };
            disclosures[index * 2] = .{ .review_card = .{ .comment = id } };
            disclosures[index * 2 + 1] = .{ .review_card = .{ .draft = id } };
        }
        contexts[context_index] = .{
            .diff = diff,
            .threads = threads,
            .drafts = drafts,
            .expanded_disclosures = disclosures,
        };
    }
    return contexts;
}

fn hostCpu(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    if (builtin.os.tag != .macos) return allocator.dupe(u8, "unknown");
    const result = std.process.run(allocator, io, .{ .argv = &.{ "sysctl", "-n", "machdep.cpu.brand_string" } }) catch
        return allocator.dupe(u8, "unknown");
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return allocator.dupe(u8, "unknown");
    return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
}
