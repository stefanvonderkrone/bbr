//! Theme — the palette the renderer consults for every cell. Presentation owns
//! it (it speaks in vaxis styles). One `dark` default ships now; selectable
//! themes (catppuccin / gruvbox / solarized / light) are M12.
//!
//! Diff lines get the classic neutral / green / red *backgrounds* (design §2),
//! so the emphasis reads as bands across the pane, not just colored text.

const std = @import("std");
const vaxis = @import("vaxis");
const bbr = @import("bbr");

const LineKind = bbr.diff.LineKind;
const Style = vaxis.Style;
const Color = vaxis.Cell.Color;
const review_card = @import("review_card.zig");
const ThemeId = @import("theme_id.zig").ThemeId;
const view = @import("view.zig");

/// One kind of content on the status row. Each kind has its own Style.
pub const StatusPart = enum { bar, separator, pull_request, title, ref, position, key, hint, drafts, verdict_approved, verdict_changes_requested, verdict_none, message, busy, no_match };

/// One kind of content in the Comment Overview. Each kind has its own Style.
pub const OverviewPart = enum { author, scope, excerpt, resolved, context, query, placeholder, chip, chip_active, message };

/// The status row palette. Its polarity follows the Theme.
pub const StatusBar = struct { bg: Color, fg: Color, muted: Color };

