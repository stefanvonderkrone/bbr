from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import check_diagnostics as checker


class DiagnosticsCheckTest(unittest.TestCase):
    def test_cli_fail_then_try_stderr_is_rejected(self):
        text = "\n".join((
            "pub fn runSetVerdict(init: Init, bb: Client) !void {",
            "    const reported = bb.diagnostic.fail(.execute, .{ .zig = cause }, @src());",
            "    var buf: [512]u8 = undefined;",
            "    var stderr = std.Io.File.stderr().writerStreaming(init.io, &buf);",
            "    const writer = &stderr.interface;",
            '    try writer.writeAll("bbr api set-verdict: ReviewerVerdictChangeFailed");',
            "    try writer.flush();",
            "    return reported;",
            "}",
        ))
        for path in ("src/api/pullrequests.zig", "src/api/cli.zig", "src/main.zig", "src/completion.zig"):
            with self.subTest(path=path):
                found = self.check(path, text)
                self.assertEqual(len(found), 1)
                self.assertIn(f"{path}:2:", found[0])
                self.assertIn("bbr.cli_failure.fail", found[0])
        for owner in ("validateQuery", "failTranslated"):
            found = self.check("src/highlight/user_grammar.zig", text.replace("runSetVerdict", owner))
            self.assertEqual(len(found), 1)
            self.assertIn("bbr.cli_failure.fail", found[0])

    def test_cli_failure_helper_and_non_cli_fail_are_allowed(self):
        self.assertEqual(self.check("src/api/cli.zig", "return bbr.cli_failure.fail(io, diagnostic, .execute, cause, @src(), writeError, .{});"), [])
        self.assertEqual(self.check("src/persist/sqlite_store.zig", "return diagnostic.fail(.read, cause, @src());"), [])
        self.assertEqual(self.check("src/main.zig", 'test "failure" { _ = diagnostic.fail(.read, cause, @src()); }'), [])

    def check(self, path, text, baseline=None, record_baseline=None):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / path
            source.parent.mkdir(parents=True)
            source.write_text(text)
            for name, counts in ((checker.CATCH_BASELINE, baseline), (checker.RECORD_BASELINE, record_baseline)):
                if counts is not None:
                    (root / "tools").mkdir(exist_ok=True)
                    (root / name).write_text(counts)
            return list(checker.violations(root))

    def test_a_with_diagnostics_wrapper_is_rejected(self):
        # The pair that let writeTrustQuestion drop its Handle after a merge.
        text = "\n".join((
            "pub fn writeCandidateReport(a: A, w: *W) ![32]u8 {",
            "    return writeCandidateReportWithDiagnostics(a, w, .{});",
            "}",
            "pub fn writeCandidateReportWithDiagnostics(a: A, w: *W, diagnostic: Handle) ![32]u8 {",
            "    return report(a, w, diagnostic);",
            "}",
        ))
        found = self.check("src/highlight/grammar_cli.zig", text, "")
        self.assertEqual(len(found), 1)
        self.assertIn("required diagnostics.Handle", found[0])
        self.assertEqual(self.check("src/highlight/highlighter.zig", "pub fn withDiagnostics(self: H, d: Handle) H {}", ""), [])

    def test_a_new_catch_that_drops_its_cause_is_rejected(self):
        # The DurableSubmission.begin catch that e32ce2f had to fix.
        text = "const started = DurableSubmission.begin(a) catch {\n    self.action_error = .submission_start_failed;\n    return;\n};"
        found = self.check("src/tui/presentation.zig", text)
        self.assertEqual(len(found), 1)
        self.assertIn("reportFailure", found[0])
        self.assertEqual(self.check("src/tui/presentation.zig", text, "1 src/tui/presentation.zig\n"), [])

    def test_a_named_switch_without_else_is_not_a_drop(self):
        text = "\n".join((
            "x() catch |err| switch (err) { error.OutOfMemory => fallback };",
            "y() catch |err|",
            "    switch (err) {",
            "        error.OutOfMemory => fallback,",
            "    };",
        ))
        self.assertEqual(self.check("src/tui/config.zig", text), [])

    def test_a_discarded_capture_is_a_drop(self):
        found = self.check("src/tui/config.zig", "x() catch |err| { _ = err; return error.WriteFailed; };")
        self.assertEqual(len(found), 1)
        self.assertIn("no `else`", found[0])

    def test_a_discarded_else_payload_is_a_drop(self):
        text = "x() catch |err| switch (err) { else => |e| { _ = e; return error.WriteFailed; } };"
        self.assertEqual(len(self.check("src/example.zig", text)), 1)

    def test_a_named_prong_use_does_not_cover_an_else_drop(self):
        text = "x() catch |err| switch (err) { error.ReadFailed => return err, else => return error.WriteFailed };"
        self.assertEqual(len(self.check("src/example.zig", text)), 1)

    def test_an_else_prong_that_drops_the_cause_is_rejected(self):
        text = "\n".join((
            "    writeAtomically(allocator, io, config_path, next) catch |err| return switch (err) {",
            "        error.OutOfMemory => error.OutOfMemory,",
            "        else => error.WriteFailed,",
            "    };",
        ))
        found = self.check("src/tui/config.zig", text)
        self.assertEqual(len(found), 1)
        self.assertIn("no `else`", found[0])

    def test_a_handler_that_records_the_cause_before_an_else_is_not_a_drop(self):
        text = "\n".join((
            "self.queueCandidateSession(session, replacement.intent, replacement.key) catch |err| {",
            "    self.reportFailure(.session_load, .prepare, err, @src());",
            "    self.failReplacement(replacement, switch (err) {",
            "        error.OutOfMemory => .out_of_memory,",
            "        else => .pending_review_load_failed,",
            "    });",
            "};",
        ))
        self.assertEqual(self.check("src/tui/presentation.zig", text), [])

    def test_an_else_prong_that_keeps_the_cause_is_not_a_drop(self):
        for text in (
            "x() catch |err| switch (err) { else => |e| return e };",
            "x() catch |err| switch (err) { else => return err };",
            "x() catch |err| switch (err) { else => self.reportFailure(.x, .y, err, @src()) };",
        ):
            with self.subTest(text=text):
                self.assertEqual(self.check("src/tui/config.zig", text), [])

    def test_an_uncaptured_handler_on_the_next_line_is_a_drop(self):
        found = self.check("src/tui/config.zig", "x() catch\n    return error.X;")
        self.assertEqual(len(found), 1)
        self.assertIn("drop their cause", found[0])

    def test_a_captured_cause_and_test_blocks_are_allowed_and_a_removed_drop_lowers_the_baseline(self):
        text = "\n".join((
            "x() catch |err| self.reportFailure(.submission, .prepare, err, @src());",
            'test "ignored" {',
            "    x() catch {};",
            "}",
        ))
        self.assertEqual(self.check("src/tui/presentation.zig", text), [])
        found = self.check("src/tui/presentation.zig", text, "2 src/tui/presentation.zig\n")
        self.assertEqual(len(found), 1)
        self.assertIn("Lower the count", found[0])

    def test_a_record_before_returning_the_cause_or_another_error_is_rejected(self):
        # runMain records the config load failure, and main records it again.
        main_117 = "\n".join((
            "            var loaded = config.loadSnapshot(gpa, snapshot) catch |err| {",
            "                _ = diagnostic.forContext(.configuration, .{}).failure(.read, .{ .zig = err }, @src());",
            "                return err;",
            "            };",
        ))
        found = self.check("src/main.zig", main_117)
        self.assertEqual(len(found), 1)
        self.assertIn("diagnostic.fail", found[0])
        self.assertIn("error.Reported", found[0])
        self.assertEqual(self.check("src/main.zig", main_117, record_baseline="1 src/main.zig\n"), [])
        found = self.check("src/main.zig", main_117, record_baseline="2 src/main.zig\n")
        self.assertEqual(len(found), 1)
        self.assertIn(f"Lower the count in {checker.RECORD_BASELINE}", found[0])
        for text in (
            "dlopen(path) catch |err| {\n    _ = diagnostic_handle.failure(.open, .{ .zig = err }, @src());\n    return error.NativeLibraryLoadFailed;\n};",
            "x() catch |err| switch (err) {\n    error.ReadFailed => {\n        _ = diagnostic_handle.failure(.read, .{ .zig = reader.err.? }, @src());\n        return reader.err.?;\n    },\n    else => |other| return other,\n};",
            "x() catch |err| {\n    _ = diagnostic.failure(.read, .{ .zig = err }, @src());\n    return @as(anyerror!void, err);\n};",
            "x() catch |err| {\n    _ = diagnostic.failure(.read, .{ .zig = err }, @src());\n    return switch (err) {\n        error.MissingToken => error.MissingCredential,\n        else => err,\n    };\n};",
            "x() catch |err| {\n    _ = self.diagnostic.failure(.launch, .{ .zig = err }, evidence.source);\n    return on_fail;\n};",
        ):
            with self.subTest(text=text):
                self.assertEqual(len(self.check("src/highlight/user_grammar.zig", text)), 1)

    def test_an_errdefer_that_records_is_rejected(self):
        found = self.check("src/bitbucket/client.zig", "    errdefer |err| _ = diagnostic.failure(.decode, .{ .zig = err }, source);")
        self.assertEqual(len(found), 1)
        self.assertIn("diagnostic.fail", found[0])

    def test_old_highlight_built_in_helper_record_before_plain_return_is_rejected(self):
        text = "\n".join((
            "fn highlightBuiltIn(self: *H, diagnostic: Handle) !Result {",
            "    return highlightWithPackage() catch |err| {",
            "        recordHighlightFailure(diagnostic, err);",
            "        return err;",
            "    };",
            "}",
            "fn recordHighlightFailure(diagnostic: Handle, err: anyerror) void {",
            "    switch (err) {",
            "        error.FileTooLarge, error.InvalidUtf8 => {},",
            "        else => _ = diagnostic.failure(.execute, .{ .zig = err }, @src()),",
            "    }",
            "}",
        ))
        found = self.check("src/highlight/tree_sitter_highlighter.zig", text)
        self.assertEqual(len(found), 1)
        self.assertIn("diagnostic.fail", found[0])
        self.assertIn("boundary records it once", found[0])
        for returned in ("error.Reported", ".{ .spans = &.{} }"):
            with self.subTest(returned=returned):
                self.assertEqual(self.check("src/highlight/tree_sitter_highlighter.zig", text.replace("return err;", f"return {returned};")), [])
        self.assertEqual(self.check("src/highlight/tree_sitter_highlighter.zig", text.replace("        recordHighlightFailure(diagnostic, err);\n", "")), [])

    def test_same_file_recording_helpers_are_transitive_and_errdefer_is_rejected(self):
        helpers = "\n".join((
            "fn outer(diagnostic: Handle, err: anyerror) void { inner(diagnostic, err); }",
            "fn inner(diagnostic: Handle, err: anyerror) void { _ = diagnostic.failure(.execute, .{ .zig = err }, @src()); }",
        ))
        for handler in (
            "x() catch |err| { outer(diagnostic, err); return err; };",
            "errdefer |err| outer(diagnostic, err);",
        ):
            with self.subTest(handler=handler):
                self.assertEqual(len(self.check("src/example.zig", handler + "\n" + helpers)), 1)
        self.assertEqual(self.check("src/example.zig", "x() catch |err| { cleanup(err); return err; };\n" + helpers), [])
        self.assertEqual(self.check("src/example.zig", "x() catch |err| { outer(diagnostic, other); return err; };\n" + helpers), [])

    def test_a_return_through_fail_is_allowed(self):
        for text in (
            "var loaded = config.loadSnapshot(gpa, snapshot) catch |err|\n    return bbr.cli_failure.fail(io, diagnostic.forContext(.configuration, .{}), .read, .{ .zig = err }, @src(), writeError, .{});",
            "x() catch |err| {\n    _ = diagnostic.failure(.read, .{ .zig = err }, @src());\n    return error.Reported;\n};",
        ):
            with self.subTest(text=text):
                self.assertEqual(self.check("src/main.zig", text), [])

    def test_a_record_without_a_return_is_allowed(self):
        for text in (
            "x() catch |err| self.reportFailure(.submission, .prepare, err, @src());",
            "x() catch |err| {\n    _ = bb.diagnostic.failure(.read, .{ .zig = err }, @src());\n    continue;\n};",
            # exitFailure records and never returns, so the return comes before any record.
            "status() catch |err| {\n    if (err == error.StdoutClosed) return err;\n    exitFailure(diagnostic, err, @src());\n};",
            "x() catch |err| switch (err) {\n    error.ReadFailed => self.reportFailure(.grammar, .read, err, @src()),\n    else => |other| return other,\n};",
            "x() catch |err| {\n    _ = diagnostic.failure(.read, .{ .zig = err }, @src());\n    return .{ .fetch_failed = err };\n};",
            # The nested catch returns OutOfMemory for the await, not for the recorded launch error.
            "\n".join((
                "const pair = start() catch |launch_error| {",
                "    _ = req.diagnostic.failure(.launch, .{ .zig = launch_error }, @src());",
                "    const old = old_future.await(io) catch |err| switch (err) {",
                "        error.OutOfMemory => return error.OutOfMemory,",
                "    };",
                "    return .{ .old = old };",
                "};",
            )),
        ):
            with self.subTest(text=text):
                self.assertEqual(self.check("src/tui/file_enrichment.zig", text), [])

    def test_a_return_without_a_record_is_allowed(self):
        for text in (
            "x() catch |err| return err;",
            "x() catch |err| switch (err) { error.OutOfMemory => return error.OutOfMemory };",
            "x() catch |err| {\n    side.destroy();\n    return err;\n};",
        ):
            with self.subTest(text=text):
                self.assertEqual(self.check("src/tui/file_enrichment.zig", text), [])

    def test_a_record_before_a_negative_numeric_fallback_is_allowed(self):
        text = "x() catch |err| { diagnostic.record(err); return -1; };"
        self.assertEqual(self.check("src/example.zig", text), [])

    def test_an_early_error_return_before_a_record_is_allowed(self):
        text = "x() catch |err| { if (skip) return error.Other; diagnostic.record(err); return; };"
        self.assertEqual(self.check("src/example.zig", text), [])

    def test_an_early_switch_return_before_a_record_is_allowed(self):
        text = "x() catch |err| { switch (err) { error.Other => return err, else => {} } diagnostic.record(err); return; };"
        self.assertEqual(self.check("src/example.zig", text), [])

    def test_a_separate_switch_record_does_not_cover_an_unnamed_drop(self):
        text = "x() catch |err| { switch (err) { error.OutOfMemory => diagnostic.record(err), else => {} } return; };"
        self.assertEqual(len(self.check("src/example.zig", text)), 1)

    def test_an_early_error_return_does_not_hide_a_later_record_and_error_return(self):
        text = "x() catch |err| { if (skip) return error.Other; diagnostic.record(err); return err; };"
        self.assertEqual(len(self.check("src/example.zig", text)), 1)

    def test_old_highlighting_warning_bypasses_the_sink(self):
        found = self.check("src/tui/presentation.zig", 'std.log.warn("code Highlighting failed: {s}", .{@errorName(err)});')
        self.assertEqual(len(found), 1)
        self.assertIn("diagnostic Handle", found[0])

    def test_old_submission_log_is_rejected(self):
        found = self.check("src/http/std_client.zig", 'const path = "bbr-submit-response.log";')
        self.assertEqual(len(found), 1)
        self.assertIn("opt-in diagnostic Sink", found[0])

    def test_old_sqlite_conversion_and_ignored_result_are_rejected(self):
        for text in (
            "if (c.sqlite3_exec(self.db, sql, null, null, null) != c.SQLITE_OK) return error.Exec;",
            "defer _ = c.sqlite3_finalize(stmt);",
            "switch (c.sqlite3_step(stmt)) {}",
        ):
            with self.subTest(text=text):
                found = self.check("src/persist/sqlite_store.zig", text)
                self.assertEqual(len(found), 1)
                self.assertIn("SqliteStore.native", found[0])

    def test_an_unrelated_native_call_on_the_line_does_not_hide_an_unwrapped_result(self):
        found = self.check("src/persist/sqlite_store.zig", "_ = self.native(rc, .step, @src()); _ = c.sqlite3_finalize(stmt);")
        self.assertEqual(len(found), 1)
        self.assertIn("sqlite_store.zig:1:", found[0])

    def test_a_multiline_wrapper_and_another_receiver_are_accepted(self):
        text = "\n".join((
            "if (self.native(",
            "    c.sqlite3_step(stmt),",
            "    .step,",
            "    @src(),",
            ") != c.SQLITE_DONE) return error.Step;",
            "defer _ = store.native(c.sqlite3_finalize(stmt), .finalize, @src());",
        ))
        self.assertEqual(self.check("src/persist/sqlite_store.zig", text), [])

    def test_old_auth_error_exit_must_record_its_cause(self):
        found = self.check("src/main.zig", 'fn statusRun() void {\n std.debug.print("bbr: stored credential is unusable", .{});\n std.process.exit(1);\n}')
        self.assertEqual(len(found), 1)
        self.assertIn("exitFailure", found[0])
        self.assertEqual(self.check("src/main.zig", "fn exitFailure() noreturn {\n std.process.exit(1);\n}"), [])

    def test_captured_results_comments_and_quoted_calls_are_allowed(self):
        text = '\n'.join((
            'const help = "c.sqlite3_step(stmt) std.log.warn";',
            '// std.log.warn("ignored", .{});',
            'if (self.native(c.sqlite3_exec(self.db, sql, null, null, null), .exec, @src()) != c.SQLITE_OK) return error.Exec;',
            'test "native error injection" {',
            '    _ = c.sqlite3_exec(db, "bad SQL", null, null, null);',
            '}',
        ))
        self.assertEqual(self.check("src/persist/sqlite_store.zig", text), [])

    def client(self, text):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "src/bitbucket").mkdir(parents=True)
            (root / checker.CLIENT).write_text(text)
            return list(checker.violations(root))

    def test_a_client_error_return_without_a_note_is_rejected(self):
        # The account UUID check and the author check of client.zig before issue 09.
        for line in (
            "        if (parsed.value.uuid.len == 0) return error.MalformedResponse;",
            "        if (before.author_uuid.len != 0 and std.mem.eql(u8, before.author_uuid, authenticated_account_uuid)) return .{ .api_error = error.Forbidden };",
            "        const author = v.author orelse return error.MalformedResponse;",
        ):
            found = self.client(line)
            self.assertEqual(len(found), 1, line)
            self.assertIn("noted(diagnostic, error.X, phase, cause)", found[0])

    def test_every_client_error_return_without_a_note_is_rejected(self):
        # Returns of client.zig before the gap fix. None of these errors is an `ApiError` member.
        for line in (
            "        if (metadata.size != raw.len) return error.BlobSizeMismatch;",
            "            if (commit_links and res.status == 202) return error.PullRequestLinksIndexing;",
            "        error.OutOfMemory => return error.OutOfMemory,",
        ):
            found = self.client(line)
            self.assertEqual(len(found), 1, line)

    def test_a_multiline_client_error_result_without_a_note_is_rejected(self):
        found = self.client("return .{\n    .api_error = error.Forbidden,\n};")
        self.assertEqual(len(found), 1)
        self.assertIn("client.zig:2:", found[0])

    def test_each_client_error_in_a_conditional_return_needs_its_own_note(self):
        found = self.client("return if (c) noted(diagnostic, error.Forbidden, .validate, null) else error.MalformedResponse;")
        self.assertEqual(len(found), 1)
        self.assertIn("client.zig:1:", found[0])

    def test_a_multiline_noted_client_error_return_is_allowed(self):
        text = "return noted(\n    diagnostic,\n    error.Forbidden,\n    .validate,\n    null,\n);"
        self.assertEqual(self.client(text), [])

    def test_a_note_in_another_argument_does_not_cover_a_client_error(self):
        found = self.client("return other(noted(diagnostic, error.Forbidden, .validate, null), error.MalformedResponse);")
        self.assertEqual(len(found), 1)
        self.assertEqual(len(self.client("return noted(error.Forbidden, err, .validate, null);")), 1)

    def test_a_switch_return_checks_results_not_error_patterns(self):
        text = "return switch (err) {\n    error.Forbidden,\n    error.MalformedResponse,\n    => error.Forbidden,\n};"
        found = self.client(text)
        self.assertEqual(len(found), 1)
        self.assertIn("client.zig:4:", found[0])

    def test_a_return_in_a_switch_prong_ends_before_the_next_prong(self):
        text = "switch (err) {\n    error.Forbidden => return,\n    error.MalformedResponse => {},\n}"
        self.assertEqual(self.client(text), [])

    def test_a_noted_return_and_test_blocks_are_allowed(self):
        text = "\n".join((
            "        if (parsed.value.uuid.len == 0) return noted(self.diagnostic, error.MalformedResponse, .validate, null);",
            "        return .{ .api_error = noted(self.diagnostic, error.Forbidden, .validate, null) };",
            "    return noted(diagnostic, error.OutOfMemory, .decode, null);",
            "    return error.TestUnexpectedResult;",
            "    // return error.Forbidden;",
            'test "a rejection" {',
            "    return error.Forbidden;",
            "}",
        ))
        self.assertEqual(self.client(text), [])

    def test_the_checkout_passes(self):
        self.assertEqual(list(checker.violations(ROOT)), [])


