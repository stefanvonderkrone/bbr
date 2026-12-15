//! Keymap — the single source of truth for viewer-mode key bindings (M11).
//!
//! Vim-aligned model: motions and commands are *both* bindings in one table, so
//! the dispatch (`app.zig`) and the help overlay (`render.zig`) read the same
//! data. The two pieces of input *grammar* that don't fit a flat table live in
//! the engine, not the bindings — exactly as vim keeps the Count and multi-key
//! prefix resolution above its mapping table:
//!   * the numeric **Count** prefix (`5j`) is accumulated by `Nav`, and
//!   * a **Leader** begins a configured multi-chord sequence the `Resolver`
//!     tracks; a Leader has no standalone binding.
//!
//! Bindings are matched against a portable `KeyStroke`, so the state-machine
//! boundary does not expose terminal-library event types.
//!
//! Only viewer (normal) mode is tabled here; the Composer and Picker overlays
//! keep their own fixed editing keys (their surface is mostly text entry). User
//! overrides from a config file arrive with M12 — this ships the defaults and
//! the seam. Composer/picker mode bindings can join later if that earns its keep.

const std = @import("std");
const vaxis = @import("vaxis");

/// Portable Presentation Action. This module owns only terminal-key resolution;
/// the resulting vocabulary is independent of vaxis and belongs to the state
/// machine that consumes it.
pub const Action = @import("action.zig").Action;
pub const InteractionContext = @import("action.zig").InteractionContext;

pub const Modifiers = struct {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    hyper: bool = false,
    meta: bool = false,

    pub fn eql(a: Modifiers, b: Modifiers) bool {
        return std.meta.eql(a, b);
    }
};

pub const KeyStroke = struct {
    codepoint: u21,
    text: ?[]const u8 = null,
    mods: Modifiers = .{},

    pub fn matches(self: KeyStroke, codepoint: u21, modifiers: Modifiers) bool {
        return self.codepoint == codepoint and self.mods.eql(modifiers);
    }
};

pub const special = struct {
    pub const escape = vaxis.Key.escape;
    pub const enter = vaxis.Key.enter;
    pub const backspace = vaxis.Key.backspace;
    pub const up = vaxis.Key.up;
    pub const down = vaxis.Key.down;
    pub const left = vaxis.Key.left;
    pub const right = vaxis.Key.right;
    pub const page_up = vaxis.Key.page_up;
    pub const page_down = vaxis.Key.page_down;
    pub const tab = vaxis.Key.tab;
};

/// Is this Action a Motion (movement within a Pane) rather than a command? The
/// help overlay groups the two; `select_down`/`select_up` count as motions since
/// they move the cursor (while extending the selection).
pub fn isMotion(a: Action) bool {
    return switch (a) {
        .down,
        .up,
        .left,
        .right,
        .half_page_down,
        .half_page_up,
        .page_down,
        .page_up,
        .to_top,
        .to_bottom,
        .center,
        .scroll_cursor_top,
        .scroll_cursor_bottom,
        .cursor_view_top,
        .cursor_view_middle,
        .cursor_view_bottom,
        .select_down,
        .select_up,
        => true,
        else => false,
    };
}

/// The help Overlay section that lists an Action. The order of the tags is the
/// order of the sections.
pub const HelpSection = enum {
    motions,
    panes_and_files,
    search,
    selection,
    comments_and_drafts,
    review_and_submission,
    browser,
    general,

    pub fn title(self: HelpSection) []const u8 {
        return switch (self) {
            .motions => "Motions",
            .panes_and_files => "Panes and Files",
            .search => "Search",
            .selection => "Selection",
            .comments_and_drafts => "Comments and Drafts",
            .review_and_submission => "Review and Submission",
            .browser => "Browser",
            .general => "General",
        };
    }
};

pub fn helpSection(a: Action) HelpSection {
    return switch (a) {
        .down,
        .up,
        .left,
        .right,
        .half_page_down,
        .half_page_up,
        .page_down,
        .page_up,
        .to_top,
        .to_bottom,
        .center,
        .scroll_cursor_top,
        .scroll_cursor_bottom,
        .cursor_view_top,
        .cursor_view_middle,
        .cursor_view_bottom,
        .scroll_row_up,
        .scroll_row_down,
        .select_down,
        .select_up,
        => .motions,
        .focus_next_pane,
        .next_file,
        .prev_file,
        .isolate,
        .open_file_finder,
        .toggle_directory,
        .focus_file,
        .toggle_file_read,
        .toggle_layout,
        .cycle_scope,
        .select_old_version,
        .select_new_version,
        .toggle_disclosure,
        .toggle_review_card,
        .show_comment_overview,
        .show_diff_pane,
        .open_overview_entry,
        => .panes_and_files,
        .open_buffer_search,
        .clear_buffer_search,
        .open_review_search,
        .next_review_search_occurrence,
        .previous_review_search_occurrence,
        .open_search_occurrence,
        .next_search_occurrence,
        .previous_search_occurrence,
        => .search,
        .toggle_select, .clear_selection, .yank => .selection,
        .inline_comment,
        .file_comment,
        .review_comment,
        .suggest,
        .reply,
        .edit_review_item,
        .external_edit,
        .reanchor_review_item,
        .delete_review_item,
        .edit_overview_query,
        .toggle_overview_unresolved,
        .toggle_overview_drafts,
        .toggle_overview_mine,
        .toggle_overview_order,
        => .comments_and_drafts,
        .refresh,
        .set_verdict_approved,
        .set_verdict_changes_requested,
        .set_verdict_none,
        .submit,
        .recover_submission,
        .resolve_unpublished,
        .link_existing_comment,
        => .review_and_submission,
        .open_browser,
        .close_browser,
        .open_browser_entry,
        .cycle_browser_sort,
        => .browser,
        .quit,
        .help,
        .open_pull_request_picker,
        .open_command_palette,
        .open_theme_overlay,
        .toggle_diagnostic_logging,
        .confirm_picker,
        => .general,
    };
}

/// One bounded sequence of key strokes. Single-key and multi-chord Actions use
/// the same representation.
pub const Chord = struct {
    strokes: [8]Stroke,
    count: u4,

    pub fn one(cp: u21) Chord {
        var strokes: [8]Stroke = undefined;
        strokes[0] = .{ .cp = cp };
        return .{ .strokes = strokes, .count = 1 };
    }

    pub fn modified(cp: u21, mods: Modifiers) Chord {
        var chord = one(cp);
        chord.strokes[0].mods = mods;
        return chord;
    }

    pub fn two(first: u21, second: u21) Chord {
        var strokes: [8]Stroke = undefined;
        strokes[0] = .{ .cp = first };
        strokes[1] = .{ .cp = second };
        return .{ .strokes = strokes, .count = 2 };
    }

    pub fn len(self: Chord) usize {
        return self.count;
    }

    pub fn at(self: Chord, index: usize) Stroke {
        return self.strokes[index];
    }
};

pub const Stroke = struct {
    cp: u21,
    mods: Modifiers = .{},
};

