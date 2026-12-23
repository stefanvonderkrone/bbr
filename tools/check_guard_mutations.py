#!/usr/bin/env python3
"""Fail when a guard's tests still pass after the guard is removed.

Each mutation removes or weakens one guard in a scratch copy of the tree.
The named `zig build` step must then fail with a test failure.
Add an entry for each guard that a ticket adds.
Each worker reuses one scratch path under `.zig-cache/guard-mutations/`. The Zig cache keys the
C and C++ objects by source path, so a fixed path lets each mutation reuse them. A lock file
keeps a second run of the tool out of the slots that this run uses.
All scratch builds share the `.zig-cache` of the checkout. CI splits the entries over several jobs
with `--shard`, and each job runs the baselines of the steps in its shard. The split balances the
seconds of each entry and of each baseline that its shard must run.
An entry may take ENTRY_FACTOR times the baseline of its step, but at least ENTRY_TIMEOUT, so a
slow runner gives it more time. `--budget` ends every build before the CI job limit, so a hang is
still named.
Usage: check_guard_mutations.py [--only ID | --shard I/N] [--jobs N] [--budget SECONDS]
"""

import argparse
from collections import namedtuple
from concurrent.futures import ThreadPoolExecutor
import contextlib
import fcntl
import os
from pathlib import Path
import queue
import shutil
import signal
import subprocess
import sys
import threading
import time

# `seconds` is the median time of the entry on a fast CI runner. The shard split uses it. For a new
# entry, take the time of a similar entry of its step until CI measures it.
Mutation = namedtuple("Mutation", "id file original mutated step seconds")