def presentation(*methods):
    return "pub const Presentation = struct {\n" + "\n".join(methods) + "\n};\n"


RECORDING = "\n".join((
    "    fn reportFailure(self: *Presentation, operation: Operation, phase: Phase, err: anyerror, comptime source: SourceLocation) void {",
    "        self.reportEvidence(Failure.capture(operation, phase, .{}, .{ .zig = err }, source));",
    "    }",
    "    fn failAction(self: *Presentation, operation: Operation, phase: Phase, err: anyerror, comptime source: SourceLocation) void {",
    "        self.reportFailure(operation, phase, err, source);",
    "        self.showError(.out_of_memory);",
    "    }",
    "    fn failDroppedInput(self: *Presentation, err: anyerror, comptime source: SourceLocation) void {",
    "        self.failAction(.completion, .admission, err, source);",
    "    }",
))

MAINTENANCE = "\n".join((
    "    fn failMaintenance(self: *Presentation, step: Step, operation: Operation, err: anyerror, comptime source: SourceLocation) void {",
    "        self.reportFailure(operation, .prepare, err, source);",
    "        self.showMaintenanceError(step, .out_of_memory);",
    "    }",
    "    fn settleMaintenance(self: *Presentation, err: anyerror) void {",
    "        self.failMaintenance(.cache_staging, .buffer_build, err, @src());",
    "    }",
))