pub const Binding = struct {
    chord: Chord,
    action: Action,
    /// A short human label for the help overlay.
    help: []const u8,
};

/// The default bindings. Contextual Actions deliberately share chords; the
/// resolver filters them through the active Interaction Context.
pub const default_bindings = [_]Binding{
    // --- motions ---
    .{ .chord = Chord.one('j'), .action = .down, .help = "down" },
    .{ .chord = Chord.one(vaxis.Key.down), .action = .down, .help = "down" },
    .{ .chord = Chord.one('k'), .action = .up, .help = "up" },
    .{ .chord = Chord.one(vaxis.Key.up), .action = .up, .help = "up" },
    .{ .chord = Chord.one('h'), .action = .left, .help = "collapse / parent" },
    .{ .chord = Chord.one(vaxis.Key.left), .action = .left, .help = "collapse / parent" },
    .{ .chord = Chord.one('l'), .action = .right, .help = "expand / child" },
    .{ .chord = Chord.one(vaxis.Key.right), .action = .right, .help = "expand / child" },
    .{ .chord = Chord.modified('d', .{ .ctrl = true }), .action = .half_page_down, .help = "half page down" },
    .{ .chord = Chord.one(vaxis.Key.page_down), .action = .half_page_down, .help = "half page down" },
    .{ .chord = Chord.modified('u', .{ .ctrl = true }), .action = .half_page_up, .help = "half page up" },
    .{ .chord = Chord.one(vaxis.Key.page_up), .action = .half_page_up, .help = "half page up" },
    .{ .chord = Chord.modified('f', .{ .ctrl = true }), .action = .page_down, .help = "page down" },
    .{ .chord = Chord.modified('b', .{ .ctrl = true }), .action = .page_up, .help = "page up" },
    .{ .chord = Chord.modified('y', .{ .ctrl = true }), .action = .scroll_row_up, .help = "scroll one row up" },
    .{ .chord = Chord.modified('e', .{ .ctrl = true }), .action = .scroll_row_down, .help = "scroll one row down" },
    .{ .chord = Chord.two('g', 'g'), .action = .to_top, .help = "go to top" },
    .{ .chord = Chord.one(vaxis.Key.home), .action = .to_top, .help = "go to top" },
    .{ .chord = Chord.one('G'), .action = .to_bottom, .help = "go to bottom" },
    .{ .chord = Chord.one(vaxis.Key.end), .action = .to_bottom, .help = "go to bottom" },
    .{ .chord = Chord.two('z', 'z'), .action = .center, .help = "center cursor" },
    .{ .chord = Chord.two('z', 't'), .action = .scroll_cursor_top, .help = "cursor to viewport top" },
    .{ .chord = Chord.two('z', 'b'), .action = .scroll_cursor_bottom, .help = "cursor to viewport bottom" },
    .{ .chord = Chord.one('H'), .action = .cursor_view_top, .help = "top of viewport" },
    .{ .chord = Chord.one('M'), .action = .cursor_view_middle, .help = "middle of viewport" },
    .{ .chord = Chord.one('L'), .action = .cursor_view_bottom, .help = "bottom of viewport" },
    .{ .chord = Chord.modified(vaxis.Key.down, .{ .shift = true }), .action = .select_down, .help = "extend selection down" },
    .{ .chord = Chord.modified(vaxis.Key.up, .{ .shift = true }), .action = .select_up, .help = "extend selection up" },
    // --- commands ---
    .{ .chord = Chord.one('q'), .action = .quit, .help = "quit" },
    .{ .chord = Chord.modified('c', .{ .ctrl = true }), .action = .quit, .help = "quit" },
    .{ .chord = Chord.one('F'), .action = .open_file_finder, .help = "open File finder" },
    .{ .chord = Chord.one('/'), .action = .open_buffer_search, .help = "search Buffer" },
    .{ .chord = Chord.two('g', '/'), .action = .clear_buffer_search, .help = "clear Buffer Search" },
    .{ .chord = Chord.two('g', 'f'), .action = .open_review_search, .help = "search Review" },
    .{ .chord = Chord.one(vaxis.Key.down), .action = .next_review_search_occurrence, .help = "next Review Search Occurrence" },
    .{ .chord = Chord.modified('n', .{ .ctrl = true }), .action = .next_review_search_occurrence, .help = "next Review Search Occurrence" },
    .{ .chord = Chord.one(vaxis.Key.up), .action = .previous_review_search_occurrence, .help = "previous Review Search Occurrence" },
    .{ .chord = Chord.modified('p', .{ .ctrl = true }), .action = .previous_review_search_occurrence, .help = "previous Review Search Occurrence" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .open_search_occurrence, .help = "open Search Occurrence" },
    .{ .chord = Chord.one('n'), .action = .next_search_occurrence, .help = "next Search Occurrence" },
    .{ .chord = Chord.one('N'), .action = .previous_search_occurrence, .help = "previous Search Occurrence" },
    .{ .chord = Chord.one('p'), .action = .open_pull_request_picker, .help = "open PullRequest Picker" },
    .{ .chord = Chord.modified('p', .{ .ctrl = true }), .action = .open_command_palette, .help = "open Command Palette" },
    .{ .chord = Chord.one('R'), .action = .refresh, .help = "refresh review" },
    .{ .chord = Chord.one('s'), .action = .toggle_layout, .help = "toggle unified / side-by-side" },
    .{ .chord = Chord.one('f'), .action = .cycle_scope, .help = "cycle diff scope" },
    .{ .chord = Chord.one('h'), .action = .select_old_version, .help = "select old File version" },
    .{ .chord = Chord.one(vaxis.Key.left), .action = .select_old_version, .help = "select old File version" },
    .{ .chord = Chord.one('l'), .action = .select_new_version, .help = "select new File version" },
    .{ .chord = Chord.one(vaxis.Key.right), .action = .select_new_version, .help = "select new File version" },
    .{ .chord = Chord.one('v'), .action = .toggle_select, .help = "toggle visual selection" },
    .{ .chord = Chord.one(vaxis.Key.escape), .action = .clear_selection, .help = "clear selection" },
    .{ .chord = Chord.one('i'), .action = .inline_comment, .help = "inline comment" },
    .{ .chord = Chord.one('I'), .action = .file_comment, .help = "File-level comment" },
    .{ .chord = Chord.one('C'), .action = .review_comment, .help = "Review-level comment" },
    .{ .chord = Chord.one('S'), .action = .suggest, .help = "suggestion" },
    .{ .chord = Chord.one('o'), .action = .isolate, .help = "isolate / exit file" },
    .{ .chord = Chord.one(']'), .action = .next_file, .help = "next file" },
    .{ .chord = Chord.one('m'), .action = .toggle_file_read, .help = "toggle File read" },
    .{ .chord = Chord.one('['), .action = .prev_file, .help = "previous file" },
    .{ .chord = Chord.one('r'), .action = .reply, .help = "reply" },
    .{ .chord = Chord.one('e'), .action = .edit_review_item, .help = "edit local Draft" },
    .{ .chord = Chord.modified('e', .{ .ctrl = true }), .action = .external_edit, .help = "External Edit" },
    .{ .chord = Chord.one('a'), .action = .reanchor_review_item, .help = "re-anchor local root Draft" },
    .{ .chord = Chord.one('D'), .action = .delete_review_item, .help = "delete Comment or Draft" },
    .{ .chord = Chord.two('g', 'a'), .action = .set_verdict_approved, .help = "set Reviewer Verdict to Approved" },
    .{ .chord = Chord.two('g', 'c'), .action = .set_verdict_changes_requested, .help = "set Reviewer Verdict to Changes requested" },
    .{ .chord = Chord.two('g', 'n'), .action = .set_verdict_none, .help = "set Reviewer Verdict to No verdict" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .toggle_disclosure, .help = "toggle disclosure" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .toggle_review_card, .help = "toggle ReviewCard" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .toggle_directory, .help = "toggle Directory" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .focus_file, .help = "focus File" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .confirm_picker, .help = "confirm selection" },
    .{ .chord = Chord.one('X'), .action = .submit, .help = "submit review / show hidden Submission" },
    .{ .chord = Chord.one('Y'), .action = .recover_submission, .help = "resume interrupted submission" },
    .{ .chord = Chord.one('U'), .action = .resolve_unpublished, .help = "mark unknown draft unpublished" },
    .{ .chord = Chord.two('g', 'C'), .action = .link_existing_comment, .help = "link unknown draft to comment" },
    .{ .chord = Chord.one('y'), .action = .yank, .help = "yank text" },
    .{ .chord = Chord.one('?'), .action = .help, .help = "toggle this help" },
    .{ .chord = Chord.one(vaxis.Key.tab), .action = .focus_next_pane, .help = "switch Pane" },
    .{ .chord = Chord.one('b'), .action = .open_browser, .help = "open Browser" },
    .{ .chord = Chord.one('b'), .action = .close_browser, .help = "back to the review" },
    .{ .chord = Chord.one(vaxis.Key.escape), .action = .close_browser, .help = "back to the review" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .open_browser_entry, .help = "toggle Repository / open PullRequest" },
    .{ .chord = Chord.one('s'), .action = .cycle_browser_sort, .help = "sort by update time / name" },
    .{ .chord = Chord.two('g', 'o'), .action = .show_comment_overview, .help = "show Comment Overview" },
    .{ .chord = Chord.two('g', 'd'), .action = .show_diff_pane, .help = "show DiffPane" },
    .{ .chord = Chord.one(vaxis.Key.enter), .action = .open_overview_entry, .help = "open entry in DiffPane" },
    .{ .chord = Chord.one('/'), .action = .edit_overview_query, .help = "filter Comment Overview" },
    .{ .chord = Chord.one('u'), .action = .toggle_overview_unresolved, .help = "unresolved only" },
    .{ .chord = Chord.one('d'), .action = .toggle_overview_drafts, .help = "Drafts only" },
    .{ .chord = Chord.one('a'), .action = .toggle_overview_mine, .help = "mine only" },
    .{ .chord = Chord.one('o'), .action = .toggle_overview_order, .help = "toggle Comment order" },
};