pub const Theme = struct {
    status_bar: StatusBar,
    /// Pair fixed RGB bands with fixed foregrounds in the terminal-owned Theme.
    fixed_band_foregrounds: bool = false,
    /// Frame-owned Pane and Overlay chrome.
    pane_border: Style = .{ .dim = true },
    pane_border_focused: Style = .{ .bold = true },
    overlay_border: Style = .{ .bold = true },
    /// Blue accent for Selected Version chrome and account mentions.
    accent: Color,
    section_rule: Style = .{ .dim = true },
    /// Unchanged lines — terminal default background.
    context: Style,
    /// Added lines — green band.
    added: Style,
    /// Removed lines — red band.
    removed: Style,
    /// The changed run *within* an added line — a brighter green band.
    added_emphasis: Style,
    /// The changed run *within* a removed line — a brighter red band.
    removed_emphasis: Style,
    /// The line-number gutter.
    gutter: Style,
    /// Background for the line under the cursor when it has no diff band (a
    /// context/neutral row): the TUI "cursorline" tint.
    cursor_line: Color,
    /// Signed per-channel nudge applied to a row that *does* carry an rgb band
    /// (added/removed/comment/…) when it's under the cursor, so the band color is
    /// preserved but the row still reads as current. Positive lightens (a dark
    /// theme); a light theme would use a negative value.
    cursor_line_shift: i16,
    /// The dim band on the anchored Diff Lines and ancestor ReviewCards of the
    /// card under the cursor, for a row with no rgb band. A banded row moves by
    /// half of `cursor_line_shift`, so the cursor row stays stronger.
    ancestry_line: Color,
    /// `diff --git` file separator rows.
    file_header: Style,
    /// `@@ … @@` hunk headers.
    hunk_header: Style,
    /// A collapsed-context fold row ("⋯ N unchanged lines ⋯").
    fold: Style,
    /// A file row in the sidebar.
    sidebar_item: Style,
    /// The currently selected sidebar file.
    sidebar_selected: Style,
    /// File-list name color for an added file (green).
    status_added: Color,
    /// File-list name color for a modified file (yellow).
    status_modified: Color,
    /// File-list name color for a removed file (red).
    status_removed: Color,
    /// File-list name color for a renamed file (violet).
    status_renamed: Color,
    /// A woven comment (root).
    comment: Style,
    /// A reply, indented under its root.
    comment_reply: Style,
    /// A ```suggestion block, called out distinctly.
    suggestion: Style,
    /// A pending Draft (the reviewer's own unsent comment). Its foreground
    /// tells it from a published Comment. Every ReviewCard role style has the
    /// `context` background.
    draft: Style,
    /// A reply Draft, indented under whatever it replies to.
    draft_reply: Style,
    /// A Draft whose POST outcome remains unresolved after Duplicate guards. It
    /// takes the red foreground, so it never reads as a plain Draft.
    outcome_unknown: Style,
    outcome_unknown_reply: Style,
    /// The border, Title, and lines of a ReviewCard off the Active Path. It has
    /// the `context` background.
    card_border_dim: Style,
    markdown_italic: Color = .{ .rgb = .{ 0x40, 0xe0, 0xd0 } },
    markdown_bold: Color = .{ .rgb = .{ 0xff, 0xa5, 0x00 } },
    markdown_inline_code: Color = .{ .rgb = .{ 0x90, 0xee, 0x90 } },
    code_background: Color = .{ .rgb = .{ 0x2c, 0x2c, 0x2c } },
    /// A section divider (PR comments / Pending / Outdated).
    section: Style,
    /// Overlay text and fill. Its background is the `context` background.
    picker: Style,
    /// The selected entry of an Overlay list.
    picker_selected: Style,
    /// Overlay header and hint text. Its background is the `context` background.
    picker_query: Style,
    /// Buffer Search overlays replace only the background, so syntax marks remain.
    search_match: Color,
    search_active: Color,
    search_no_match: Color,
    /// Syntax foregrounds. Diff and emphasis continue to own backgrounds.
    syntax_comment: Color,
    syntax_string: Color,
    syntax_keyword: Color,
    syntax_function: Color,
    syntax_type: Color,
    syntax_constant: Color,
    syntax_variable: Color,
    syntax_property: Color,
    syntax_punctuation: Color,
    syntax_tag: Color,

    /// Style for a diff body line of the given kind.
    pub fn lineStyle(self: Theme, kind: LineKind) Style {
        return self.resolveStyle(switch (kind) {
            .context => self.context,
            .added => self.added,
            .removed => self.removed,
        });
    }

    /// Style for the emphasized (changed) run within an added/removed line.
    /// Context lines have no emphasis, so they fall back to their base band.
    pub fn emphasisStyle(self: Theme, kind: LineKind) Style {
        return self.resolveStyle(switch (kind) {
            .context => self.context,
            .added => self.added_emphasis,
            .removed => self.removed_emphasis,
        });
    }

    /// Resolve after foreground/background composition. Terminal palette colors
    /// remain terminal-owned only while the background is terminal-owned too.
    pub fn resolveStyle(self: Theme, base: Style) Style {
        if (!self.fixed_band_foregrounds or base.bg != .rgb) return base;
        var style = base;
        style.fg = switch (base.fg) {
            .default => rgb(0xcd_d6_f4),
            .index => |index| if (index < band_foregrounds.len) rgb(band_foregrounds[index]) else base.fg,
            .rgb => base.fg,
        };
        return style;
    }

    /// Compose a ReviewCard surface, semantic part, and inline Markdown marks.
    /// Cursor focus is applied by the renderer last through `cursorBg`.
    pub fn reviewCardStyle(self: Theme, role: review_card.CardRole, part: review_card.Part, marks: review_card.Marks) Style {
        var style = switch (role) {
            .comment => self.comment,
            .comment_reply => self.comment_reply,
            .deleted_comment, .deleted_reply => blk: {
                var deleted = self.section;
                deleted.dim = true;
                break :blk deleted;
            },
            .draft => self.draft,
            .draft_reply => self.draft_reply,
            .outcome_unknown => self.outcome_unknown,
            .outcome_unknown_reply => self.outcome_unknown_reply,
        };
        switch (part) {
            .suggestion_label, .suggestion_body => style = self.suggestion,
            .disclosure_footer => {
                style.fg = self.section.fg;
                style.dim = true;
            },
            .header => style.bold = true,
            .body, .bottom => style.bold = false,
            .code_body => {
                style = self.context;
                style.bg = self.code_background;
            },
        }
        style.italic = style.italic or marks.emphasis;
        style.bold = style.bold or marks.strong;
        style.strikethrough = style.strikethrough or marks.strikethrough;
        if (marks.inline_code) {
            style.fg = self.markdown_inline_code;
        } else if (marks.mention) {
            style.fg = self.accent;
            style.bold = true;
        } else if (marks.strong) {
            style.fg = self.markdown_bold;
        } else if (marks.emphasis) {
            style.fg = self.markdown_italic;
        }
        if (marks.link_label or marks.link_destination) style.ul_style = .single;
        if (marks.heading_marker or marks.divider) {
            style.fg = self.gutter.fg;
            style.dim = true;
        }
        return self.resolveStyle(style);
    }

    /// A key in the help Overlay: the blue accent in bold on the Overlay
    /// background.
    pub fn helpKeyStyle(self: Theme) Style {
        var style = self.picker;
        style.fg = self.accent;
        style.bold = true;
        return style;
    }

    /// A Scroll Mark keeps the DiffPane content base background.
    pub fn scrollMarkStyle(self: Theme, mark: view.ScrollMark) Style {
        var style: Style = .{ .bg = self.context.bg };
        switch (mark) {
            .buffer_search_hit => {
                style.fg = self.accent;
                style.bold = true;
            },
            .draft => {
                style.fg = self.draft.fg;
                style.bold = true;
            },
            .unresolved_thread => {
                style.fg = self.status_renamed;
                style.bold = true;
            },
            .resolved_thread => {
                style.fg = self.status_added;
                style.dim = true;
            },
            .file_header => style.fg = self.pane_border.fg,
        }
        return style;
    }

    pub fn resolvedThreadStyle(self: Theme) Style {
        return self.resolveStyle(.{ .fg = self.status_added, .bg = self.context.bg, .bold = true });
    }

    /// Every Comment Overview part has the base background. Only the selected
    /// entry gets its own background, from `cursorBg`.
    pub fn overviewStyle(self: Theme, part: OverviewPart, role: review_card.CardRole) Style {
        var style: Style = .{ .fg = self.context.fg, .bg = self.context.bg };
        switch (part) {
            .author => {
                const header = self.reviewCardStyle(role, .header, .{});
                style.fg = header.fg;
                style.bold = header.bold;
            },
            .scope => style.fg = self.section.fg,
            .excerpt, .query => {},
            .resolved => {
                style.fg = self.resolvedThreadStyle().fg;
                style.bold = true;
            },
            .context => style.fg = self.card_border_dim.fg,
            .placeholder, .chip, .message => style.fg = self.gutter.fg,
            .chip_active => {
                style.fg = self.accent;
                style.bold = true;
            },
        }
        return style;
    }

    /// Every status part keeps the bar background, so the whole row reads as one bar.
    pub fn statusStyle(self: Theme, part: StatusPart) Style {
        const bar = self.status_bar;
        var style: Style = .{ .fg = bar.fg, .bg = bar.bg };
        switch (part) {
            .bar, .position => {},
            .separator, .hint => style.fg = bar.muted,
            .pull_request, .key => {
                style.fg = self.accent;
                style.bold = true;
            },
            .title, .message => style.bold = true,
            .ref => style.fg = self.syntax_property,
            .drafts => {
                style.fg = self.draft.fg;
                style.bold = true;
            },
            .verdict_approved => {
                style.fg = self.status_added;
                style.bold = true;
            },
            .verdict_changes_requested => {
                style.fg = self.status_removed;
                style.bold = true;
            },
            .verdict_none => {
                style.fg = bar.muted;
                style.italic = true;
            },
            .busy => {
                style.fg = self.status_modified;
                style.italic = true;
            },
            .no_match => {
                style.fg = self.search_no_match;
                style.bold = true;
            },
        }
        return style;
    }

    /// Highlighted background for a cell on the cursor row. A cell with an rgb
    /// background (a diff band) keeps its hue, nudged by `cursor_line_shift`; a
    /// cell on the terminal-default (or palette) background takes `cursor_line`.
    pub fn cursorBg(self: Theme, base: Color) Color {
        return switch (base) {
            .rgb => |ch| .{ .rgb = .{
                shiftChannel(ch[0], self.cursor_line_shift),
                shiftChannel(ch[1], self.cursor_line_shift),
                shiftChannel(ch[2], self.cursor_line_shift),
            } },
            .index => |index| switch (index) {
                1 => .{ .index = 9 },
                2 => .{ .index = 10 },
                else => self.cursor_line,
            },
            else => self.cursor_line,
        };
    }

    /// Background for a cell in the dim ancestry band. It follows `cursorBg`
    /// with half the shift and `ancestry_line` in place of `cursor_line`.
    pub fn ancestryBg(self: Theme, base: Color) Color {
        return switch (base) {
            .rgb => |ch| .{ .rgb = .{
                shiftChannel(ch[0], @divTrunc(self.cursor_line_shift, 2)),
                shiftChannel(ch[1], @divTrunc(self.cursor_line_shift, 2)),
                shiftChannel(ch[2], @divTrunc(self.cursor_line_shift, 2)),
            } },
            else => self.ancestry_line,
        };
    }

    /// File-list name color for a change status: green add, yellow modify, red
    /// remove, violet rename.
    pub fn statusColor(self: Theme, status: bbr.diff.FileStatus) Color {
        return switch (status) {
            .added => self.status_added,
            .modified => self.status_modified,
            .removed => self.status_removed,
            .renamed => self.status_renamed,
        };
    }

    /// Resolve a preclassified Capture role. Unknown Captures preserve the
    /// line style's existing foreground.
    pub fn captureColor(self: Theme, capture: bbr.highlight.Capture) ?Color {
        return switch (capture.role) {
            .unknown => null,
            .comment => self.syntax_comment,
            .string => self.syntax_string,
            .keyword => self.syntax_keyword,
            .function => self.syntax_function,
            .type => self.syntax_type,
            .constant => self.syntax_constant,
            .variable => self.syntax_variable,
            .property => self.syntax_property,
            .punctuation => self.syntax_punctuation,
            .tag => self.syntax_tag,
        };
    }
};