HIGHLIGHTER = "src/highlight/tree_sitter_highlighter.zig"
PREDICATES = "src/highlight/query_predicates.zig"
TERMINAL_TEXT = "src/terminal_text.zig"
REJECTION = "src/bitbucket/client.zig"
OUTPUT = "src/api/output.zig"
PACK = "tools/pack_grammar_libraries.zig"
LOADER = "src/highlight/grammar_libraries.zig"
ENRICHMENT = "src/tui/file_enrichment.zig"
PRESENTATION = "src/tui/presentation.zig"
FRAME = "src/tui/frame.zig"
APP = "src/tui/app.zig"
CODE = "src/tui/code_highlighting.zig"
SUMMARY_CACHE = "src/bitbucket/summary_cache.zig"
KEYMAP = "src/tui/keymap.zig"
TRANSPORT = "src/http/std_client.zig"
HTTP_SEAM = "src/http/client.zig"
IMAGE_RULES = "src/http/image.zig"
MUTATIONS = [
    Mutation("m27-parent-range-clip", HIGHLIGHTER,
             "if (parent.ranges.len == 0) return",
             "if (true or parent.ranges.len == 0) return",
             "test-builtin-grammars", 36),
    Mutation("m27-capture-clip", HIGHLIGHTER,
             "if (layer.ranges.len == 0) {",
             "if (true or layer.ranges.len == 0) {",
             "test-builtin-grammars", 39),
    Mutation("m27-offset-utf8-boundary", HIGHLIGHTER,
             "if (start >= end or !predicate_mod.utf8Boundary(content, start) or !predicate_mod.utf8Boundary(content, end)) return;",
             "if (start >= end) return;",
             "test-builtin-grammars", 38),
    Mutation("m27-injection-depth", HIGHLIGHTER,
             "if (layer.depth == max_injection_depth) continue;",
             "if (layer.depth == max_injection_depth + 1) continue;",
             "test-builtin-grammars", 38),
    Mutation("m27-include-children", HIGHLIGHTER,
             "if (settings.include_children) return",
             "if (false and settings.include_children) return",
             "test-builtin-grammars", 37),
    Mutation("m27-combined", HIGHLIGHTER,
             "if (settings.combined) {",
             "if (false and settings.combined) {",
             "test-builtin-grammars", 42),
    Mutation("m27-lazy-reuse", HIGHLIGHTER,
             "if (slot.ready.load(.acquire)) return &slot.package;\n"
             "        const loaded = if (self.libraries) |libraries| libraries.request(grammar, kind) orelse return null else null;\n"
             "        slot.lock.lockUncancelable(self.io);\n"
             "        defer slot.lock.unlock(self.io);\n"
             "        if (slot.ready.load(.monotonic)) return &slot.package;",
             "const loaded = if (self.libraries) |libraries| libraries.request(grammar, kind) orelse return null else null;\n"
             "        slot.lock.lockUncancelable(self.io);\n"
             "        defer slot.lock.unlock(self.io);",
             "test-builtin-grammars", 181),
    Mutation("m33-per-slot-lock", HIGHLIGHTER,
             "slot.lock.lockUncancelable(self.io);\n        defer slot.lock.unlock(self.io);",
             "self.slots[0].lock.lockUncancelable(self.io);\n        defer self.slots[0].lock.unlock(self.io);",
             "test-builtin-grammars", 44),
    Mutation("m33-one-preparation-lock", HIGHLIGHTER,
             "slot.lock.lockUncancelable(self.io);\n        defer slot.lock.unlock(self.io);",
             "",
             "test-builtin-grammars", 94),
    Mutation("m33-ready-after-prepare", HIGHLIGHTER,
             "slot.package = try prepare(self.allocator, grammarSource(grammar, loaded) orelse return error.MissingBuiltInGrammar, self.diagnostic);\n"
             "        slot.ready.store(true, .release);",
             "slot.ready.store(true, .release);\n"
             "        slot.package = try prepare(self.allocator, grammarSource(grammar, loaded) orelse return error.MissingBuiltInGrammar, self.diagnostic);",
             "test-builtin-grammars", 97),
    Mutation("m33-one-preparation-recheck", HIGHLIGHTER,
             "if (slot.ready.load(.monotonic)) return &slot.package;",
             "if (false) return &slot.package;",
             "test-builtin-grammars", 104),
    Mutation("m27-lazy-init", HIGHLIGHTER,
             "return .{ .registry = registry, .packages = .{ .allocator = allocator, .io = io, .diagnostic = diagnostic_handle.withLeaf(null), .libraries = libraries } };",
             "var self: TreeSitterHighlighter = .{ .registry = registry, .packages = .{ .allocator = allocator, .io = io, .diagnostic = diagnostic_handle.withLeaf(null), .libraries = libraries } }; "
             "for (std.meta.tags(BuiltInGrammar)) |grammar| _ = self.packages.get(grammar, .passive) catch null; return self;",
             "test-builtin-grammars", 292),
    Mutation("m27-predicate-negation", PREDICATES,
             "== predicate.negated) return false;",
             "== false) return false;",
             "test-builtin-grammars", 98),
    Mutation("m27-parent-only", PREDICATES,
             "if (operands.parent_only) return false;",
             "if (false and operands.parent_only) return false;",
             "test-builtin-grammars", 94),
    Mutation("control-bytes-line-filter", TERMINAL_TEXT,
             "pub fn writeLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {\n    var filter: Filter = .init(text);",
             "pub fn writeLine(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {\n    if (text.len >= 0) return writer.writeAll(text);\n    var filter: Filter = .init(text);",
             "test-terminal-text", 71),
    Mutation("control-bytes-string-cap", TERMINAL_TEXT,
             "return if (found.end - start <= max_string_len) found.after else null;",
             "return if (found.end - start <= std.math.maxInt(usize)) found.after else null;",
             "test-terminal-text", 71),
    Mutation("control-bytes-terminator-cache", TERMINAL_TEXT,
             "if (found.at >= payload) return found;",
             "if (false and found.at >= payload) return found;",
             "test-terminal-text", 13),
    Mutation("control-bytes-bel-ends-only-osc", TERMINAL_TEXT,
             "0x90, 0x98, 0x9e, 0x9f => self.other.skip(",
             "0x90, 0x98, 0x9e, 0x9f => self.osc.skip(",
             "test-terminal-text", 15),
    Mutation("control-bytes-redaction-placeholder", REJECTION,
             "if (end != position) {",
             "if (false and end != position) {",
             "test-terminal-text", 14),
    Mutation("control-bytes-indented-block", OUTPUT,
             "allocPrint(init.gpa, \"{f}\", .{block(text)});\n    defer init.gpa.free(filtered);\n    const body = std.mem.trimEnd(u8, filtered, \"\\n\");\n"
             "    if (body.len == 0) return;\n    var lines = std.mem.splitScalar(u8, body, '\\n');\n"
             "    while (lines.next()) |part| try printLine(init, \"{s}{s}\", .{ prefix, part });",
             "allocPrint(init.gpa, \"{s}\", .{text});\n    defer init.gpa.free(filtered);\n    const body = std.mem.trimEnd(u8, filtered, \"\\n\");\n"
             "    if (body.len == 0) return;\n    var lines = std.mem.splitScalar(u8, body, '\\n');\n"
             "    while (lines.next()) |part| try printLine(init, \"{s}{f}\", .{ prefix, block(part) });",
             "test-terminal-text", 15),
    Mutation("m33-pack-pin-check", PACK,
             "if (decoded.len != pin.size or !std.mem.eql(u8, &decoded_sha256, &pin.sha256)) return error.PinMismatch;",
             "",
             "test-grammar-library-pack", 13),
    Mutation("m33-pack-dictionary-limit", PACK,
             "if (library.len > dictionary_size) return error.LibraryTooLarge;",
             "",
             "test-grammar-library-pack", 14),
    Mutation("m33-pin-before-open-file", LOADER,
             ".damaged => return .damaged,\n            .matches => {},",
             ".damaged => {},\n            .matches => {},",
             "test-grammar-library-loader", 161),
    Mutation("m33-touch-old-file", LOADER,
             "if (now.nanoseconds - stat.mtime.nanoseconds <= std.time.ns_per_day) return false;",
             "if (true or now.nanoseconds - stat.mtime.nanoseconds <= std.time.ns_per_day) return false;",
             "test-grammar-library-loader", 198),
    Mutation("m33-touch-once-a-day", LOADER,
             "if (now.nanoseconds - stat.mtime.nanoseconds <= std.time.ns_per_day) return false;",
             "if (false and now.nanoseconds - stat.mtime.nanoseconds <= std.time.ns_per_day) return false;",
             "test-grammar-library-loader", 178),
    Mutation("m33-cleanup-age", LOADER,
             "if (now.nanoseconds - stat.mtime.nanoseconds <= max_build_age.nanoseconds) return;",
             "if (now.nanoseconds - stat.mtime.nanoseconds < std.math.minInt(i96)) return;",
             "test-grammar-library-loader", 202),
    Mutation("m33-cleanup-owner", LOADER,
             "const build = switch (try openPrivate(run.loader, target, name, false)) {",
             "const build = switch (@as(Private, .{ .open = .{ .dir = target.openDir(io, name, .{ .iterate = true }) catch |err| return run.cleanupFailure(err), .made = false } })) {",
             "test-grammar-library-loader", 218),
    Mutation("m33-cleanup-margin", LOADER,
             "const max_build_age: std.Io.Duration = .fromSeconds(31 * 24 * 60 * 60);",
             "const max_build_age: std.Io.Duration = .fromSeconds(30 * 24 * 60 * 60);",
             "test-grammar-library-loader", 206),
    Mutation("m33-cleanup-lock", LOADER,
             "if (!locked) return;",
             "if (false and !locked) return;",
             "test-grammar-library-loader", 210),
    Mutation("m33-build-lock", LOADER,
             "if (purpose == .inspect) break build;",
             "if (true or purpose == .inspect) break build;",
             "test-grammar-library-loader", 217),
    Mutation("m33-build-lock-recheck", LOADER,
             ".gone => cause = error.BuildFolderGone,",
             ".gone => break build,",
             "test-grammar-library-loader", 200),
    Mutation("m33-cleanup-same-folder", LOADER,
             "if (!(isLinked(io, target, name, build) catch |err| return run.cleanupFailure(err))) return;",
             "",
             "test-grammar-library-loader", 178),
    Mutation("m33-build-lock-retry", LOADER,
             "const build = for (0..build_lock_tries) |try_index| {",
             "const build = for (0..1) |try_index| {",
             "test-grammar-library-loader", 134),
    Mutation("m33-build-lock-keeps-made", LOADER,
             "made = made or build.made;",
             "made = build.made;",
             "test-grammar-library-loader", 161),
    Mutation("m33-build-lock-wait", LOADER,
             "const locked = asFile(build).tryLock(io, .shared) catch |err| switch (err) {",
             "const locked = true;\n    asFile(build).lock(io, .shared) catch |err| switch (err) {",
             "test-grammar-library-loader", 194),
    Mutation("m33-cleanup-once", LOADER,
             "and !run.loader.cleaned.getPtr(kind).swap(true, .monotonic)) {",
             "and !run.loader.cleaned.getPtr(kind).swap(false, .monotonic)) {",
             "test-grammar-library-loader", 155),
    Mutation("m33-pin-before-open-memory", LOADER,
             "if (decoded.len != entry.size or !pinMatches(decoded, entry)) return run.note(.unpack_mismatch, .validate, error.PinMismatch, @src());",
             "",
             "test-grammar-library-loader", 152),
    Mutation("m33-temp-store-owner", LOADER,
             "if (found.uid != loader.os.euid) return closePrivate(io, dir, .{ .foreign = .{ .owner = found.uid } });",
             "",
             "test-grammar-library-loader", 178),
    Mutation("m33-temp-store-ancestors", LOADER,
             "if (ancestorsLetOthersRename(real_root, loader.os.euid) catch |err| return failedOpen(err)) return .{ .foreign = .root_open };",
             "",
             "test-grammar-library-loader", 175),
    Mutation("m33-store-owner", LOADER,
             "const store = try openPrivate(loader, owned_dir, std.fs.path.basename(path), purpose == .create);",
             "const store: Private = .{ .open = .{ .dir = owned_dir.createDirPathOpen(io, std.fs.path.basename(path), .{ .open_options = .{ .iterate = true } }) catch |err| return failedOpen(err), .made = false } };",
             "test-grammar-library-loader", 170),
    Mutation("m33-store-ancestors", LOADER,
             "if (ancestorsLetOthersRename(real_shared, loader.os.euid) catch |err| return failedOpen(err)) return .{ .foreign = .root_open };",
             "",
             "test-grammar-library-loader", 140),
    Mutation("m33-lookup-order", LOADER,
             "const lookup_order = [_]Place{ .package, .store, .memory, .temp_store };",
             "const lookup_order = [_]Place{ .store, .package, .memory, .temp_store };",
             "test-grammar-library-loader", 164),
    Mutation("m33-rehighlight-stale", ENRICHMENT,
             "if (current != .content or current.content != side) return error.Stale;",
             "if (false and (current != .content or current.content != side)) return error.Stale;",
             "test-rehighlight", 6),
    Mutation("m33-rehighlight-once", ENRICHMENT,
             "if (stored.rehighlighting) return .none;\n",
             "",
             "test-rehighlight", 62),
    Mutation("m33-rehighlight-ready-meet", ENRICHMENT,
             "side.content.awaiting.intersectWith(self.ready_grammars).count() != 0",
             "side.content.awaiting.intersectWith(self.ready_grammars.unionWith(.initFull())).count() != 0",
             "test-rehighlight", 62),
    Mutation("m33-rehighlight-eviction-keeps-request", ENRICHMENT,
             "self.files[victim].new = retainedTerminalSide(self.files[victim].new);",
             "self.files[victim].new = retainedTerminalSide(self.files[victim].new);\n            self.files[victim].rehighlighting = false;",
             "test-rehighlight", 64),
    Mutation("m33-rehighlight-batch-lease", PRESENTATION,
             "for (job.enrichments.items) |enriched| published.session.enrichment.holdAdmission(enriched.index);\n"
             "        for (job.enrichments.items) |*enriched| {\n"
             "            if (enriched.hold) {\n"
             "                published.session.enrichment.hold(enriched.index);\n"
             "                published.review_search.held.?[enriched.index] = true;\n"
             "            }\n"
             "            published.session.enrichment.commitCacheUpdate();\n"
             "            _ = published.session.enrichment.stageAdmission(enriched.index, &enriched.result) catch |err| switch (err) {\n"
             "                error.AlreadyAdmitted, error.AlreadyTransferred, error.FileOutOfRange, error.Stale => unreachable,\n"
             "            };\n"
             "            // A re-highlight result still holds the replaced sides.\n"
             "            enriched.result.deinit();\n"
             "        }\n"
             "        for (job.enrichments.items) |enriched| _ = published.session.enrichment.finishLease(enriched.index);",
             "for (job.enrichments.items) |*enriched| {\n"
             "            if (enriched.hold) {\n"
             "                published.session.enrichment.hold(enriched.index);\n"
             "                published.review_search.held.?[enriched.index] = true;\n"
             "            }\n"
             "            published.session.enrichment.commitCacheUpdate();\n"
             "            _ = published.session.enrichment.stageAdmission(enriched.index, &enriched.result) catch |err| switch (err) {\n"
             "                error.AlreadyAdmitted, error.AlreadyTransferred, error.FileOutOfRange, error.Stale => unreachable,\n"
             "            };\n"
             "            // A re-highlight result still holds the replaced sides.\n"
             "            enriched.result.deinit();\n"
             "        }",
             "test-rehighlight", 6),
    Mutation("m33-readiness-keeps-press", PRESENTATION,
             "input != .code_highlight_completed and input != .grammar_library and !version_action",
             "input != .code_highlight_completed and !version_action",
             "test-rehighlight", 6),
    Mutation("m33-rehighlight-after-admission", PRESENTATION,
             "self.queueRehighlightAfterAdmission(published, enriched);\n",
             "",
             "test-rehighlight", 54),
    Mutation("m33-rehighlight-code-budget", CODE,
             "self.retained_bytes - (if (previous) |old| old.retainedBytes() else 0) + result.retainedBytes()",
             "self.retained_bytes + result.retainedBytes()",
             "test-rehighlight", 61),
    Mutation("m33-rehighlight-code-end-attempt", CODE,
             "self.state = if (self.result != null) .ready else .failed;",
             "self.state = .failed;",
             "test-rehighlight", 5),
    Mutation("m33-rehighlight-code-schedule-retry", PRESENTATION,
             "if (!self.code_retry_held) _ = published.code_highlighting.rehighlight(self.ready_grammars);\n        self.refreshCodeVisibility();",
             "self.refreshCodeVisibility();",
             "test-rehighlight", 5),
    Mutation("m33-rehighlight-code-retry-held", PRESENTATION,
             "if (completed.failure != null) {\n                self.code_retry_held = true;",
             "if (completed.failure != null) {\n                self.code_retry_held = false;",
             "test-rehighlight", 6),
    Mutation("m33-failure-message-below-own-submission", APP,
             "if (projection.submission == null) if (projection.grammar_failure_message) |message| return message;",
             "if (projection.grammar_failure_message) |message| return message;",
             "test-rehighlight", 6),
    Mutation("m33-mailbox-drain-every-event", APP,
             "if (mailbox) |box| try box.drain(state);",
             "if (mailbox) |box| if (event == .grammar_libraries) try box.drain(state);",
             "test-rehighlight", 5),
    Mutation("m33-mailbox-newest-wins", APP,
             "self.outcomes.set(grammar, outcome);",
             "if (self.outcomes.get(grammar) == null) self.outcomes.set(grammar, outcome);",
             "test-rehighlight", 5),
    Mutation("m33-ready-set-dispatch", APP,
             "if (ready.isSet(@intFromEnum(grammar))) try state.dispatch",
             "if (false and ready.isSet(@intFromEnum(grammar))) try state.dispatch",
             "test-rehighlight", 5),
    Mutation("m29-hidden-diffpane-scroll-bar", FRAME,
             ".diff_pane => if (projection.main_pane != .diff_pane) null else .{",
             ".diff_pane => .{",
             "test-comment-overview", 5),
    Mutation("m29-overview-scroll-bar-keeps-selection", PRESENTATION,
             ".comment_overview_entries => (self.published orelse return).overview.scroll = offset,",
             ".comment_overview_entries => (self.published orelse return).scrollOverviewRows(delta),",
             "test-comment-overview", 62),
    Mutation("m29-overview-scroll-survives-frame-build", PRESENTATION,
             "if (frame_mod.overviewRects(previous.geometry).entries.height != published.overviewViewport()) published.followOverviewSelection();",
             "published.followOverviewSelection();",
             "test-comment-overview", 5),
    Mutation("m33-failure-once", PRESENTATION,
             "if (self.shown_grammar_failures.get(grammar)) |shown| if (shown.eql(failure)) return;\n",
             "",
             "test-rehighlight", 6),
    Mutation("disclosure-toggle-pending-target", PRESENTATION,
             "const pending = published.currentPendingDisclosure();",
             "const pending: ?PendingDisclosure = null;",
             "test-disclosure-toggle", 58),
    Mutation("disclosure-toggle-pending-general-only", PRESENTATION,
             "if (kind == .general) published.notePendingDisclosure(job);",
             "published.notePendingDisclosure(job);",
             "test-disclosure-toggle", 53),
    Mutation("disclosure-toggle-pending-landed", PRESENTATION,
             "if (published.pending_disclosure) |pending| if (pending.request_id == job.request_id) published.dropPendingDisclosure();\n",
             "",
             "test-disclosure-toggle", 58),
    Mutation("disclosure-toggle-pending-discarded", PRESENTATION,
             "if (pending.request_id == command.build_buffer_disclosure.request_id) published.dropPendingDisclosure();",
             "_ = pending;",
             "test-disclosure-toggle", 4),
    Mutation("m33-failure-message-filter", PRESENTATION,
             "bbr.terminal_text.writeLine(raw.written(), &message.writer)",
             "message.writer.writeAll(raw.written())",
             "test-rehighlight", 6),
    Mutation("m33-failure-message-below-results", APP,
             "    if (projection.submission_result) |result| {",
             "    if (projection.grammar_failure_message) |message| return message;\n    if (projection.submission_result) |result| {",
             "test-rehighlight", 60),
    Mutation("m33-failure-message-below-shutdown", APP,
             "    if (projection.shutting_down) {",
             "    if (projection.grammar_failure_message) |message| return message;\n    if (projection.shutting_down) {",
             "test-rehighlight", 6),
    Mutation("m33-ready-set", LOADER,
             "ready.load(.acquire) != null) set.set(",
             "ready.load(.acquire) == null) set.set(",
             "test-grammar-library-loader", 156),
    Mutation("m24-stale-repository-list", PRESENTATION,
             "if (state.repositories.work != loaded.work_id) return input.deinit();",
             "if (false and state.repositories.work != loaded.work_id) return input.deinit();",
             "test-browser", 6),
    Mutation("m24-cache-account", SUMMARY_CACHE,
             "if (file.version != version or !std.mem.eql(u8, file.account, &account.hex)) return null;",
             "if (file.version != version or account.hex.len == 0) return null;",
             "test-browser", 6),
    Mutation("m24-detecting-quit-only", KEYMAP,
             ".detecting => action == .quit,",
             ".detecting => action == .quit or action == .open_browser,",
             "test-browser", 59),
    Mutation("credential-redirects-unhandled", TRANSPORT,
             ".redirect_behavior = .unhandled,",
             ".redirect_behavior = @enumFromInt(3),",
             "test-credential-transport", 4),
    Mutation("credential-cross-origin-drop", TRANSPORT,
             "if (!try client.sameOrigin(uri, origin)) credential.* = null;",
             "if (false and !try client.sameOrigin(uri, origin)) credential.* = null;",
             "test-credential-transport", 4),
    Mutation("credential-page-link-origin", REJECTION,
             "if (!onApiOrigin(next)) return noted(",
             "if (false and !onApiOrigin(next)) return noted(",
             "test-credential-transport", 4),
    Mutation("credential-origin-port", HTTP_SEAM,
             "        originPort(a) == originPort(b);",
             "        true;",
             "test-credential-transport", 4),
    Mutation("credential-extra-headers", TRANSPORT,
             ".extra_headers = headers,",
             ".extra_headers = extra[0 .. extra.len - 1],\n            .privileged_headers = headers[extra.len - 1 ..],",
             "test-credential-transport", 4),
    Mutation("credential-insecure-redirect", TRANSPORT,
             "if (std.ascii.eqlIgnoreCase(current.scheme, \"https\") and !std.ascii.eqlIgnoreCase(next.scheme, \"https\"))",
             "if (false and std.ascii.eqlIgnoreCase(current.scheme, \"https\") and !std.ascii.eqlIgnoreCase(next.scheme, \"https\"))",
             "test-credential-transport", 4),
    Mutation("credential-redirect-retires-connection", TRANSPORT,
             "request.connection.?.closing = true;\n                const location",
             "const location",
             "test-credential-transport", 4),
    Mutation("credential-proxy-route", TRANSPORT,
             "if (proxy != null and (https or carries_credential)) return error.InsecureProxy;",
             "if (false and proxy != null and (https or carries_credential)) return error.InsecureProxy;",
             "test-credential-transport", 4),
    Mutation("credential-proxy-https", TRANSPORT,
             "const proxy = if (https) self.inner.https_proxy else self.inner.http_proxy;",
             "const proxy = if (https) @as(?*http.Client.Proxy, null) else self.inner.http_proxy;",
             "test-credential-transport", 4),
    Mutation("credential-proxy-credential", TRANSPORT,
             "if (proxy != null and (https or carries_credential)) return error.InsecureProxy;",
             "if (proxy != null and (https or carries_credential and false)) return error.InsecureProxy;",
             "test-credential-transport", 4),
    Mutation("image-credential-image-path-only", TRANSPORT,
             "if (target.kind != .bitbucket_image) credential = null;",
             "if (false and target.kind != .bitbucket_image) credential = null;",
             "test-credential-transport", 4),
    Mutation("image-storage-after-image-path-only", IMAGE_RULES,
             ".storage => return .refused,",
             ".storage => return if (isStorage(host)) .{ .follow = .{ .uri = uri, .kind = .storage } } else .refused,",
             "test-credential-transport", 4),
    Mutation("image-external-off", IMAGE_RULES,
             "if (!allow_external or !isPublic(host)) return null;",
             "if (false and !allow_external or !isPublic(host)) return null;",
             "test-credential-transport", 4),
    Mutation("image-redirect-public-host", IMAGE_RULES,
             "if (!isPublic(host)) return .blocked;",
             "if (false and !isPublic(host)) return .blocked;",
             "test-credential-transport", 4),
    Mutation("image-plain-segment", IMAGE_RULES,
             "'/', '\\\\', ';', '%', 0...0x1f, 0x7f => return false,",
             "0...0x1f, 0x7f => return false,",
             "test-credential-transport", 4),
    Mutation("image-no-userinfo", IMAGE_RULES,
             "if (uri.user != null or uri.password != null) return null;",
             "if (false and uri.user != null or uri.password != null) return null;",
             "test-credential-transport", 4),
]
# The median time of each baseline on a fast CI runner. A shard runs the baseline of each step that it holds.
BASELINE_SECONDS = {
    "test-browser": 96,
    "test-builtin-grammars": 158,
    "test-comment-overview": 96,
    "test-credential-transport": 17,
    "test-disclosure-toggle": 61,
    "test-grammar-library-loader": 224,
    "test-grammar-library-pack": 14,
    "test-rehighlight": 63,
    "test-terminal-text": 68,
}