pub const Keymap = struct {
    bindings: []const Binding,

    pub const default = Keymap{ .bindings = &default_bindings };

    pub fn fromOverrides(allocator: std.mem.Allocator, overrides: []const Override) !OwnedKeymap {
        var bindings: std.ArrayList(Binding) = .empty;
        errdefer bindings.deinit(allocator);
        try bindings.appendSlice(allocator, &default_bindings);

        for (overrides) |override| {
            const action = actionFromName(override.action) orelse return error.UnknownAction;
            var index: usize = 0;
            while (index < bindings.items.len) {
                if (bindings.items[index].action == action) _ = bindings.orderedRemove(index) else index += 1;
            }
            for (override.sequences) |sequence| {
                const chord = try parseSequence(sequence);
                try bindings.append(allocator, .{ .chord = chord, .action = action, .help = helpFor(action) });
            }
        }
        try validateBindings(bindings.items);
        return .{ .bindings = try bindings.toOwnedSlice(allocator) };
    }
};

pub const Override = struct {
    action: []const u8,
    sequences: []const []const u8 = &.{},
};

pub fn validateOverride(override: Override) !void {
    if (actionFromName(override.action) == null) return error.UnknownAction;
    for (override.sequences) |sequence| _ = try parseSequence(sequence);
}

pub const SequenceConflict = enum { duplicate, prefix };

pub fn sequenceConflict(a_text: []const u8, b_text: []const u8) !?SequenceConflict {
    const a = try parseSequence(a_text);
    const b = try parseSequence(b_text);
    if (sameChord(a, b)) return .duplicate;
    const shorter, const longer = if (a.len() < b.len()) .{ a, b } else .{ b, a };
    if (shorter.len() == longer.len()) return null;
    for (0..shorter.len()) |i| if (!sameStroke(shorter.at(i), longer.at(i))) return null;
    return .prefix;
}

pub const OwnedKeymap = struct {
    bindings: []Binding,

    pub fn deinit(self: *OwnedKeymap, allocator: std.mem.Allocator) void {
        allocator.free(self.bindings);
        self.* = undefined;
    }

    pub fn keymap(self: *const OwnedKeymap) Keymap {
        return .{ .bindings = self.bindings };
    }
};

fn parseSequence(text: []const u8) !Chord {
    var strokes: [8]Stroke = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |token| {
        if (count == strokes.len) return error.SequenceTooLong;
        strokes[count] = try parseStroke(token);
        count += 1;
    }
    if (count == 0) return error.EmptySequence;
    if (strokes[0].cp >= '0' and strokes[0].cp <= '9') return error.CountConflict;
    return .{ .strokes = strokes, .count = @intCast(count) };
}

fn parseStroke(text: []const u8) !Stroke {
    var rest = text;
    var mods: Modifiers = .{};
    while (true) {
        const dash = std.mem.indexOfScalar(u8, rest, '-') orelse break;
        const part = rest[0..dash];
        if (modifier(part, &mods)) {
            rest = rest[dash + 1 ..];
        } else break;
    }
    if (rest.len == 0) return error.MissingKey;
    const cp = keyCode(rest) orelse return error.UnknownKey;
    return .{ .cp = cp, .mods = mods };
}

fn modifier(name: []const u8, mods: *Modifiers) bool {
    if (std.mem.eql(u8, name, "shift")) mods.shift = true else if (std.mem.eql(u8, name, "alt") or std.mem.eql(u8, name, "option")) mods.alt = true else if (std.mem.eql(u8, name, "ctrl") or std.mem.eql(u8, name, "control")) mods.ctrl = true else if (std.mem.eql(u8, name, "super") or std.mem.eql(u8, name, "cmd") or std.mem.eql(u8, name, "command")) mods.super = true else if (std.mem.eql(u8, name, "hyper")) mods.hyper = true else if (std.mem.eql(u8, name, "meta")) mods.meta = true else return false;
    return true;
}