fn rgb(hex: u24) Color {
    return Color.rgbFromUint(hex);
}

/// Nudge one 0–255 channel by a signed delta, clamped to the byte range.
fn shiftChannel(v: u8, delta: i16) u8 {
    return @intCast(std.math.clamp(@as(i16, v) + delta, 0, 255));
}

/// The default dark theme. Backgrounds are muted so foreground text stays
/// readable; foregrounds are left `default` except where contrast needs it.
pub const dark: Theme = .{
    .status_bar = .{ .bg = rgb(0x20_20_2c), .fg = rgb(0xd0_d0_d0), .muted = rgb(0x80_80_90) },
    .pane_border = .{ .fg = rgb(0x70_70_80), .dim = true },
    .pane_border_focused = .{ .fg = rgb(0xd0_d0_d0), .bold = true },
    .overlay_border = .{ .fg = rgb(0xd0_d0_d0), .bold = true },
    .accent = rgb(0x6c_9c_d0),
    .section_rule = .{ .fg = rgb(0x70_70_80), .dim = true },
    .context = .{},
    .added = .{ .bg = rgb(0x18_32_18) },
    .removed = .{ .bg = rgb(0x3a_18_18) },
    .added_emphasis = .{ .bg = rgb(0x2c_5c_2c) },
    .removed_emphasis = .{ .bg = rgb(0x6c_28_28) },
    .gutter = .{ .fg = rgb(0x80_80_80) },
    .cursor_line = rgb(0x2c_2c_38),
    .cursor_line_shift = 0x1c,
    .ancestry_line = rgb(0x22_22_2c),
    .file_header = .{ .fg = rgb(0xd0_d0_d0), .bold = true },
    .hunk_header = .{ .fg = rgb(0x6c_9c_d0) },
    .fold = .{ .fg = rgb(0x70_70_80), .bg = rgb(0x1a_1a_22) },
    .sidebar_item = .{},
    .sidebar_selected = .{ .bg = rgb(0x30_30_40), .bold = true },
    .status_added = rgb(0x8c_c8_5a),
    .status_modified = rgb(0xd7_af_5f),
    .status_removed = rgb(0xd0_6c_6c),
    .status_renamed = rgb(0xb0_88_e0),
    .comment = .{ .fg = rgb(0xc8_c8_d8) },
    .comment_reply = .{ .fg = rgb(0xc8_c8_d8) },
    .suggestion = .{ .bg = rgb(0x14_28_28), .fg = rgb(0x9c_d0_c0) },
    .draft = .{ .fg = rgb(0xe0_c8_88), .bold = true },
    .draft_reply = .{ .fg = rgb(0xc8_b0_78) },
    .outcome_unknown = .{ .fg = rgb(0xd0_6c_6c), .bold = true },
    .outcome_unknown_reply = .{ .fg = rgb(0xd0_6c_6c) },
    .card_border_dim = .{ .fg = rgb(0x58_58_66) },
    .section = .{ .fg = rgb(0x88_88_a0), .bold = true },
    .picker = .{ .fg = rgb(0xc8_c8_d8) },
    .picker_selected = .{ .bg = rgb(0x3a_3a_52), .fg = rgb(0xff_ff_ff), .bold = true },
    .picker_query = .{ .fg = rgb(0xff_ff_ff), .bold = true },
    .search_match = rgb(0x5a_4a_18),
    .search_active = rgb(0x9a_70_18),
    .search_no_match = rgb(0xd0_6c_6c),
    .syntax_comment = rgb(0x78_78_78),
    .syntax_string = rgb(0x98_c3_79),
    .syntax_keyword = rgb(0xc5_86_c0),
    .syntax_function = rgb(0x61_af_ef),
    .syntax_type = rgb(0xe5_c0_7b),
    .syntax_constant = rgb(0xd1_9a_66),
    .syntax_variable = rgb(0xd4_d4_d4),
    .syntax_property = rgb(0x9c_dc_fe),
    .syntax_punctuation = rgb(0xab_ab_ab),
    .syntax_tag = rgb(0x56_b6_c2),
};