# A fixed version keeps the build independent of Git, which the scratch copy lacks.
VERSION = {"SOURCE_DATE_EPOCH": "0", "BBR_VERSION_COMMIT": "0" * 40, "BBR_VERSION_SEQUENCE": "0", "BBR_VERSION_DIRTY": "1"}
SKIP = {".git", ".zig-cache", "zig-out"}
# On CI m27-lazy-init takes up to 2.14 times the baseline of its step. Every other entry takes at
# most 1.2 times its baseline. The baselines run first, so each entry knows its baseline.
ENTRY_TIMEOUT = 600
ENTRY_FACTOR = 3
BASELINE_TIMEOUT = 900
TIMED_OUT = "timed out"


def scratch_copy(root, scratch, mutation):
    """Copies the top-level entry that holds the mutated file and links the rest."""
    shutil.rmtree(scratch, ignore_errors=True)
    scratch.mkdir(parents=True)
    copied = Path(mutation.file).parts[0] if mutation else None
    for entry in root.iterdir():
        if entry.name in SKIP:
            continue
        if entry.name == copied:
            shutil.copytree(entry, scratch / entry.name, symlinks=True)
        else:
            (scratch / entry.name).symlink_to(entry)
    if mutation:
        path = scratch / mutation.file
        path.write_text(path.read_text().replace(mutation.original, mutation.mutated))