fn keyCode(name: []const u8) ?u21 {
    if (name.len == 1) {
        if (std.ascii.isUpper(name[0])) return null;
        return name[0];
    }
    const names = .{
        .{ "space", @as(u21, ' ') },           .{ "enter", vaxis.Key.enter },         .{ "escape", vaxis.Key.escape },
        .{ "up", vaxis.Key.up },               .{ "down", vaxis.Key.down },           .{ "left", vaxis.Key.left },
        .{ "right", vaxis.Key.right },         .{ "home", vaxis.Key.home },           .{ "end", vaxis.Key.end },
        .{ "page-up", vaxis.Key.page_up },     .{ "page-down", vaxis.Key.page_down }, .{ "tab", vaxis.Key.tab },
        .{ "backspace", vaxis.Key.backspace }, .{ "delete", vaxis.Key.delete },       .{ "insert", vaxis.Key.insert },
    };
    inline for (names) |entry| if (std.mem.eql(u8, name, entry[0])) return entry[1];
    if (name.len >= 2 and name[0] == 'f') {
        const n = std.fmt.parseInt(u8, name[1..], 10) catch |err| switch (err) {
            error.InvalidCharacter, error.Overflow => return null,
        };
        if (n >= 1 and n <= 35) return vaxis.Key.f1 + n - 1;
    }
    return null;
}

fn actionFromName(name: []const u8) ?Action {
    inline for (std.meta.fields(Action)) |field| {
        if (canonicalNameEqual(name, field.name)) return @enumFromInt(field.value);
    }
    return null;
}

fn canonicalNameEqual(configured: []const u8, tag: []const u8) bool {
    return std.mem.eql(u8, configured, tag);
}

fn helpFor(action: Action) []const u8 {
    for (default_bindings) |binding| if (binding.action == action) return binding.help;
    return @tagName(action);
}

fn sameStroke(a: Stroke, b: Stroke) bool {
    return a.cp == b.cp and a.mods.eql(b.mods);
}

fn sameChord(a: Chord, b: Chord) bool {
    if (a.len() != b.len()) return false;
    for (0..a.len()) |i| if (!sameStroke(a.at(i), b.at(i))) return false;
    return true;
}

fn findChord(bindings: []const Binding, chord: Chord) ?usize {
    for (bindings, 0..) |binding, i| if (sameChord(binding.chord, chord)) return i;
    return null;
}

fn validateBindings(bindings: []const Binding) !void {
    for (bindings, 0..) |a, i| for (bindings[i + 1 ..]) |b| {
        if (sameChord(a.chord, b.chord) and a.action != b.action and contextsOverlap(a.action, b.action)) return error.AmbiguousContext;
        const shorter, const longer = if (a.chord.len() < b.chord.len()) .{ a.chord, b.chord } else .{ b.chord, a.chord };
        if (shorter.len() == longer.len()) continue;
        var prefix = true;
        for (0..shorter.len()) |j| if (!sameStroke(shorter.at(j), longer.at(j))) {
            prefix = false;
            break;
        };
        if (prefix) return error.PrefixConflict;
    };
}

pub fn supportsContext(action: Action, context: InteractionContext) bool {
    if (action == .toggle_diagnostic_logging) return switch (context) {
        .diff, .diff_source, .diff_disclosure, .diff_review_card, .sidebar, .sidebar_directory, .sidebar_file => true,
        else => false,
    };
    return switch (context) {
        .composer => action == .external_edit,
        .help, .unknown_resolution, .delete_confirmation, .buffer_search_input, .comment_overview_query => false,
        .comment_overview => switch (action) {
            .down,
            .up,
            .half_page_down,
            .half_page_up,
            .page_down,
            .page_up,
            .to_top,
            .to_bottom,
            .center,
            .cursor_view_top,
            .cursor_view_middle,
            .cursor_view_bottom,
            .scroll_row_up,
            .scroll_row_down,
            .quit,
            .help,
            .open_command_palette,
            .open_theme_overlay,
            .open_pull_request_picker,
            .open_file_finder,
            .open_review_search,
            .refresh,
            .review_comment,
            .set_verdict_approved,
            .set_verdict_changes_requested,
            .set_verdict_none,
            .submit,
            .recover_submission,
            .focus_next_pane,
            .show_comment_overview,
            .show_diff_pane,
            .open_overview_entry,
            .edit_overview_query,
            .toggle_overview_unresolved,
            .toggle_overview_drafts,
            .toggle_overview_mine,
            .toggle_overview_order,
            => true,
            else => false,
        },
        .review_search => switch (action) {
            .next_review_search_occurrence,
            .previous_review_search_occurrence,
            .open_search_occurrence,
            .half_page_down,
            .half_page_up,
            => true,
            else => false,
        },
        .file_finder, .pull_request_picker, .command_palette, .theme_overlay => switch (action) {
            .up, .down, .confirm_picker, .quit => true,
            else => false,
        },
        .sidebar_directory => switch (action) {
            .down,
            .up,
            .left,
            .right,
            .to_top,
            .to_bottom,
            .scroll_row_up,
            .scroll_row_down,
            .quit,
            .open_browser,
            .open_file_finder,
            .open_pull_request_picker,
            .open_command_palette,
            .open_theme_overlay,
            .refresh,
            .review_comment,
            .set_verdict_approved,
            .set_verdict_changes_requested,
            .set_verdict_none,
            .submit,
            .recover_submission,
            .resolve_unpublished,
            .link_existing_comment,
            .help,
            .toggle_layout,
            .cycle_scope,
            .toggle_directory,
            .focus_next_pane,
            .show_comment_overview,
            .show_diff_pane,
            => true,
            else => false,
        },
        .sidebar_file => switch (action) {
            .down,
            .up,
            .left,
            .right,
            .to_top,
            .to_bottom,
            .scroll_row_up,
            .scroll_row_down,
            .quit,
            .open_browser,
            .open_file_finder,
            .open_pull_request_picker,
            .open_command_palette,
            .open_theme_overlay,
            .refresh,
            .file_comment,
            .review_comment,
            .set_verdict_approved,
            .set_verdict_changes_requested,
            .set_verdict_none,
            .submit,
            .recover_submission,
            .resolve_unpublished,
            .link_existing_comment,
            .help,
            .toggle_layout,
            .cycle_scope,
            .focus_file,
            .toggle_file_read,
            .focus_next_pane,
            .show_comment_overview,
            .show_diff_pane,
            => true,
            else => false,
        },
        .sidebar => switch (action) {
            .down,
            .up,
            .left,
            .right,
            .to_top,
            .to_bottom,
            .scroll_row_up,
            .scroll_row_down,
            .quit,
            .open_browser,
            .open_file_finder,
            .open_pull_request_picker,
            .open_command_palette,
            .open_theme_overlay,
            .refresh,
            .review_comment,
            .set_verdict_approved,
            .set_verdict_changes_requested,
            .set_verdict_none,
            .submit,
            .recover_submission,
            .help,
            .focus_next_pane,
            .show_comment_overview,
            .show_diff_pane,
            => true,
            else => false,
        },
        .detecting => action == .quit,
        .browser => switch (action) {
            .quit, .help, .refresh, .close_browser, .cycle_browser_sort => true,
            else => false,
        },
        .browser_repository, .browser_pull_request => switch (action) {
            .down,
            .up,
            .left,
            .right,
            .to_top,
            .to_bottom,
            .half_page_down,
            .half_page_up,
            .open_browser_entry,
            => true,
            else => supportsContext(action, .browser),
        },
        .diff_disclosure => switch (action) {
            .toggle_disclosure => true,
            else => supportsContext(action, .diff),
        },
        .diff_review_card => switch (action) {
            .toggle_review_card, .reply, .edit_review_item, .reanchor_review_item, .delete_review_item => true,
            else => supportsContext(action, .diff),
        },
        .diff_source => switch (action) {
            .inline_comment, .suggest, .yank => true,
            else => supportsContext(action, .diff),
        },
        .diff => switch (action) {
            .down,
            .up,
            .half_page_down,
            .half_page_up,
            .page_down,
            .page_up,
            .to_top,
            .to_bottom,
            .center,
            .scroll_cursor_top,
            .scroll_cursor_bottom,
            .cursor_view_top,
            .cursor_view_middle,
            .cursor_view_bottom,
            .scroll_row_up,
            .scroll_row_down,
            .select_down,
            .select_up,
            .quit,
            .open_browser,
            .open_file_finder,
            .open_buffer_search,
            .clear_buffer_search,
            .open_review_search,
            .next_search_occurrence,
            .previous_search_occurrence,
            .open_pull_request_picker,
            .open_command_palette,
            .open_theme_overlay,
            .refresh,
            .inline_comment,
            .file_comment,
            .review_comment,
            .suggest,
            .set_verdict_approved,
            .set_verdict_changes_requested,
            .set_verdict_none,
            .yank,
            .submit,
            .recover_submission,
            .resolve_unpublished,
            .link_existing_comment,
            .help,
            .toggle_select,
            .clear_selection,
            .toggle_layout,
            .cycle_scope,
            .select_old_version,
            .select_new_version,
            .isolate,
            .next_file,
            .prev_file,
            .toggle_file_read,
            .focus_next_pane,
            .show_comment_overview,
            .show_diff_pane,
            => true,
            else => false,
        },
    };
}