fn fixedTheme(comptime p: struct { bg: u24, fg: u24, surface: u24, surface2: u24, muted: u24, green: u24, red: u24, yellow: u24, blue: u24, violet: u24, teal: u24, light: bool }) Theme {
    return .{
        .status_bar = .{ .bg = rgb(p.surface), .fg = rgb(p.fg), .muted = rgb(p.muted) },
        .pane_border = .{ .fg = rgb(p.muted), .bg = rgb(p.bg), .dim = true },
        .pane_border_focused = .{ .fg = rgb(p.fg), .bg = rgb(p.bg), .bold = true },
        .overlay_border = .{ .fg = rgb(p.fg), .bg = rgb(p.bg), .bold = true },
        .accent = rgb(p.blue),
        .section_rule = .{ .fg = rgb(p.muted), .bg = rgb(p.bg), .dim = true },
        .context = .{ .fg = rgb(p.fg), .bg = rgb(p.bg) },
        .added = .{ .fg = rgb(p.fg), .bg = rgb(if (p.light) 0xd8_ef_d0 else 0x1f_3a_28) },
        .removed = .{ .fg = rgb(p.fg), .bg = rgb(if (p.light) 0xf4_d4_d4 else 0x45_20_28) },
        .added_emphasis = .{ .fg = rgb(p.fg), .bg = rgb(if (p.light) 0xb8_df_aa else 0x32_5a_3c) },
        .removed_emphasis = .{ .fg = rgb(p.fg), .bg = rgb(if (p.light) 0xe9_b0_b0 else 0x6a_30_3a) },
        .gutter = .{ .fg = rgb(p.muted), .bg = rgb(p.bg) },
        .cursor_line = rgb(p.surface2),
        .cursor_line_shift = if (p.light) -18 else 18,
        .ancestry_line = rgb(p.surface),
        .file_header = .{ .fg = rgb(p.fg), .bg = rgb(p.bg), .bold = true },
        .hunk_header = .{ .fg = rgb(p.blue), .bg = rgb(p.bg) },
        .fold = .{ .fg = rgb(p.muted), .bg = rgb(p.surface) },
        .sidebar_item = .{ .fg = rgb(p.fg), .bg = rgb(p.bg) },
        .sidebar_selected = .{ .fg = rgb(p.fg), .bg = rgb(p.surface2), .bold = true },
        .status_added = rgb(p.green),
        .status_modified = rgb(p.yellow),
        .status_removed = rgb(p.red),
        .status_renamed = rgb(p.violet),
        .comment = .{ .fg = rgb(p.fg), .bg = rgb(p.bg) },
        .comment_reply = .{ .fg = rgb(p.fg), .bg = rgb(p.bg) },
        .suggestion = .{ .fg = rgb(p.teal), .bg = rgb(p.surface) },
        .draft = .{ .fg = rgb(p.yellow), .bg = rgb(p.bg), .bold = true },
        .draft_reply = .{ .fg = rgb(p.yellow), .bg = rgb(p.bg) },
        .outcome_unknown = .{ .fg = rgb(p.red), .bg = rgb(p.bg), .bold = true },
        .outcome_unknown_reply = .{ .fg = rgb(p.red), .bg = rgb(p.bg) },
        .card_border_dim = .{ .fg = rgb(blend(p.muted, p.bg)), .bg = rgb(p.bg) },
        .markdown_italic = rgb(if (p.light) 0x00_80_80 else 0x40_e0_d0),
        .markdown_bold = rgb(if (p.light) 0xa6_50_00 else 0xff_a5_00),
        .markdown_inline_code = rgb(if (p.light) 0x20_7a_36 else 0x90_ee_90),
        .code_background = rgb(p.surface2),
        .section = .{ .fg = rgb(p.muted), .bg = rgb(p.bg), .bold = true },
        .picker = .{ .fg = rgb(p.fg), .bg = rgb(p.bg) },
        .picker_selected = .{ .fg = rgb(p.fg), .bg = rgb(p.surface2), .bold = true },
        .picker_query = .{ .fg = rgb(p.fg), .bg = rgb(p.bg), .bold = true },
        .search_match = rgb(if (p.light) 0xff_ef_a8 else 0x5a_4a_18),
        .search_active = rgb(if (p.light) 0xff_cf_58 else 0x9a_70_18),
        .search_no_match = rgb(p.red),
        .syntax_comment = rgb(p.muted),
        .syntax_string = rgb(p.green),
        .syntax_keyword = rgb(p.violet),
        .syntax_function = rgb(p.blue),
        .syntax_type = rgb(p.yellow),
        .syntax_constant = rgb(p.yellow),
        .syntax_variable = rgb(p.fg),
        .syntax_property = rgb(p.teal),
        .syntax_punctuation = rgb(p.muted),
        .syntax_tag = rgb(p.red),
    };
}

/// Two parts `fg` and one part `bg`, per channel.
fn blend(fg: u24, bg: u24) u24 {
    var result: u24 = 0;
    inline for (.{ 16, 8, 0 }) |shift| {
        const a: u24 = (fg >> shift) & 0xff;
        const b: u24 = (bg >> shift) & 0xff;
        result |= ((2 * a + b) / 3) << shift;
    }
    return result;
}

// Fixed foregrounds for fixed dark bands. Preserve ANSI hues without depending
// on whether the terminal palette supplies light or dark text colors.
const band_foregrounds = [_]u24{
    0xcdd6f4, 0xf38ba8, 0xa6e3a1, 0xf9e2af,
    0x89b4fa, 0xcba6f7, 0x94e2d5, 0xbac2de,
    0xbac2de, 0xf38ba8, 0xa6e3a1, 0xf9e2af,
    0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xa6adc8,
};