class Builds:
    """Runs each build in its own process group, so a timeout or an interrupt also stops the
    build runner that `zig build` starts. A build that kept running would write into a slot
    that the next run of the tool deletes."""

    def __init__(self):
        self.live = set()
        self.stopping = False
        self.lock = threading.Lock()

    def run(self, argv, cwd, env, timeout):
        """The exit code, or None when stopped, or TIMED_OUT, and the output."""
        with self.lock:
            if self.stopping:
                return None, "stopped before the start"
            process = subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                       text=True, start_new_session=True)
            self.live.add(process)
        try:
            output, _ = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            kill_group(process)
            output, _ = process.communicate()
            return TIMED_OUT, output + f"\ntimed out after {timeout:.0f} s"
        finally:
            with self.lock:
                self.live.discard(process)
        return process.returncode, output

    def stop_all(self):
        with self.lock:
            self.stopping = True
            for process in self.live:
                kill_group(process)


def stop_on_sigterm():
    """The builds run in their own sessions, so an outer SIGTERM reaches only this process.
    SystemExit takes the interrupt path of `report`, which stops the builds before the slot locks go."""
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(128 + signum))


def kill_group(process):
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGKILL)


def run_step(builds, scratch, cache, step, timeout):
    env = {k: v for k, v in os.environ.items() if not k.startswith("BITBUCKET_")} | VERSION
    started = time.monotonic()
    code, output = builds.run(["zig", "build", step, "--cache-dir", str(cache)], scratch, env, timeout)
    return code, output, time.monotonic() - started