fn contextsOverlap(a: Action, b: Action) bool {
    inline for (std.meta.fields(InteractionContext)) |field| {
        const context: InteractionContext = @enumFromInt(field.value);
        if (supportsContext(a, context) and supportsContext(b, context)) return true;
    }
    return false;
}

/// Threads multi-chord Action grammar across keypresses. Presentation owns one
/// resolver and resets it when a replacement Session publishes. `Nav` owns the
/// Count, so the resolver only tracks the pending Keymap sequence.
pub const Resolver = struct {
    leader: ?u21 = null,
    pending: [8]Stroke = undefined,
    pending_len: u4 = 0,

    pub const Result = union(enum) {
        /// Consumed with nothing to do yet (leader armed) or an unbound key.
        none,
        /// A numeric Count digit (0–9) to feed `Nav.pushDigit`.
        digit: u8,
        /// A resolved viewer action.
        action: Action,
    };

    pub fn feed(self: *Resolver, km: Keymap, context: InteractionContext, key: KeyStroke) Result {
        if (self.pending_len > 0 and key.matches(vaxis.Key.escape, .{})) {
            self.pending_len = 0;
            self.leader = null;
            return .none;
        }
        // A numeric Count prefix.
        if (self.pending_len == 0) if (key.text) |t| {
            if (t.len == 1 and t[0] >= '0' and t[0] <= '9') return .{ .digit = t[0] - '0' };
        };
        var has_prefix = false;
        var matched_stroke: Stroke = undefined;
        for (km.bindings) |binding| {
            if (!supportsContext(binding.action, context)) continue;
            if (self.pending_len >= binding.chord.len()) continue;
            var matches = true;
            for (0..self.pending_len) |i| {
                const expected = binding.chord.at(i);
                if (!sameStroke(self.pending[i], expected)) {
                    matches = false;
                    break;
                }
            }
            if (!matches) continue;
            const expected = binding.chord.at(self.pending_len);
            if (!key.matches(expected.cp, expected.mods)) continue;
            if (self.pending_len + 1 == binding.chord.len()) {
                self.pending_len = 0;
                self.leader = null;
                return .{ .action = binding.action };
            }
            has_prefix = true;
            matched_stroke = expected;
        }
        if (has_prefix) {
            self.pending[self.pending_len] = matched_stroke;
            self.pending_len += 1;
            self.leader = self.pending[0].cp;
            return .none;
        }
        self.pending_len = 0;
        self.leader = null;
        return .none;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
const testing = std.testing;

fn plain(cp: u21) KeyStroke {
    return .{ .codepoint = cp };
}

test "single-key actions and motions resolve" {
    const km = Keymap.default;
    var res = Resolver{};
    try testing.expectEqual(Action.quit, res.feed(km, .diff, plain('q')).action);
    try testing.expectEqual(Action.down, res.feed(km, .diff, plain('j')).action);
    try testing.expectEqual(Action.to_bottom, res.feed(km, .diff, plain('G')).action);
    try testing.expectEqual(Action.cursor_view_middle, res.feed(km, .diff, plain('M')).action);
    try testing.expectEqual(Action.reply, res.feed(km, .diff_review_card, plain('r')).action);
    try testing.expectEqual(Action.help, res.feed(km, .diff, .{ .codepoint = '?', .text = "?" }).action);
    try testing.expect(res.feed(km, .diff, plain('w')) == .none);
}

test "isMotion separates movement from commands" {
    try testing.expect(isMotion(.down));
    try testing.expect(isMotion(.center));
    try testing.expect(isMotion(.select_up));
    try testing.expect(!isMotion(.reply));
    try testing.expect(!isMotion(.help));
}

test "ctrl chords resolve and don't collide with their plain letters" {
    const km = Keymap.default;
    var res = Resolver{};
    try testing.expectEqual(Action.half_page_down, res.feed(km, .diff, .{ .codepoint = 'd', .mods = .{ .ctrl = true } }).action);
    try testing.expectEqual(Action.page_down, res.feed(km, .diff, .{ .codepoint = 'f', .mods = .{ .ctrl = true } }).action);
    // Plain 'f' is a different action (cycle scope), not page down.
    try testing.expectEqual(Action.cycle_scope, res.feed(km, .diff, plain('f')).action);
    // ctrl-c quits, like q.
    try testing.expectEqual(Action.quit, res.feed(km, .diff, .{ .codepoint = 'c', .mods = .{ .ctrl = true } }).action);
    try testing.expect(res.feed(km, .diff, plain('c')) == .none);
}

test "gg and the z-leader motions need two keys" {
    const km = Keymap.default;
    var res = Resolver{};
    // First g arms the leader (nothing yet), second g fires.
    try testing.expect(res.feed(km, .diff, plain('g')) == .none);
    try testing.expectEqual(@as(?u21, 'g'), res.leader);
    try testing.expectEqual(Action.to_top, res.feed(km, .diff, plain('g')).action);
    try testing.expect(res.leader == null);

    try testing.expect(res.feed(km, .diff, plain('z')) == .none);
    try testing.expectEqual(Action.center, res.feed(km, .diff, plain('z')).action);
    try testing.expect(res.feed(km, .diff, plain('z')) == .none);
    try testing.expectEqual(Action.scroll_cursor_top, res.feed(km, .diff, plain('t')).action);
    try testing.expect(res.feed(km, .diff, plain('z')) == .none);
    try testing.expectEqual(Action.scroll_cursor_bottom, res.feed(km, .diff, plain('b')).action);
}

test "an invalid leader combo is dropped, not misread" {
    const km = Keymap.default;
    var res = Resolver{};
    try testing.expect(res.feed(km, .diff, plain('g')) == .none); // arm g
    try testing.expect(res.feed(km, .diff, plain('x')) == .none); // gx: dropped
    try testing.expect(res.leader == null);
    // A fresh 'j' after the aborted combo still moves.
    try testing.expectEqual(Action.down, res.feed(km, .diff, plain('j')).action);
}

test "numeric Count digits surface as digit results, not actions" {
    const km = Keymap.default;
    var res = Resolver{};
    const r = res.feed(km, .diff, .{ .codepoint = '5', .text = "5" });
    try testing.expectEqual(@as(u8, 5), r.digit);
}

test "shift+arrow resolves to a selection motion" {
    const km = Keymap.default;
    var res = Resolver{};
    const r = res.feed(km, .diff, .{ .codepoint = vaxis.Key.down, .mods = .{ .shift = true } });
    try testing.expectEqual(Action.select_down, r.action);
    // Plain arrow is a bare motion.
    try testing.expectEqual(Action.down, res.feed(km, .diff, plain(vaxis.Key.down)).action);
}

test "an unbound key resolves to none" {
    const km = Keymap.default;
    var res = Resolver{};
    try testing.expect(res.feed(km, .diff, plain('Z')) == .none);
}

test "Action-oriented configuration replaces all chords and empty list unbinds" {
    const overrides = [_]Override{
        .{ .action = "page_down", .sequences = &.{"ctrl-x"} },
        .{ .action = "quit", .sequences = &.{} },
        .{ .action = "review_comment", .sequences = &.{"space x c"} },
    };
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);

    var resolver = Resolver{};
    try testing.expectEqual(Action.page_down, resolver.feed(configured.keymap(), .diff, .{ .codepoint = 'x', .mods = .{ .ctrl = true } }).action);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('q')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('x')) == .none);
    try testing.expectEqual(Action.review_comment, resolver.feed(configured.keymap(), .diff, plain('c')).action);
}