// Keep terminal colors on terminal backgrounds. Pair muted RGB bands with
// readable RGB foregrounds through resolveStyle, including cursor and search.
pub const system: Theme = .{
    .status_bar = .{ .bg = .default, .fg = .default, .muted = .{ .index = 8 } },
    .fixed_band_foregrounds = true,
    .pane_border = .{ .fg = .{ .index = 8 }, .dim = true },
    .pane_border_focused = .{ .bold = true },
    .overlay_border = .{ .bold = true },
    .accent = .{ .index = 4 },
    .section_rule = .{ .fg = .{ .index = 8 }, .dim = true },
    .context = .{},
    .added = .{ .bg = dark.added.bg },
    .removed = .{ .bg = dark.removed.bg },
    .added_emphasis = .{ .bg = rgb(0x2c_4c_2c) },
    .removed_emphasis = .{ .bg = dark.removed_emphasis.bg },
    .gutter = .{ .fg = .{ .index = 8 } },
    .cursor_line = rgb(0x30_30_44),
    .cursor_line_shift = 12,
    .ancestry_line = rgb(0x24_24_32),
    .file_header = .{ .bold = true },
    .hunk_header = .{ .fg = .{ .index = 4 } },
    .fold = .{ .fg = .{ .index = 8 } },
    .sidebar_item = .{},
    .sidebar_selected = .{ .reverse = true, .bold = true },
    .status_added = .{ .index = 2 },
    .status_modified = .{ .index = 3 },
    .status_removed = .{ .index = 1 },
    .status_renamed = .{ .index = 5 },
    .comment = .{ .fg = .{ .index = 6 } },
    .comment_reply = .{ .fg = .{ .index = 6 } },
    .suggestion = .{ .fg = .{ .index = 6 } },
    .draft = .{ .fg = .{ .index = 3 }, .bold = true },
    .draft_reply = .{ .fg = .{ .index = 3 } },
    .outcome_unknown = .{ .fg = .{ .index = 1 }, .bold = true },
    .outcome_unknown_reply = .{ .fg = .{ .index = 1 } },
    .card_border_dim = .{ .fg = .{ .index = 8 } },
    .markdown_italic = .{ .index = 6 },
    .markdown_bold = .{ .index = 208 },
    .markdown_inline_code = .{ .index = 2 },
    .code_background = rgb(0x28_28_34),
    .section = .{ .fg = .{ .index = 7 }, .bold = true },
    .picker = .{},
    .picker_selected = .{ .reverse = true, .bold = true },
    .picker_query = .{ .bold = true },
    .search_match = rgb(0x53_46_68),
    .search_active = rgb(0x70_50_18),
    .search_no_match = .{ .index = 1 },
    .syntax_comment = .{ .index = 7 },
    .syntax_string = .{ .index = 2 },
    .syntax_keyword = .{ .index = 5 },
    .syntax_function = .{ .index = 4 },
    .syntax_type = .{ .index = 3 },
    .syntax_constant = .{ .index = 3 },
    .syntax_variable = .default,
    .syntax_property = .{ .index = 6 },
    .syntax_punctuation = .{ .index = 7 },
    .syntax_tag = .{ .index = 1 },
};

pub const light = fixedTheme(.{ .bg = 0xfa_fa_f8, .fg = 0x24_24_24, .surface = 0xee_ee_ea, .surface2 = 0xdd_dd_d8, .muted = 0x72_72_72, .green = 0x2f_7d_32, .red = 0xb3_26_1e, .yellow = 0x8a_62_00, .blue = 0x1d_5f_a7, .violet = 0x73_3f_9b, .teal = 0x0c_72_72, .light = true });
pub const catppuccin_latte = fixedTheme(.{ .bg = 0xef_f1_f5, .fg = 0x4c_4f_69, .surface = 0xe6_e9_ef, .surface2 = 0xcc_d0_da, .muted = 0x8c_8f_a1, .green = 0x40_a0_2b, .red = 0xd2_0f_39, .yellow = 0xdf_8e_1d, .blue = 0x1e_66_f5, .violet = 0x88_39_ef, .teal = 0x17_92_99, .light = true });
pub const catppuccin_frappe = fixedTheme(.{ .bg = 0x30_34_46, .fg = 0xc6_d0_f5, .surface = 0x41_45_59, .surface2 = 0x51_57_6d, .muted = 0x83_8b_a7, .green = 0xa6_d1_89, .red = 0xe7_82_84, .yellow = 0xe5_c8_90, .blue = 0x8c_aa_ee, .violet = 0xca_9e_e6, .teal = 0x81_c8_be, .light = false });
pub const catppuccin_macchiato = fixedTheme(.{ .bg = 0x24_27_3a, .fg = 0xca_d3_f5, .surface = 0x36_3a_4f, .surface2 = 0x49_4d_64, .muted = 0x80_88_a6, .green = 0xa6_da_95, .red = 0xed_87_96, .yellow = 0xee_d4_9f, .blue = 0x8a_ad_f4, .violet = 0xc6_a0_f6, .teal = 0x8b_d5_ca, .light = false });
pub const catppuccin_mocha = fixedTheme(.{ .bg = 0x1e_1e_2e, .fg = 0xcd_d6_f4, .surface = 0x31_32_44, .surface2 = 0x45_47_5a, .muted = 0x7f_84_a2, .green = 0xa6_e3_a1, .red = 0xf3_8b_a8, .yellow = 0xf9_e2_af, .blue = 0x89_b4_fa, .violet = 0xcb_a6_f7, .teal = 0x94_e2_d5, .light = false });
pub const gruvbox_light = fixedTheme(.{ .bg = 0xfb_f1_c7, .fg = 0x3c_38_36, .surface = 0xeb_db_b2, .surface2 = 0xd5_c4_a1, .muted = 0x7c_6f_64, .green = 0x79_74_0e, .red = 0x9d_00_06, .yellow = 0xb5_76_14, .blue = 0x07_66_78, .violet = 0x8f_3f_71, .teal = 0x42_7b_58, .light = true });
pub const gruvbox_dark = fixedTheme(.{ .bg = 0x28_28_28, .fg = 0xeb_db_b2, .surface = 0x3c_38_36, .surface2 = 0x50_49_45, .muted = 0x92_83_74, .green = 0xb8_bb_26, .red = 0xfb_49_34, .yellow = 0xfa_bd_2f, .blue = 0x83_a5_98, .violet = 0xd3_86_9b, .teal = 0x8e_c0_7c, .light = false });
pub const solarized_light = fixedTheme(.{ .bg = 0xfd_f6_e3, .fg = 0x65_7b_83, .surface = 0xee_e8_d5, .surface2 = 0xd8_d2_c0, .muted = 0x93_a1_a1, .green = 0x85_99_00, .red = 0xdc_32_2f, .yellow = 0xb5_89_00, .blue = 0x26_8b_d2, .violet = 0x6c_71_c4, .teal = 0x2a_a1_98, .light = true });
pub const solarized_dark = fixedTheme(.{ .bg = 0x00_2b_36, .fg = 0x83_94_96, .surface = 0x07_36_42, .surface2 = 0x0d_47_54, .muted = 0x58_6e_75, .green = 0x85_99_00, .red = 0xdc_32_2f, .yellow = 0xb5_89_00, .blue = 0x26_8b_d2, .violet = 0x6c_71_c4, .teal = 0x2a_a1_98, .light = false });