def time_limit(mutation, baselines):
    """`baselines` holds the seconds of each step whose baseline passed."""
    if mutation is None:
        return BASELINE_TIMEOUT
    return max(ENTRY_TIMEOUT, ENTRY_FACTOR * baselines.get(mutation.step, 0))


def verdict(mutation, code, output):
    # A hang is not a caught mutation. It hides whether the guard's test fails for the right
    # reason, and it means a test waits without a deadline.
    if code is TIMED_OUT:
        return "TIMEOUT"
    if code is None:
        return "BROKEN"
    if mutation is None:
        return "passes" if code == 0 else "BROKEN"
    if code == 0:
        return "SURVIVED"
    # A compile error is not a caught mutation, because no test ran.
    return "BROKEN" if "compilation error" in output else "caught"


def snippet_problems(root, mutations):
    """`zig build test` runs this through tests/check_guard_mutations_test.py, so a stale entry fails before CI."""
    for mutation in mutations:
        count = (root / mutation.file).read_text(encoding="utf-8").count(mutation.original)
        if count != 1:
            yield (f"{mutation.id}: the original snippet matches {count} times in {mutation.file}, not once. "
                   "Update the entry in tools/check_guard_mutations.py.")


def shard_seconds(mutations):
    """The build seconds of a shard on a fast CI runner: its entries and the baselines of their steps."""
    return sum(m.seconds for m in mutations) + sum(BASELINE_SECONDS[step] for step in {m.step for m in mutations})