test "Escape cancels a pending sequence and aliases normalize before conflict checks" {
    const overrides = [_]Override{.{ .action = "review_comment", .sequences = &.{"space x c"} }};
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    var resolver = Resolver{};
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(vaxis.Key.escape)) == .none);
    try testing.expectEqual(Action.reply, resolver.feed(configured.keymap(), .diff_review_card, plain('r')).action);

    try testing.expectEqual(SequenceConflict.duplicate, (try sequenceConflict("ctrl-d", "control-d")).?);
    try testing.expectEqual(SequenceConflict.prefix, (try sequenceConflict("space r", "space r c")).?);
}

test "Enter resolves to the precise Action for mutually exclusive targets" {
    var resolver = Resolver{};
    try testing.expectEqual(Action.toggle_disclosure, resolver.feed(.default, .diff_disclosure, plain(vaxis.Key.enter)).action);
    try testing.expectEqual(Action.toggle_review_card, resolver.feed(.default, .diff_review_card, plain(vaxis.Key.enter)).action);
    try testing.expectEqual(Action.toggle_directory, resolver.feed(.default, .sidebar_directory, plain(vaxis.Key.enter)).action);
    try testing.expectEqual(Action.focus_file, resolver.feed(.default, .sidebar_file, plain(vaxis.Key.enter)).action);
    try testing.expectEqual(Action.confirm_picker, resolver.feed(.default, .file_finder, plain(vaxis.Key.enter)).action);
    try testing.expect(resolver.feed(.default, .composer, plain(vaxis.Key.enter)) == .none);
}

test "ctrl-e resolves to External Edit only in Composer context" {
    var resolver = Resolver{};
    const key: KeyStroke = .{ .codepoint = 'e', .mods = .{ .ctrl = true } };
    try testing.expectEqual(Action.external_edit, resolver.feed(.default, .composer, key).action);
    try testing.expectEqual(Action.scroll_row_down, resolver.feed(.default, .diff, key).action);
}

test "the default bindings are themselves unambiguous and prefix-free" {
    try validateBindings(&default_bindings);
    var resolver = Resolver{};
    try testing.expectEqual(Action.reanchor_review_item, resolver.feed(.default, .diff_review_card, plain('a')).action);
    // Re-anchor belongs to a ReviewCard, not to bare source.
    try testing.expect(resolver.feed(.default, .diff_source, plain('a')) == .none);
}

test "Selected Version Actions resolve by default and remain strictly configurable" {
    var resolver: Resolver = .{};
    for ([_]InteractionContext{ .diff, .diff_source, .diff_disclosure, .diff_review_card }) |context| {
        try testing.expectEqual(Action.select_old_version, resolver.feed(.default, context, plain('h')).action);
        try testing.expectEqual(Action.select_old_version, resolver.feed(.default, context, .{ .codepoint = special.left }).action);
        try testing.expectEqual(Action.select_new_version, resolver.feed(.default, context, plain('l')).action);
        try testing.expectEqual(Action.select_new_version, resolver.feed(.default, context, .{ .codepoint = special.right }).action);
    }
    try testing.expectEqual(Action.left, resolver.feed(.default, .sidebar, plain('h')).action);
    try testing.expectEqual(Action.right, resolver.feed(.default, .sidebar, plain('l')).action);
    try testing.expect(resolver.feed(.default, .diff, plain('g')) == .none);
    try testing.expect(resolver.feed(.default, .diff, plain('<')) == .none);
    try testing.expect(resolver.feed(.default, .diff, plain('g')) == .none);
    try testing.expect(resolver.feed(.default, .diff, plain('>')) == .none);

    const overrides = [_]Override{
        .{ .action = "select_old_version", .sequences = &.{} },
        .{ .action = "select_new_version", .sequences = &.{"space n"} },
    };
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    resolver = .{};
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('h')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, .{ .codepoint = special.left }) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('l')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expectEqual(Action.select_new_version, resolver.feed(configured.keymap(), .diff, plain('n')).action);
    try testing.expectError(error.UnknownAction, validateOverride(.{ .action = "select_previous_version" }));
}