pub const Builtin = struct { name: []const u8, value: Theme };

pub const builtins = [_]Builtin{
    .{ .name = "system", .value = system },
    .{ .name = "dark", .value = dark },
    .{ .name = "light", .value = light },
    .{ .name = "catppuccin-latte", .value = catppuccin_latte },
    .{ .name = "catppuccin-frappe", .value = catppuccin_frappe },
    .{ .name = "catppuccin-macchiato", .value = catppuccin_macchiato },
    .{ .name = "catppuccin-mocha", .value = catppuccin_mocha },
    .{ .name = "gruvbox-light", .value = gruvbox_light },
    .{ .name = "gruvbox-dark", .value = gruvbox_dark },
    .{ .name = "solarized-light", .value = solarized_light },
    .{ .name = "solarized-dark", .value = solarized_dark },
};

pub fn byName(name: []const u8) ?Theme {
    inline for (builtins) |entry| if (std.mem.eql(u8, name, entry.name)) return entry.value;
    return null;
}

pub fn value(id: ThemeId) Theme {
    return builtins[@intFromEnum(id)].value;
}

comptime {
    if (builtins.len != ThemeId.count) @compileError("theme.builtins must have one entry per ThemeId");
    for (builtins, 0..) |entry, index| {
        const id = ThemeId.at(index);
        if (!std.mem.eql(u8, entry.name, id.name()))
            @compileError("theme.builtins[" ++ std.fmt.comptimePrint("{d}", .{index}) ++ "] must be named \"" ++ id.name() ++ "\" to match ThemeId." ++ @tagName(id));
        for (.{ "picker", "picker_query", "overlay_border" }) |field| {
            const style = @field(entry.value, field);
            if (!std.meta.eql(style.bg, entry.value.context.bg) or style.reverse)
                @compileError("Theme \"" ++ entry.name ++ "\" field " ++ field ++ " must have the context background and no reverse, because an Overlay paints the Theme base background");
        }
        if (!std.meta.eql(entry.value.card_border_dim.bg, entry.value.context.bg))
            @compileError("Theme \"" ++ entry.name ++ "\" field card_border_dim must have the context background, because a ReviewCard paints the Theme base background");
        @setEvalBranchQuota(100_000);
        for (std.meta.tags(review_card.CardRole)) |role| for (std.meta.tags(review_card.Part)) |part| {
            if (part.hasCodeBackground()) continue;
            if (!std.meta.eql(entry.value.reviewCardStyle(role, part, .{}).bg, entry.value.context.bg))
                @compileError("Theme \"" ++ entry.name ++ "\" ReviewCard role " ++ @tagName(role) ++ " part " ++ @tagName(part) ++ " must have the context background, because a ReviewCard paints the Theme base background. Only code and Suggestion rows keep their own");
        };
        for (std.meta.tags(review_card.CardRole)) |role| for (std.meta.tags(OverviewPart)) |part| {
            if (!std.meta.eql(entry.value.overviewStyle(part, role).bg, entry.value.context.bg))
                @compileError("Theme \"" ++ entry.name ++ "\" Comment Overview part " ++ @tagName(part) ++ " role " ++ @tagName(role) ++ " must have the context background, because the Comment Overview paints the Theme base background. Only the selected entry has its own");
        };
        checkScrollMarks(entry);
    }
}