# acceptAcceptedDisclosure before 292ec149 showed the failed copy with no record.
ACCEPTED_DISCLOSURE = "\n".join((
    "    fn acceptAcceptedDisclosure(self: *Presentation, published: *Published, job: *DisclosureBuild) void {",
    "        var disclosures = job.disclosures.clone(self.allocator) catch |err| switch (err) {",
    "            error.OutOfMemory => {",
    "                disclosures.deinit(self.allocator);",
    "                if (job.kind == .clear_input or job.kind == .open_input) self.failPendingInput(published);",
    "                self.showError(.out_of_memory);",
    "                return;",
    "            },",
    "        };",
    "    }",
))

QUEUE = "\n".join((
    "    fn queueRefresh(self: *Presentation) void {",
    "        self.prepare();",
    "        self.commands.ensureUnusedCapacity(self.allocator, 1) catch |err| switch (err) {",
    "            error.OutOfMemory => self.showError(.out_of_memory),",
    "        };",
    "    }",
))


class OutOfMemoryMessageTest(unittest.TestCase):
    def check(self, text, runtime=""):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "src/tui/presentation.zig"
            source.parent.mkdir(parents=True)
            source.write_text(text)
            (root / "src/tui/presentation_runtime.zig").write_text(runtime)
            (root / "tools").mkdir()
            return list(checker.violations(root))

    def test_old_accepted_disclosure_without_a_record_is_rejected(self):
        found = self.check(presentation(RECORDING, ACCEPTED_DISCLOSURE))
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/presentation.zig:17: acceptAcceptedDisclosure shows out_of_memory without a record", found[0])
        for fix in ("failAction", "failDroppedInput", "failMaintenance", "reportFailure"):
            self.assertIn(fix, found[0])
        fixed = ACCEPTED_DISCLOSURE.replace("self.showError(.out_of_memory);", "self.failDroppedInput(err, @src());")
        self.assertEqual(self.check(presentation(RECORDING, fixed)), [])
        recorded = ACCEPTED_DISCLOSURE.replace(
            "self.showError(.out_of_memory);",
            "self.reportFailure(.completion, .admission, err, @src());\n                self.showError(.out_of_memory);",
        )
        self.assertEqual(self.check(presentation(RECORDING, recorded)), [])

    def test_a_record_before_the_message_in_its_block_or_prong_is_allowed(self):
        for handler in (
            "{ self.reportFailure(.completion, .admission, err, @src()); self.showError(.out_of_memory); }",
            "switch (err) { error.OutOfMemory => { self.reportFailure(.x, .y, err, @src()); self.showError(.out_of_memory); } }",
            "{ self.reportFailure(.x, .y, err, @src()); self.showError(switch (err) { error.TooLong => .too_long, error.OutOfMemory => .out_of_memory }); }",
            "{ switch (err) { error.OutOfMemory => self.reportFailure(.x, .y, err, @src()), error.TooLong => {} } self.showError(.out_of_memory); }",
            "{ switch (err) { error.OutOfMemory => { self.reportFailure(.x, .y, err, @src()); }, error.TooLong => {} } self.showError(.out_of_memory); }",
            "{ switch (err) { error.OutOfMemory, error.TooLong => { self.reportFailure(.x, .y, err, @src()); } } self.showError(.out_of_memory); }",
            "{ switch (err) { error.TooLong => {} error.OutOfMemory => { self.reportFailure(.x, .y, err, @src()); } } self.showError(.out_of_memory); }",
            "{ job.evidence = bbr.diagnostic.Failure.capture(.x, .y, .{}, .{ .zig = err }, @src()); job.failure = .out_of_memory; }",
            "switch (err) { .launch_failed => {}, .out_of_memory => {} }",
            "switch (err) { .launch_failed => {} .out_of_memory => {} }",
            "switch (err) {\n            .out_of_memory,\n            .launch_failed,\n            .too_long,\n            => {},\n        }",
            "switch (err) {\n            .launch_failed,\n            .out_of_memory,\n            .too_long,\n            => {},\n        }",
            "switch (err) {\n            .launch_failed,\n            .too_long,\n            .out_of_memory,\n            => {},\n        }",
            "switch (kind) { .out_of_memory, ActionError.too_long => {}, else => {} }",
            "switch (kind) { ActionError.out_of_memory, .launch_failed => {}, else => {} }",
            "switch (kind) { .launch_failed, .out_of_memory, tui.ActionError.too_long => {}, else => {} }",
            "switch (kind) { tui.ActionError.out_of_memory => {}, else => {} }",
            "switch (kind) { .launch_failed, bbr.tui.ActionError.out_of_memory => {}, else => {} }",
        ):
            with self.subTest(handler=handler):
                method = f"    fn queueRefresh(self: *Presentation) void {{\n        x() catch |err| {handler};\n    }}"
                self.assertEqual(self.check(presentation(RECORDING, MAINTENANCE, method)), [])

    def test_a_call_of_a_recording_helper_is_a_record(self):
        for handler in (
            "switch (err) { error.OutOfMemory => { self.failDroppedInput(err, @src()); self.showError(.out_of_memory); } }",
            "{ self.failMaintenance(.cache_staging, .buffer_build, err, @src()); self.showError(.out_of_memory); }",
            "{ self.settleMaintenance(err); self.showError(.out_of_memory); }",
            "{ self.failAction(.composer, .prepare, err, @src()); self.showError(.out_of_memory); }",
        ):
            with self.subTest(handler=handler):
                method = f"    fn queueRefresh(self: *Presentation) void {{\n        x() catch |err| {handler};\n    }}"
                self.assertEqual(self.check(presentation(RECORDING, MAINTENANCE, method)), [])

    def test_a_failure_or_record_call_is_a_record_and_a_helper_can_use_it(self):
        helpers = "\n".join((
            "    fn noteDrop(self: *Presentation, err: anyerror) void {",
            "        _ = self.diagnostic.failure(.read, .{ .zig = err }, @src());",
            "    }",
            "    fn keepDrop(self: *Presentation, err: anyerror) void {",
            "        self.sink.record(err);",
            "        if (self.closing) return;",
            "        self.prepare();",
            "    }",
        ))
        for handler in (
            "{ _ = self.diagnostic.failure(.read, .{ .zig = err }, @src()); self.showError(.out_of_memory); }",
            "{ _ = self.diagnostic.withLeaf(&slot).failure(.read, .{ .zig = err }, @src()); self.showError(.out_of_memory); }",
            "{ x.record(err); self.showError(.out_of_memory); }",
            "{ self.items[0].record(err); self.showError(.out_of_memory); }",
            "{ _ = self.diagnostic\n            .failure(.read, .{ .zig = err }, @src()); self.showError(.out_of_memory); }",
            "{ self.noteDrop(err); self.showError(.out_of_memory); }",
            "{ self.keepDrop(err); self.showError(.out_of_memory); }",
        ):
            with self.subTest(handler=handler):
                method = f"    fn queueRefresh(self: *Presentation) void {{\n        x() catch |err| {handler};\n    }}"
                self.assertEqual(self.check(presentation(RECORDING, helpers, method)), [])

    def test_a_helper_name_is_a_record_only_when_each_declaration_of_it_records(self):
        helper = "\n".join((
            "    fn noteDrop(self: *Presentation, err: anyerror) void {",
            "        self.reportFailure(.x, .y, err, @src());",
            "    }",
        ))
        other = "\n".join((
            "const Other = struct {",
            "    fn noteDrop(self: *Other, err: anyerror) void {",
            "        BODY",
            "    }",
            "    fn queueRefresh(self: *Other) void {",
            "        x() catch |err| { self.noteDrop(err); self.showError(.out_of_memory); };",
            "    }",
            "};",
        ))
        found = self.check(presentation(RECORDING, helper) + other.replace("BODY", "self.dropped += 1;"))
        self.assertEqual(len(found), 1)
        self.assertIn("queueRefresh shows out_of_memory", found[0])
        recorded = other.replace("BODY", "self.sink.record(err);")
        self.assertEqual(self.check(presentation(RECORDING, helper) + recorded), [])

    def test_a_helper_that_records_only_on_a_branch_is_not_a_record(self):
        for body in (
            "if (self.enabled) self.reportFailure(.x, .y, err, @src());",
            "if (self.enabled) { self.reportFailure(.x, .y, err, @src()); }",
            "switch (err) { error.OutOfMemory => self.reportFailure(.x, .y, err, @src()), else => {} }",
            "if (self.enabled) self.settleMaintenance(err);",
            "if (self.enabled) x.record(err);",
            "if (self.off) return;\n        self.reportFailure(.x, .y, err, @src());",
            "const sink = self.sink orelse return;\n        self.reportFailure(.x, .y, err, @src());",
            "for (self.items) |item| if (item.off) return;\n        self.reportFailure(.x, .y, err, @src());",
            "defer self.reportFailure(.x, .y, err, @src());",
        ):
            with self.subTest(body=body):
                helper = f"    fn maybeRecord(self: *Presentation, err: anyerror) void {{\n        {body}\n    }}"
                method = "    fn queueRefresh(self: *Presentation) void {\n        x() catch |err| { self.maybeRecord(err); self.showError(.out_of_memory); };\n    }"
                found = self.check(presentation(RECORDING, MAINTENANCE, helper, method))
                self.assertEqual(len(found), 1)
                self.assertIn("queueRefresh shows out_of_memory", found[0])

    def test_a_record_outside_the_block_or_prong_of_the_message_does_not_count(self):
        for body in (
            "x() catch |err| return self.reportFailure(.x, .y, err, @src());\n        self.showError(.out_of_memory);",
            "if (a) { self.reportFailure(.x, .y, err, @src()); }\n        self.showError(.out_of_memory);",
            "x() catch |err| switch (err) { error.TooLong => self.reportFailure(.x, .y, err, @src()), error.OutOfMemory => self.showError(.out_of_memory) };",
            "x() catch |err| { switch (err) { error.TooLong => self.reportFailure(.x, .y, err, @src()), error.OutOfMemory => {} } self.showError(.out_of_memory); };",
            "self.showError(.out_of_memory);\n        self.reportFailure(.x, .y, err, @src());",
            "if (on) self.reportFailure(.x, .y, err, @src()) else self.showError(.out_of_memory);",
            "if (on) x.record(err);\n        self.showError(.out_of_memory);",
            "if (on) _ = self.diagnostic.failure(.read, .{ .zig = err }, @src());\n        self.showError(.out_of_memory);",
            "if (bad) return Err.init(a, self.diagnostic.failure(.read, .{ .zig = err }, @src()));\n        self.showError(.out_of_memory);",
            "if (on) {} else x.record(err);\n        self.showError(.out_of_memory);",
            "if (on) {} else reportFailure(.x, .y, err, @src());\n        self.showError(.out_of_memory);",
            "const s = y orelse x.record(err);\n        self.showError(.out_of_memory);",
            "const s = ok and x.record(err);\n        self.showError(.out_of_memory);",
            "while (on) x.record(err);\n        self.showError(.out_of_memory);",
            "x() catch |err| { defer self.reportFailure(.x, .y, err, @src()); self.showError(.out_of_memory); };",
            "x() catch |err| { switch (err) { error.OutOfMemory => if (on) self.reportFailure(.x, .y, err, @src()), error.TooLong => {} } self.showError(.out_of_memory); };",
            "x() catch |err| switch (err) { error.OutOfMemory => self.reportFailure(.x, .y, err, @src()), error.TooLong => self.showError(.out_of_memory) };",
            "x() catch |err| { const failure = Failure.capture(.x, .y, .{}, .{ .zig = err }, @src()); self.showError(.out_of_memory); };",
            "self.saveComposer(published);\n        x() catch |err| { self.showError(ActionError.out_of_memory); };",
            "x() catch |err| { switch (err) { error.OutOfMemory => {} error.TooLong => { self.reportFailure(.x, .y, err, @src()); } } self.showError(.out_of_memory); };",
            "self.showError(switch (kind) { .copy => .out_of_memory, .move => .too_long });",
            "self.showError(switch (kind) { .copy => .out_of_memory, Kind.move => .too_long });",
            "self.showError(switch (kind) { .copy => tui.ActionError.out_of_memory, .move => .too_long });",
            "self.fatal_error = FatalError.out_of_memory;",
            "self.replacement_error = ReplacementError.out_of_memory;",
        ):
            with self.subTest(body=body):
                save = "    fn saveComposer(self: *Presentation, published: *Published) void {\n        self.reportFailure(.x, .y, error.Canceled, @src());\n    }"
                found = self.check(presentation(RECORDING, save, f"    fn queueRefresh(self: *Presentation) void {{\n        {body}\n    }}"))
                self.assertEqual(len(found), 1)
                self.assertIn("queueRefresh shows out_of_memory", found[0])

    def test_every_bare_site_is_rejected(self):
        found = self.check(presentation(RECORDING, QUEUE))
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/presentation.zig:15: queueRefresh shows out_of_memory without a record.", found[0])

    def test_a_fixed_site_does_not_hide_a_new_site_in_its_function(self):
        swapped = "\n".join((
            "    fn queueRefresh(self: *Presentation) void {",
            "        if (!self.prepare()) self.showError(.out_of_memory);",
            "        self.commands.ensureUnusedCapacity(self.allocator, 1) catch |err| switch (err) {",
            "            error.OutOfMemory => self.failDroppedInput(err, @src()),",
            "        };",
            "    }",
        ))
        found = self.check(presentation(RECORDING, swapped))
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/presentation.zig:13: queueRefresh shows out_of_memory without a record.", found[0])

    def test_the_worker_marker_exempts_the_sites_of_its_own_call(self):
        handler = "\n".join((
            "    fn acceptLoadedSession(self: *Presentation, completed: SessionLoaded, replacement: Replacement, err: anyerror) void {",
            "        const recorded = completed.worker_record orelse return;",
            "        switch (err) {",
            "            error.OutOfMemory => self.showWorkerFailure(recorded, .{ .replacement = .{ .replacement = replacement, .err = .out_of_memory } }),",
            "            else => self.showWorkerFailure(recorded, .{",
            "                .action = .out_of_memory,",
            "            }),",
            "        }",
            "    }",
        ))
        self.assertEqual(self.check(presentation(RECORDING, handler)), [])

    def test_the_worker_marker_declaration_is_not_a_call(self):
        method = "\n".join((
            "    fn showWorkerFailure(self: *Presentation, recorded: RecordedFailure, failure: WorkerFailure) void {",
            "        switch (failure) {",
            "            .action => |err| self.showError(err),",
            "        }",
            "    }",
        ))
        self.assertEqual(self.check(presentation(RECORDING, method)), [])

    def test_the_worker_marker_without_a_bound_token_exempts_nothing(self):
        for binding, token in (
            ("", "undefined"),
            ("", "completed.worker_record orelse undefined"),
            ("", "@as(RecordedFailure, undefined)"),
            ("const token = completed.worker_record orelse undefined;", "token"),
            ("const token = undefined;", "token"),
            ("var token = completed.worker_record.?;", "token"),
            ("if (completed.worker_record) |token| {\n            _ = token;\n        }\n        const token = undefined;", "token"),
            ("const token = completed.worker_record orelse {\n            self.log();\n        };", "token"),
            ("{\n            const token = completed.worker_record orelse return;\n            _ = token;\n        }\n        const token = undefined;", "token"),
        ):
            with self.subTest(binding=binding, token=token):
                method = (
                    "    fn acceptFileEnrichment(self: *Presentation, completed: FileEnrichmentCompleted) void {\n"
                    f"        {binding}\n"
                    f"        self.showWorkerFailure({token}, .{{ .action = .out_of_memory }});\n"
                    "    }"
                )
                found = [message for message in self.check(presentation(RECORDING, method)) if "shows out_of_memory" in message]
                self.assertEqual(len(found), 1)
                line = 13 + binding.count("\n") + 1
                self.assertIn(f"src/tui/presentation.zig:{line}: acceptFileEnrichment shows out_of_memory without a record.", found[0])

    def test_the_worker_marker_with_a_bound_token_is_a_record(self):
        for binding in (
            "if (completed.worker_record) |token| self.showWorkerFailure(token, .{ .action = .out_of_memory });",
            "const token = completed.worker_record orelse return;\n        self.showWorkerFailure(token, .{ .action = .out_of_memory });",
            "const token = completed.worker_record orelse {\n            self.reportFailure(.x, .y, error.OutOfMemory, @src());\n            return;\n        };\n        self.showWorkerFailure(token, .{ .action = .out_of_memory });",
            "if (completed.worker_record) |token| {\n            self.showWorkerFailure(token, .{ .action = .out_of_memory });\n        }",
            "for (completions) |completed| {\n            const token = completed.worker_record orelse continue;\n            self.showWorkerFailure(token, .{ .action = .out_of_memory });\n        }",
            "while (next()) |completed| {\n            const token = completed.worker_record orelse break;\n            self.showWorkerFailure(token, .{ .action = .out_of_memory });\n        }",
            "const token = completed.worker_record orelse return;\n        if (open) {\n            self.showWorkerFailure(token, .{ .action = .out_of_memory });\n        }",
            "if (completed.worker_record) |token| switch (kind) {\n            .a => {\n                self.log();\n                self.showWorkerFailure(token, .{ .action = .out_of_memory });\n            },\n        };",
        ):
            with self.subTest(binding=binding):
                method = f"    fn acceptFileEnrichment(self: *Presentation, completed: FileEnrichmentCompleted) void {{\n        {binding}\n    }}"
                self.assertEqual(self.check(presentation(RECORDING, method)), [])

    def test_the_worker_marker_covers_only_its_own_call(self):
        handler = "\n".join((
            "    fn acceptFileEnrichment(self: *Presentation, completed: FileEnrichmentCompleted) void {",
            "        const recorded = completed.worker_record orelse return;",
            "        self.showWorkerFailure(recorded, .{ .action = .out_of_memory });",
            "        self.showError(.out_of_memory);",
            "    }",
        ))
        found = self.check(presentation(RECORDING, handler))
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/presentation.zig:15: acceptFileEnrichment shows out_of_memory without a record.", found[0])


    def test_each_call_of_a_wrapper_is_a_site_and_its_body_is_not(self):
        wrappers = "\n".join((
            "    fn reviewSearchAllocationFailed(self: *Presentation) void {",
            "        self.showError(.out_of_memory);",
            "    }",
            "    fn openReviewSearchOccurrence(self: *Presentation) void {",
            "        x() catch |err| switch (err) {",
            "            error.OutOfMemory => return self.reviewSearchAllocationFailed(),",
            "        };",
            "        self.showError(normalizeActionError(err));",
            "        self.withErrorOrigin(.review_search, reviewSearchAllocationFailed, .{self});",
            "    }",
            "};",
            "fn normalizeActionError(err: BufferTransactionError) ActionError {",
            "    return switch (err) {",
            "        error.OutOfMemory => .out_of_memory,",
            "    };",
            "}",
            "const Rest = struct {",
        ))
        found = self.check(presentation(RECORDING, wrappers))
        self.assertEqual(len(found), 3)
        for message, line in zip(found, (17, 19, 20)):
            self.assertIn(f"src/tui/presentation.zig:{line}: openReviewSearchOccurrence shows out_of_memory without a record.", message)

    def test_a_struct_return_type_is_not_the_body(self):
        method = "\n".join((
            "    fn progress(self: *Presentation) struct { done: usize, total: usize } {",
            "        x() catch |err| self.showError(.out_of_memory);",
            "        return .{ .done = 0, .total = 0 };",
            "    }",
        ))
        found = self.check(presentation(RECORDING, method))
        self.assertEqual(len(found), 1)
        self.assertIn("progress shows out_of_memory", found[0])

    def test_test_code_is_not_a_site(self):
        text = presentation(RECORDING) + "\n".join((
            "fn expectDroppedInputRecord(presentation: *Presentation) !void {",
            "    try testing.expectEqual(@as(?ActionError, .out_of_memory), presentation.projection().action_error);",
            "}",
            'test "status" {',
            "    presentation.showError(.out_of_memory);",
            "}",
        ))
        self.assertEqual(self.check(text), [])