test "default Reviewer Verdict Actions resolve and remain configurable" {
    var resolver: Resolver = .{};
    try testing.expect(resolver.feed(Keymap.default, .diff, plain('g')) == .none);
    try testing.expectEqual(Action.set_verdict_approved, resolver.feed(Keymap.default, .diff, plain('a')).action);
    try testing.expect(resolver.feed(Keymap.default, .diff, plain('g')) == .none);
    try testing.expectEqual(Action.set_verdict_changes_requested, resolver.feed(Keymap.default, .diff, plain('c')).action);
    try testing.expect(resolver.feed(Keymap.default, .diff, plain('g')) == .none);
    try testing.expectEqual(Action.set_verdict_none, resolver.feed(Keymap.default, .diff, plain('n')).action);

    const overrides = [_]Override{.{ .action = "set_verdict_approved", .sequences = &.{"space a"} }};
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    resolver = .{};
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expectEqual(Action.set_verdict_approved, resolver.feed(configured.keymap(), .diff, plain('a')).action);
}

test "same chord is rejected when Actions overlap in an Interaction Context" {
    const overrides = [_]Override{
        .{ .action = "down", .sequences = &.{"x"} },
        .{ .action = "up", .sequences = &.{"x"} },
    };
    try testing.expectError(error.AmbiguousContext, Keymap.fromOverrides(testing.allocator, &overrides));
}

test "M21 Buffer Search Actions resolve in every DiffPane context and remain configurable" {
    inline for (.{ InteractionContext.diff, .diff_source, .diff_disclosure, .diff_review_card }) |context| {
        var resolver: Resolver = .{};
        try testing.expectEqual(Action.open_buffer_search, resolver.feed(.default, context, plain('/')).action);
        try testing.expectEqual(Action.next_search_occurrence, resolver.feed(.default, context, plain('n')).action);
        try testing.expectEqual(Action.previous_search_occurrence, resolver.feed(.default, context, plain('N')).action);
        try testing.expect(resolver.feed(.default, context, plain('g')) == .none);
        try testing.expectEqual(Action.clear_buffer_search, resolver.feed(.default, context, plain('/')).action);
    }

    const overrides = [_]Override{.{ .action = "open_buffer_search", .sequences = &.{"space s"} }};
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    var resolver: Resolver = .{};
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('/')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expectEqual(Action.open_buffer_search, resolver.feed(configured.keymap(), .diff, plain('s')).action);
}

test "M24 browser Actions resolve only in their contexts and remain configurable" {
    var resolver: Resolver = .{};
    inline for (.{ InteractionContext.sidebar, .sidebar_directory, .sidebar_file, .diff, .diff_source, .diff_disclosure, .diff_review_card }) |context| {
        try testing.expectEqual(Action.open_browser, resolver.feed(.default, context, plain('b')).action);
    }
    inline for (.{ InteractionContext.browser, .browser_repository, .browser_pull_request }) |context| {
        try testing.expectEqual(Action.close_browser, resolver.feed(.default, context, plain('b')).action);
        try testing.expectEqual(Action.close_browser, resolver.feed(.default, context, plain(special.escape)).action);
        try testing.expectEqual(Action.refresh, resolver.feed(.default, context, plain('R')).action);
        try testing.expect(resolver.feed(.default, context, plain('p')) == .none);
        try testing.expect(resolver.feed(.default, context, .{ .codepoint = 'p', .mods = .{ .ctrl = true } }) == .none);
    }
    try testing.expect(resolver.feed(.default, .browser, plain(special.enter)) == .none);
    try testing.expect(resolver.feed(.default, .browser, plain('j')) == .none);
    inline for (.{ InteractionContext.browser_repository, .browser_pull_request }) |context| {
        try testing.expectEqual(Action.open_browser_entry, resolver.feed(.default, context, plain(special.enter)).action);
        try testing.expectEqual(Action.down, resolver.feed(.default, context, plain('j')).action);
        try testing.expectEqual(Action.left, resolver.feed(.default, context, plain('h')).action);
        try testing.expectEqual(Action.right, resolver.feed(.default, context, plain('l')).action);
    }
    for (std.enums.values(InteractionContext)) |context| {
        const pane = switch (context) {
            .sidebar, .sidebar_directory, .sidebar_file, .diff, .diff_source, .diff_disclosure, .diff_review_card => true,
            else => false,
        };
        const browser = context == .browser or context == .browser_repository or context == .browser_pull_request;
        try testing.expectEqual(pane, supportsContext(.open_browser, context));
        try testing.expectEqual(browser, supportsContext(.close_browser, context));
        try testing.expectEqual(browser and context != .browser, supportsContext(.open_browser_entry, context));
    }

    const overrides = [_]Override{
        .{ .action = "open_browser", .sequences = &.{"space b"} },
        .{ .action = "close_browser", .sequences = &.{} },
        .{ .action = "open_browser_entry", .sequences = &.{"o"} },
    };
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    resolver = .{};
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('b')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expectEqual(Action.open_browser, resolver.feed(configured.keymap(), .diff, plain('b')).action);
    try testing.expect(resolver.feed(configured.keymap(), .browser, plain('b')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .browser, plain(special.escape)) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .browser_repository, plain(special.enter)) == .none);
    try testing.expectEqual(Action.open_browser_entry, resolver.feed(configured.keymap(), .browser_pull_request, plain('o')).action);
}

test "M24 startup only quit resolves in the Detecting Frame" {
    for (std.enums.values(Action)) |action| try testing.expectEqual(action == .quit, supportsContext(action, .detecting));
    var resolver: Resolver = .{};
    try testing.expectEqual(Action.quit, resolver.feed(.default, .detecting, plain('q')).action);
    for ("bjkpR?") |key| try testing.expect(resolver.feed(.default, .detecting, plain(key)) == .none);
}

test "M24 browser s cycles the Browser Sort only in the Browser contexts" {
    var resolver: Resolver = .{};
    for (std.enums.values(InteractionContext)) |context| {
        const browser = context == .browser or context == .browser_repository or context == .browser_pull_request;
        try testing.expectEqual(browser, supportsContext(.cycle_browser_sort, context));
    }
    inline for (.{ InteractionContext.browser, .browser_repository, .browser_pull_request }) |context| {
        try testing.expectEqual(Action.cycle_browser_sort, resolver.feed(.default, context, plain('s')).action);
    }
    inline for (.{ InteractionContext.diff, .diff_source, .diff_disclosure, .diff_review_card, .sidebar_directory, .sidebar_file }) |context| {
        try testing.expectEqual(Action.toggle_layout, resolver.feed(.default, context, plain('s')).action);
    }
}
test "M29 overview g o and g d resolve in every Pane context and remain configurable" {
    try validateBindings(&default_bindings);
    inline for (.{ InteractionContext.diff, .diff_source, .diff_disclosure, .diff_review_card, .sidebar, .sidebar_directory, .sidebar_file, .comment_overview }) |context| {
        var resolver: Resolver = .{};
        try testing.expect(resolver.feed(.default, context, plain('g')) == .none);
        try testing.expectEqual(Action.show_comment_overview, resolver.feed(.default, context, plain('o')).action);
        try testing.expect(resolver.feed(.default, context, plain('g')) == .none);
        try testing.expectEqual(Action.show_diff_pane, resolver.feed(.default, context, plain('d')).action);
    }
    var overview: Resolver = .{};
    try testing.expectEqual(Action.down, overview.feed(.default, .comment_overview, plain('j')).action);
    try testing.expectEqual(Action.open_file_finder, overview.feed(.default, .comment_overview, plain('F')).action);
    try testing.expectEqualStrings("show Comment Overview", helpFor(.show_comment_overview));
    try testing.expectEqualStrings("show DiffPane", helpFor(.show_diff_pane));

    const overrides = [_]Override{
        .{ .action = "show_comment_overview", .sequences = &.{"space o"} },
        .{ .action = "show_diff_pane", .sequences = &.{} },
    };
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    var resolver: Resolver = .{};
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('g')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('o')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expectEqual(Action.show_comment_overview, resolver.feed(configured.keymap(), .diff, plain('o')).action);
    try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain('g')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain('d')) == .none);
}