fn checkScrollMarks(comptime entry: Builtin) void {
    const theme = entry.value;
    const marks = std.meta.tags(view.ScrollMark);
    for (marks, 0..) |mark, index| {
        const prefix = "Theme \"" ++ entry.name ++ "\" Scroll Mark " ++ @tagName(mark);
        const style = theme.scrollMarkStyle(mark);
        if (!std.meta.eql(style.bg, theme.context.bg))
            @compileError(prefix ++ " must have the context background, because a Scroll Mark paints the DiffPane content base background");
        if (style.dim != (mark == .resolved_thread))
            @compileError(prefix ++ " must be dim only for resolved_thread, so a resolved Thread does not compete with an open one");
        if (mark == .file_header) continue;
        if (std.meta.eql(style.fg, theme.pane_border.fg) or std.meta.eql(style.fg, theme.pane_border_focused.fg))
            @compileError(prefix ++ " must have a foreground that differs from pane_border and pane_border_focused, so it stands out from the border");
        for (marks[index + 1 ..]) |other| {
            if (other == .file_header) continue;
            if (std.meta.eql(style.fg, theme.scrollMarkStyle(other).fg))
                @compileError(prefix ++ " must have a foreground that differs from Scroll Mark " ++ @tagName(other));
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
const testing = std.testing;

test "M30 scrollbar Scroll Marks use the DiffPane content base background instead of the Pane border background" {
    var theme = dark;
    theme.context.bg = .{ .rgb = .{ 1, 2, 3 } };
    theme.pane_border.bg = .{ .rgb = .{ 4, 5, 6 } };
    for (std.meta.tags(view.ScrollMark)) |mark|
        try testing.expectEqual(theme.context.bg, theme.scrollMarkStyle(mark).bg);
}

test "statusColor maps each change kind to its own color" {
    try testing.expectEqual(dark.status_added, dark.statusColor(.added));
    try testing.expectEqual(dark.status_modified, dark.statusColor(.modified));
    try testing.expectEqual(dark.status_removed, dark.statusColor(.removed));
    try testing.expectEqual(dark.status_renamed, dark.statusColor(.renamed));
    // All four change kinds are visually distinct.
    const colors = [_]Color{ dark.status_added, dark.status_modified, dark.status_removed, dark.status_renamed };
    for (colors, 0..) |c1, i| {
        for (colors[i + 1 ..]) |c2| try testing.expect(!std.meta.eql(c1, c2));
    }
}

test "cursorBg tints a neutral row and nudges a banded one, keeping its hue" {
    // A context/neutral cell (default bg) takes the cursor_line tint outright.
    try testing.expectEqual(dark.cursor_line, dark.cursorBg(.default));

    // A banded (rgb) cell keeps its channels, shifted by cursor_line_shift.
    const added_bg = dark.added.bg; // rgb
    const lit = dark.cursorBg(added_bg);
    try testing.expect(lit == .rgb and added_bg == .rgb);
    // Each channel moved by the shift (all well within range here).
    inline for (0..3) |i| {
        try testing.expectEqual(added_bg.rgb[i] + @as(u8, 0x1c), lit.rgb[i]);
    }
    // Still distinct from the un-highlighted band.
    try testing.expect(!std.meta.eql(added_bg, lit));
}

test "the ancestry band differs from the plain and cursor backgrounds in every built-in Theme" {
    for (builtins) |builtin| {
        const theme = builtin.value;
        inline for (.{ "context", "added", "removed", "comment", "comment_reply", "draft", "draft_reply" }) |field| {
            const base = @field(theme, field).bg;
            try testing.expect(!std.meta.eql(base, theme.ancestryBg(base)));
            try testing.expect(!std.meta.eql(theme.cursorBg(base), theme.ancestryBg(base)));
        }
    }
}

test "the dim card border differs from every normal card border in every built-in Theme" {
    for (builtins) |builtin| {
        const theme = builtin.value;
        try testing.expectEqual(theme.context.bg, theme.card_border_dim.bg);
        for (std.meta.tags(review_card.CardRole)) |role| {
            errdefer std.debug.print("Theme {s} role {t}\n", .{ builtin.name, role });
            try testing.expect(!std.meta.eql(theme.card_border_dim.fg, theme.reviewCardStyle(role, .body, .{}).fg));
        }
    }
}

test "lineStyle maps each kind to its band" {
    try testing.expect(dark.lineStyle(.context).bg == .default);
    try testing.expectEqual(dark.added.bg, dark.lineStyle(.added).bg);
    try testing.expectEqual(dark.removed.bg, dark.lineStyle(.removed).bg);
    // added and removed are distinguishable bands.
    try testing.expect(!std.meta.eql(dark.added.bg, dark.removed.bg));
}

test "every built-in Theme resolves by its exact name and keeps diff bands distinct" {
    for (builtins) |builtin| {
        const selected = byName(builtin.name).?;
        try testing.expect(!std.meta.eql(selected.added.bg, selected.removed.bg));
        try testing.expect(!std.meta.eql(selected.status_added, selected.status_removed));
        try testing.expect(selected.pane_border.dim);
        try testing.expect(selected.pane_border_focused.bold);
        try testing.expect(selected.overlay_border.bold);
        try testing.expect(selected.section_rule.dim);
    }
    try testing.expect(byName("catppuccin") == null);
}

test "every ThemeId resolves to the built-in Theme of the same name" {
    for (std.meta.tags(ThemeId)) |id| try testing.expect(std.meta.eql(byName(id.name()).?, value(id)));
    try testing.expect(std.meta.eql(gruvbox_light, value(.gruvbox_light)));
}

test "search matches stay distinct from ReviewCard and diff backgrounds in every built-in Theme" {
    for (builtins) |builtin| {
        const theme = builtin.value;
        const matches = [_]Color{ theme.search_match, theme.search_active };
        const diff_backgrounds = [_]Color{
            theme.context.bg,
            theme.added.bg,
            theme.removed.bg,
            theme.added_emphasis.bg,
            theme.removed_emphasis.bg,
        };
        for (matches) |match| {
            for (diff_backgrounds) |bg| try testing.expect(!std.meta.eql(match, bg));
            inline for (std.meta.tags(review_card.CardRole)) |role| {
                inline for (.{ review_card.Part.body, review_card.Part.suggestion_body }) |part| {
                    const bg = theme.reviewCardStyle(role, part, .{}).bg;
                    try testing.expect(!std.meta.eql(match, bg));
                }
            }
        }
    }
}

test "every built-in Theme composes every ReviewCard role and Markdown refinement" {
    for (builtins) |builtin| {
        const parent = builtin.value.reviewCardStyle(.comment, .body, .{});
        const reply = builtin.value.reviewCardStyle(.comment_reply, .body, .{});
        try testing.expectEqual(parent.fg, reply.fg);
        try testing.expect(!reply.dim);
        inline for (std.meta.tags(review_card.CardRole)) |role| {
            const prose = builtin.value.reviewCardStyle(role, .body, .{ .emphasis = true });
            try testing.expect(prose.italic);
            const strong_link = builtin.value.reviewCardStyle(role, .body, .{ .strong = true, .link_label = true });
            try testing.expect(strong_link.bold and strong_link.ul_style == .single);
            try testing.expect(std.meta.eql(builtin.value.suggestion, builtin.value.reviewCardStyle(role, .suggestion_body, .{})));
            try testing.expect(builtin.value.reviewCardStyle(role, .header, .{}).bold);
            try testing.expect(builtin.value.reviewCardStyle(role, .disclosure_footer, .{}).dim);
        }
    }
}

test "Capture colors resolve hierarchical names and preserve unknown foregrounds" {
    try testing.expectEqual(dark.syntax_function, dark.captureColor(bbr.highlight.Capture.init(0, "function.call.builtin")).?);
    try testing.expectEqual(dark.syntax_keyword, dark.captureColor(bbr.highlight.Capture.init(1, "operator")).?);
    try testing.expect(dark.captureColor(bbr.highlight.Capture.init(2, "unrecognized.future.capture")) == null);
}

test "M23 inline Theme colors and attributes combine without Draft body bold" {
    try testing.expectEqual(rgb(0x40e0d0), dark.markdown_italic);
    try testing.expectEqual(rgb(0xffa500), dark.markdown_bold);
    try testing.expectEqual(rgb(0x90ee90), dark.markdown_inline_code);
    for (builtins) |builtin| {
        const theme = builtin.value;
        inline for (std.meta.tags(review_card.CardRole)) |role| {
            try testing.expect(!theme.reviewCardStyle(role, .body, .{}).bold);
            const italic = theme.reviewCardStyle(role, .body, .{ .emphasis = true });
            try testing.expectEqual(theme.markdown_italic, italic.fg);
            const bold = theme.reviewCardStyle(role, .body, .{ .strong = true, .emphasis = true, .link_label = true });
            try testing.expectEqual(theme.markdown_bold, bold.fg);
            try testing.expect(bold.bold and bold.italic and bold.ul_style == .single);
            for ([_]review_card.Marks{
                .{ .mention = true },
                .{ .mention = true, .strong = true, .emphasis = true, .link_label = true },
            }) |marks| {
                const mention = theme.reviewCardStyle(role, .body, marks);
                try testing.expectEqual(theme.accent, mention.fg);
                try testing.expect(mention.bold);
                try testing.expectEqual(theme.reviewCardStyle(role, .body, .{}).bg, mention.bg);
            }
        }
    }
}

test "M23 inline system bands keep Catppuccin Mocha text readable" {
    // Resolve the terminal palette from the reported Ghostty Theme. Bright ANSI
    // foreground colors must not become backgrounds behind the same syntax.
    const palette = [_]u24{
        0x45475a, 0xf38ba8, 0xa6e3a1, 0xf9e2af,
        0x89b4fa, 0xcba6f7, 0x94e2d5, 0xbac2de,
        0x585b70, 0xf38ba8, 0xa6e3a1, 0xf9e2af,
        0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xa6adc8,
    };
    const backgrounds = [_]Color{
        system.added.bg,                           system.removed.bg,
        system.added_emphasis.bg,                  system.removed_emphasis.bg,
        system.cursorBg(system.added.bg),          system.cursorBg(system.removed.bg),
        system.cursorBg(system.added_emphasis.bg), system.cursorBg(system.removed_emphasis.bg),
        system.cursor_line,                        system.code_background,
        system.cursorBg(system.code_background),   system.search_match,
        system.search_active,                      system.ancestry_line,
        system.ancestryBg(system.added.bg),        system.ancestryBg(system.removed.bg),
    };
    const foregrounds = [_]Color{
        system.context.fg,         system.syntax_comment,       system.syntax_string,
        system.syntax_keyword,     system.syntax_function,      system.syntax_type,
        system.syntax_constant,    system.syntax_variable,      system.syntax_property,
        system.syntax_punctuation, system.syntax_tag,           system.markdown_italic,
        system.markdown_bold,      system.markdown_inline_code,
    };
    for ([_]Color{ system.search_match, system.search_active }) |match| {
        const match_luminance = systemTestLuminance(match, palette);
        for ([_]Color{ system.cursor_line, system.cursorBg(system.code_background) }) |selected| {
            const selected_luminance = systemTestLuminance(selected, palette);
            try testing.expect((@max(match_luminance, selected_luminance) + 0.05) / (@min(match_luminance, selected_luminance) + 0.05) >= 1.4);
        }
    }
    for (backgrounds) |background| {
        const bg = systemTestLuminance(background, palette);
        for (foregrounds) |foreground| {
            const fg = systemTestLuminance(foreground, palette);
            try testing.expect((@max(fg, bg) + 0.05) / (@min(fg, bg) + 0.05) >= 3);
        }
    }
}

fn systemTestLuminance(color: Color, palette: [16]u24) f64 {
    const channels = switch (color) {
        .default => rgb(0xcdd6f4).rgb,
        .rgb => |channels| channels,
        .index => |index| if (index < palette.len) rgb(palette[index]).rgb else blk: {
            // The system Theme uses xterm orange for bold Markdown.
            testing.expect(index == 208) catch |err| switch (err) {
                error.TestUnexpectedResult => unreachable,
            };
            break :blk rgb(0xff8700).rgb;
        },
    };
    var result: f64 = 0;
    const weights = [_]f64{ 0.2126, 0.7152, 0.0722 };
    for (channels, weights) |channel, weight| {
        const srgb = @as(f64, @floatFromInt(channel)) / 255;
        const linear = if (srgb <= 0.04045) srgb / 12.92 else @exp(2.4 * @log((srgb + 0.055) / 1.055));
        result += linear * weight;
    }
    return result;
}
