"""Failing fixtures for the TUI boundary checks."""

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import check_tui_boundaries as checker


class TuiBoundariesTest(unittest.TestCase):
    def check(self, text, frame=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/tui").mkdir(parents=True)
            (root / checker.PRESENTATION).write_text(text, encoding="utf-8")
            (root / "src/tui/frame.zig").write_text(frame, encoding="utf-8")
            # Each fixture isolates a rule instead of copying every live caller.
            with patch.dict(checker.PROJECTIONS, {}, clear=True), patch.dict(checker.HOLDS, {}, clear=True):
                return list(checker.violations(root))

    def test_presentation_direct_imports(self):
        for module in ("vaxis", "theme.zig", "../theme.zig"):
            found = self.check(f'const paint = @import("{module}");')
            self.assertEqual(len(found), 1, found)
            self.assertIn("Pass ThemeId", found[0])
        self.assertEqual(self.check('// @import("vaxis")\nconst keys = @import("keymap.zig");'), [])

    def test_new_and_split_projection_calls_fail(self):
        found = self.check("fn frequent() void {\n projection\n .projectRanges(batch);\n}")
        self.assertEqual(len(found), 1, found)
        self.assertIn("frequent", found[0])
        self.assertIn("frequent path must not add a full projection", found[0])
        self.assertIn("with its reason", found[0])
        self.assertEqual(len(self.check("fn frequent() void { projectRanges(batch); }")), 1)
        self.assertEqual(self.check("fn projectRanges(batch: Batch) void {}"), [])

    def test_error_set_return_type_does_not_hide_allocation(self):
        found = self.check("fn maybeQueueReviewSourceScan() error{OutOfMemory}!void { list.alloc(u8, 1); }")
        self.assertEqual(len(found), 1, found)
        self.assertIn("Do not allocate or stage a cache build here", found[0])

    def test_split_direct_import_keeps_original_line_number(self):
        found = self.check('const x = 1;\nconst paint = @import(\n"vaxis"\n);')
        self.assertEqual(len(found), 1, found)
        self.assertIn("presentation.zig:2:", found[0])

    def test_multiline_test_ends_before_next_production_call(self):
        text = 'test\n"fixture"\n{\np.projectRanges();\n}\n'
        self.assertEqual(self.check(text), [])
        found = self.check(text + "fn frequent() void { p.projectRanges(); }")
        self.assertEqual(len(found), 1, found)
        self.assertIn("presentation.zig:6:", found[0])

    def test_new_hold_call_fails(self):
        found = self.check("fn surface() void { session.enrichment\n .hold(index); }")
        self.assertEqual(len(found), 1, found)
        self.assertIn("needsScanHold", found[0])
        self.assertIn("Preview hold", found[0])

    def test_allowlists_reject_duplicate_and_stale_entries(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/tui").mkdir(parents=True)
            path = root / checker.PRESENTATION
            with patch.dict(checker.PROJECTIONS, {(checker.PRESENTATION, "build"): "one build"}, clear=True), patch.dict(checker.HOLDS, {}, clear=True):
                path.write_text("fn build() void { p.projectRanges(); }", encoding="utf-8")
                self.assertEqual(list(checker.violations(root)), [])
                path.write_text("fn build() void { p.projectRanges(); p.projectRanges(); }", encoding="utf-8")
                self.assertEqual(len(list(checker.violations(root))), 1)
                path.write_text("fn build() void {}", encoding="utf-8")
                self.assertIn("stale PROJECTIONS entry", next(checker.violations(root)))

    def test_only_line_owner_of_constructs_a_hunk_line(self):
        frame = "pub const LineOwner = union(enum) {\nfn of() LineOwner { return .{ .hunk_line = line }; }\n};\n"
        self.assertEqual(self.check("", frame), [])
        found = self.check("", frame + "fn of() void { _ = .{ .hunk_line = line }; }")
        self.assertEqual(len(found), 1, found)
        self.assertIn("Call LineOwner.of(file, line)", found[0])

    def test_source_scan_start_rejects_allocation_and_staging(self):
        for operation in ("other_allocator.alloc(u8, 1)", "std.heap.page_allocator.create(X)",
                          "self.stageCacheBuild()", "self.queueCacheBuild()", "list.append(allocator, x)",
                          "ScanReviewSource.alloc(u8, 1)"):
            for text in (
                f"fn maybeQueueReviewSourceScan() void {{ _ = {operation}; }}",
                f"pub const ScanReviewSource = struct {{ fn create() ScanReviewSource {{ _ = {operation}; }} }};",
            ):
                found = self.check(text)
                self.assertTrue(found, text)
                self.assertIn("Do not allocate or stage a cache build here", found[0])
        self.assertEqual(self.check("fn maybeQueueReviewSourceScan() void { _ = ScanReviewSource.create(p, i); }"), [])

    def test_comments_strings_and_test_blocks_do_not_match(self):
        self.assertEqual(self.check(
            '// p.projectRanges(); .hunk_line = line\n'
            'const s = "session.enrichment.hold(0)";\n'
            'test "fixture" { p.projectRanges(); session.enrichment.hold(0); _ = .{ .hunk_line = line }; }\n'
        ), [])


if __name__ == "__main__":
    unittest.main()