test "M29 overview g f opens Review Search from the Comment Overview and remains configurable" {
    try validateBindings(&default_bindings);
    var resolver: Resolver = .{};
    try testing.expect(resolver.feed(.default, .comment_overview, plain('g')) == .none);
    try testing.expectEqual(Action.open_review_search, resolver.feed(.default, .comment_overview, plain('f')).action);
    try testing.expect(!supportsContext(.open_review_search, .comment_overview_query));

    const overrides = [_]Override{.{ .action = "open_review_search", .sequences = &.{"space f"} }};
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain('g')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain('f')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain(' ')) == .none);
    try testing.expectEqual(Action.open_review_search, resolver.feed(configured.keymap(), .comment_overview, plain('f')).action);
}

test "M29 overview Enter opens the selected entry only in the Comment Overview and remains configurable" {
    try validateBindings(&default_bindings);
    var resolver: Resolver = .{};
    try testing.expectEqual(Action.open_overview_entry, resolver.feed(.default, .comment_overview, plain(vaxis.Key.enter)).action);
    try testing.expectEqual(Action.toggle_disclosure, resolver.feed(.default, .diff_disclosure, plain(vaxis.Key.enter)).action);
    try testing.expectEqual(Action.focus_file, resolver.feed(.default, .sidebar_file, plain(vaxis.Key.enter)).action);
    try testing.expectEqualStrings("open entry in DiffPane", helpFor(.open_overview_entry));
    inline for (.{ InteractionContext.diff, .diff_review_card, .sidebar, .review_search }) |context| try testing.expect(!supportsContext(.open_overview_entry, context));

    const overrides = [_]Override{.{ .action = "open_overview_entry", .sequences = &.{"space enter"} }};
    var configured = try Keymap.fromOverrides(testing.allocator, &overrides);
    defer configured.deinit(testing.allocator);
    try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain(vaxis.Key.enter)) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain(' ')) == .none);
    try testing.expectEqual(Action.open_overview_entry, resolver.feed(configured.keymap(), .comment_overview, plain(vaxis.Key.enter)).action);
}

test "M29 overview /, u, d, a, and o filter and order only in the Comment Overview and remain configurable" {
    try validateBindings(&default_bindings);
    const cases = [_]struct { key: u21, action: Action, other: ?Action, help: []const u8, name: []const u8 }{
        .{ .key = '/', .action = .edit_overview_query, .other = .open_buffer_search, .help = "filter Comment Overview", .name = "edit_overview_query" },
        .{ .key = 'u', .action = .toggle_overview_unresolved, .other = null, .help = "unresolved only", .name = "toggle_overview_unresolved" },
        .{ .key = 'd', .action = .toggle_overview_drafts, .other = null, .help = "Drafts only", .name = "toggle_overview_drafts" },
        .{ .key = 'a', .action = .toggle_overview_mine, .other = null, .help = "mine only", .name = "toggle_overview_mine" },
        .{ .key = 'o', .action = .toggle_overview_order, .other = .isolate, .help = "toggle Comment order", .name = "toggle_overview_order" },
    };
    for (cases) |case| {
        var resolver: Resolver = .{};
        try testing.expectEqual(case.action, resolver.feed(.default, .comment_overview, plain(case.key)).action);
        try testing.expect(resolver.feed(.default, .comment_overview_query, plain(case.key)) == .none);
        try testing.expectEqualStrings(case.help, helpFor(case.action));
        for (std.enums.values(InteractionContext)) |context| try testing.expectEqual(context == .comment_overview, supportsContext(case.action, context));
        if (case.other) |other| try testing.expectEqual(other, resolver.feed(.default, .diff, plain(case.key)).action);
        try testing.expectEqual(Action.reanchor_review_item, resolver.feed(.default, .diff_review_card, plain('a')).action);

        const rebound = [_]Override{.{ .action = case.name, .sequences = &.{"space x"} }};
        var configured = try Keymap.fromOverrides(testing.allocator, &rebound);
        defer configured.deinit(testing.allocator);
        try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain(case.key)) == .none);
        try testing.expect(resolver.feed(configured.keymap(), .comment_overview, plain(' ')) == .none);
        try testing.expectEqual(case.action, resolver.feed(configured.keymap(), .comment_overview, plain('x')).action);

        const unbound = [_]Override{.{ .action = case.name, .sequences = &.{} }};
        var removed = try Keymap.fromOverrides(testing.allocator, &unbound);
        defer removed.deinit(testing.allocator);
        try testing.expect(resolver.feed(removed.keymap(), .comment_overview, plain(case.key)) == .none);
    }
}

test "M22 read m toggles File read in File contexts and stays configurable" {
    var resolver: Resolver = .{};
    for ([_]InteractionContext{ .sidebar_file, .diff, .diff_source, .diff_disclosure, .diff_review_card }) |context| {
        try testing.expectEqual(Action.toggle_file_read, resolver.feed(.default, context, plain('m')).action);
    }
    try testing.expect(resolver.feed(.default, .sidebar_directory, plain('m')) == .none);
    try testing.expect(resolver.feed(.default, .sidebar, plain('m')) == .none);
    try testing.expect(resolver.feed(.default, .comment_overview, plain('m')) == .none);
    try testing.expect(!supportsContext(.toggle_file_read, .comment_overview));

    const rebound = [_]Override{.{ .action = "toggle_file_read", .sequences = &.{"space m"} }};
    var configured = try Keymap.fromOverrides(testing.allocator, &rebound);
    defer configured.deinit(testing.allocator);
    resolver = .{};
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain('m')) == .none);
    try testing.expect(resolver.feed(configured.keymap(), .diff, plain(' ')) == .none);
    try testing.expectEqual(Action.toggle_file_read, resolver.feed(configured.keymap(), .diff, plain('m')).action);
    try testing.expectEqualStrings("toggle File read", helpFor(.toggle_file_read));

    const unbound = [_]Override{.{ .action = "toggle_file_read", .sequences = &.{} }};
    var without = try Keymap.fromOverrides(testing.allocator, &unbound);
    defer without.deinit(testing.allocator);
    resolver = .{};
    try testing.expect(resolver.feed(without.keymap(), .sidebar_file, plain('m')) == .none);
}