def shard(mutations, index, count):
    """Gives each entry, the slowest first, to the shard with the fewest seconds after the entry.
    Each shard holds its entries the slowest first, so its builds end close together."""
    shards = [[] for _ in range(count)]
    for mutation in sorted(mutations, key=lambda m: -m.seconds):
        min(shards, key=lambda entries: shard_seconds(entries + [mutation])).append(mutation)
    return shards[index - 1]


def shard_argument(value):
    index, slash, count = value.partition("/")
    if not (slash and index.isdigit() and count.isdigit() and 1 <= int(index) <= int(count)):
        raise argparse.ArgumentTypeError(f"want I/N with 1 <= I <= N, not {value!r}")
    return int(index), int(count)


def main():
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Fail when a guard's tests still pass after the guard is removed.")
    chosen = parser.add_mutually_exclusive_group()
    chosen.add_argument("--only", metavar="ID", help="run one mutation and its baseline")
    chosen.add_argument("--shard", metavar="I/N", type=shard_argument,
                        help="run shard I of N and the baselines of its steps")
    parser.add_argument("--jobs", type=int, default=2, help="concurrent zig builds (default 2). Each build uses all cores.")
    parser.add_argument("--budget", type=float, metavar="SECONDS",
                        help="stop every build this long after the start, and report what did not end as TIMEOUT")
    arguments = parser.parse_args()
    selected = MUTATIONS
    if arguments.only:
        selected = [m for m in MUTATIONS if m.id == arguments.only]
        if not selected:
            sys.exit(f"no mutation with id {arguments.only}. Known ids: {', '.join(m.id for m in MUTATIONS)}")
    if arguments.shard:
        selected = shard(MUTATIONS, *arguments.shard)
    problems = list(snippet_problems(root, selected))
    if problems:
        sys.exit("\n".join(problems))

    # The baseline proves each step passes unmutated, so a failure under a mutation comes from the mutation.
    steps = sorted({m.step for m in selected}, key=lambda step: -BASELINE_SECONDS[step])
    runs = [(None, step) for step in steps] + [(m, m.step) for m in selected]
    cache = root / ".zig-cache"
    started = time.monotonic()
    stop_on_sigterm()
    with contextlib.ExitStack() as locks:
        slots = queue.Queue()
        for slot in claim_slots(cache / "guard-mutations", max(1, arguments.jobs), locks):
            slots.put(slot)
        report(runs, slots, root, cache, problems, arguments.budget)
    print(f"total {time.monotonic() - started:.1f}s")
    sys.exit(1 if problems else 0)