class ForgedRecordedFailureTest(unittest.TestCase):
    TYPE = "\n".join((
        "pub const RecordedFailure = struct {",
        "    seal: Seal,",
        "    const Seal = struct {};",
        "};",
        "pub const SessionLoaded = struct {",
        "    worker_record: ?RecordedFailure = null,",
        "    scratch: [4]u8 = undefined,",
        "};",
    ))
    SEAL = "\n".join((
        "pub fn recordFailures(handle: Handle, input_value: OwnedInput) OwnedInput {",
        "    var input = input_value;",
        "    if (input.session_loaded.evidence) |failure| {",
        "        record(handle, failure);",
        "        input.session_loaded.worker_record = sealRecordedFailure();",
        "    }",
        "    return input;",
        "}",
        "fn sealRecordedFailure() presentation.RecordedFailure {",
        "    return .{ .seal = .{} };",
        "}",
    ))

    def check(self, text, runtime="", other=None, seal=None):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "src/tui/presentation.zig"
            source.parent.mkdir(parents=True)
            source.write_text(self.TYPE + "\n" + text)
            (root / "src/tui/presentation_runtime.zig").write_text((self.SEAL if seal is None else seal) + "\n" + runtime)
            if other is not None:
                (root / "src/tui/app.zig").write_text(other)
            (root / "tools").mkdir()
            return [found for found in checker.violations(root) if "RecordedFailure" in found or "recordFailures" in found]

    def test_the_type_fields_parameters_and_the_sealer_are_allowed(self):
        text = "\n".join((
            "fn showWorkerFailure(self: *Presentation, recorded: RecordedFailure, failure: WorkerFailure) void {",
            "    std.debug.assert(recorded.seal == .sealed);",
            "}",
            "fn show(self: *Presentation, loaded: SessionLoaded) void {",
            "    if (loaded.worker_record) |token| self.showWorkerFailure(token, .{ .action = .out_of_memory });",
            "    var scratch: u8 = undefined;",
            "    _ = &scratch;",
            "}",
            "const Holder = struct {",
            "    worker_record: ?presentation.RecordedFailure = null,",
            "};",
            "fn mark(state: *State) void {",
            "    state.recorded = true;",
            "}",
            "fn clear(loaded: *SessionLoaded) void {",
            "    loaded.worker_record = null;",
            "    if (loaded.worker_record == null) return;",
            "}",
        ))
        self.assertEqual(self.check(text), [])

    def test_each_forged_token_is_rejected_also_in_a_test(self):
        for forged in (
            "const token: RecordedFailure = .{ .seal = .{} };",
            "const token = RecordedFailure{ .seal = .{} };",
            "var token: RecordedFailure = undefined;",
            "var token: RecordedFailure =\n    undefined;",
            "const token = std.mem.zeroes(RecordedFailure);",
            "const token = std.mem.zeroInit(RecordedFailure, .{});",
            "const token: RecordedFailure = @bitCast(@as(u0, 0));",
            "const token: *const RecordedFailure = @ptrCast(&byte);",
            "const token = @as(RecordedFailure, undefined);",
            "const token = std.mem.bytesToValue(RecordedFailure, &bytes);",
            "var token: RecordedFailure = blk: {\n    break :blk undefined;\n};",
            "const Token = presentation.RecordedFailure;",
            "fn forge() RecordedFailure {\n    return undefined;\n}",
            "const Holder = struct {\n    token: RecordedFailure = undefined,\n};",
            'test "forge" {\n    const token: RecordedFailure = undefined;\n    _ = token;\n}',
            "const loaded: SessionLoaded = .{ .worker_record = undefined };",
            "fn copy(loaded: *SessionLoaded, other: SessionLoaded) void {\n    loaded.worker_record = other.worker_record;\n}",
            "const token = presentation_runtime.sealRecordedFailure();",
            "fn viaHelper(self: *Presentation, token: RecordedFailure) void {\n    self.showWorkerFailure(token, .{ .action = .out_of_memory });\n}",
            "const Holder = struct {\n    token: ?RecordedFailure = null,\n};",
            "fn forge(loaded: *SessionLoaded) void {\n    loaded.worker_record = sealRecordedFailure();\n}",
        ):
            with self.subTest(forged=forged):
                found = self.check(forged)
                forged_found = [message for message in found if "do not make a RecordedFailure here." in message]
                self.assertTrue(forged_found, found)
                self.assertIn("sealRecordedFailure", forged_found[0])

    def test_a_forged_token_in_another_file_is_rejected(self):
        found = self.check("", other="const token: presentation.RecordedFailure = .{ .seal = .{} };")
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/app.zig:1: do not make a RecordedFailure here.", found[0])

    def test_a_second_seal_in_the_worker_boundary_is_rejected(self):
        for runtime in (
            "fn sealAgain() presentation.RecordedFailure {\n    return .{ .seal = .{} };\n}",
            'test "seal" {\n    const token: presentation.RecordedFailure = .{ .seal = .{} };\n    _ = token;\n}',
            "pub fn sealRecordedFailure() presentation.RecordedFailure {\n    return .{ .seal = .sealed };\n}",
            "pub fn deliver(sink: Sink, input_value: OwnedInput) void {\n    var input = input_value;\n    input.session_loaded.worker_record = sealRecordedFailure();\n    sink.post(input);\n}",
        ):
            with self.subTest(runtime=runtime):
                found = self.check("", runtime=runtime)
                self.assertTrue(found)
                self.assertTrue(all("src/tui/presentation_runtime.zig" in message for message in found), found)

    def test_a_seal_that_a_record_does_not_cover_is_rejected(self):
        branch = "\n".join((
            "pub fn recordFailures(handle: Handle, input_value: OwnedInput) OwnedInput {",
            "    var input = input_value;",
            "    if (input.session_loaded.evidence) |failure| record(handle, failure);",
            "    input.session_loaded.worker_record = sealRecordedFailure();",
            "    return input;",
            "}",
            "fn sealRecordedFailure() presentation.RecordedFailure {",
            "    return .{ .seal = .sealed };",
            "}",
        ))
        found = self.check("", seal=branch)
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/presentation_runtime.zig:4: do not make a RecordedFailure here.", found[0])
        covered = branch.replace(
            "    if (input.session_loaded.evidence) |failure| record(handle, failure);\n    input.session_loaded.worker_record = sealRecordedFailure();",
            "    if (input.session_loaded.evidence) |failure| {\n        record(handle, failure);\n        input.session_loaded.worker_record = sealRecordedFailure();\n    }",
        )
        self.assertEqual(self.check("", seal=covered), [])

    def test_a_discarded_record_is_rejected_unless_it_carries_no_token(self):
        allowed = "fn edit(handle: Handle, completed: Completed) void {\n    _ = recordFailures(handle, .{ .external_edit_completed = completed });\n}"
        self.assertEqual(self.check("", other=allowed), [])
        discarded = "fn post(sink: Sink, input: OwnedInput) void {\n    _ = presentation_runtime.recordFailures(sink.diagnostic, input);\n    sink.post(input);\n}"
        found = self.check("", other=discarded)
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/app.zig:2: do not discard the result of recordFailures.", found[0])
        in_test = 'test "records" {\n    _ = recordFailures(handle, input);\n}'
        self.assertEqual(self.check("", other=in_test), [])


if __name__ == "__main__":
    unittest.main()