def claim_slots(directory, count, locks):
    """Locks `count` free slot paths. Another run of the tool holds its own slots."""
    directory.mkdir(parents=True, exist_ok=True)
    index = 0
    while count:
        lock = locks.enter_context(open(directory / f"{index}.lock", "w"))
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            index += 1
            continue
        yield directory / str(index)
        count -= 1
        index += 1


def report(runs, slots, root, cache, problems, budget=None):
    builds = Builds()
    baselines = {}
    deadline = time.monotonic() + (budget if budget is not None else float("inf"))

    def run(index):
        mutation, step = runs[index]
        limit = time_limit(mutation, baselines)
        scratch = slots.get()
        try:
            scratch_copy(root, scratch, mutation)
            timeout = min(limit, deadline - time.monotonic())
            if timeout <= 0:
                return TIMED_OUT, "the build did not start", 0.0, timeout, limit
            return *run_step(builds, scratch, cache, step, timeout), timeout, limit
        finally:
            slots.put(scratch)

    pool = ThreadPoolExecutor(max_workers=slots.qsize())
    try:
        # The entries wait for all baselines, because each entry's time limit follows its baseline.
        for phase in ([i for i, (m, _) in enumerate(runs) if m is None], [i for i, (m, _) in enumerate(runs) if m]):
            for index, (code, output, seconds, timeout, limit) in zip(phase, pool.map(run, phase)):
                mutation, step = runs[index]
                name = mutation.id if mutation else f"baseline {step}"
                result = verdict(mutation, code, output)
                print(f"{result:<9} {name} ({seconds:.1f}s)", flush=True)
                if result == "passes":
                    baselines[step] = seconds
                elif result == "SURVIVED":
                    print(f"  `zig build {step}` passes without the guard in {mutation.file}. Add a test that fails without it.")
                elif result == "BROKEN":
                    print(f"  `zig build {step}` does not reach the tests. Fix the entry or the tree:\n{output[-3000:]}")
                elif result == "TIMEOUT" and timeout < limit:
                    print(f"  `zig build {step}` did not end, because the run budget of {budget:g} s ran out:\n{output[-3000:]}")
                elif result == "TIMEOUT":
                    print(f"  `zig build {step}` did not end within {limit:.0f} s. A test waits without a deadline:\n{output[-3000:]}")
                if result in ("SURVIVED", "BROKEN", "TIMEOUT"):
                    problems.append(name)
    except BaseException:
        pool.shutdown(wait=False, cancel_futures=True)
        builds.stop_all()
        raise
    finally:
        pool.shutdown()


if __name__ == "__main__":
    main()
