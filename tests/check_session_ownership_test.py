from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import check_session_ownership as checker
from zig_fixture import fragment_sources

# The Review Search helper of src/tui/render.zig at commit 897d98b9. A failed init
# destroyed the Session, and then the errdefer destroyed it again.
OLD_HELPER = """fn testScrollSearchPresentation(store: *bbr.review.InMemoryStore, geometry: frame_mod.Geometry) !presentation.Presentation {
    const session = try testScrollSession(30, 2);
    errdefer session.destroy();
    session.threads = try bbr.review.buildThreads(session.arena.allocator(), comments);
    var state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store() }, .{
        .initial = .{ .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1), .session = session },
        .geometry = geometry,
    });
    errdefer state.deinit();
    try state.dispatch(.{ .action = .open_review_search });
    return state;
}
"""

FIXED_HELPER = """fn testScrollSearchPresentation(store: *bbr.review.InMemoryStore, geometry: frame_mod.Geometry) !presentation.Presentation {
    const session = blk: {
        const s = try testScrollSession(30, 2);
        errdefer s.destroy();
        s.threads = try bbr.review.buildThreads(s.arena.allocator(), comments);
        break :blk s;
    };
    var state = try presentation.Presentation.init(testing.allocator, .{ .reviews = store.store() }, .{
        .initial = .{ .key = try presentation.OwnedReviewIdentity.init("workspace", "repo", 1), .session = session },
        .geometry = geometry,
    });
    errdefer state.deinit();
    try state.dispatch(.{ .action = .open_review_search });
    return state;
}
"""


class SessionOwnershipCheckTest(unittest.TestCase):
    def check(self, text, path="src/tui/render.zig"):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / path
            source.parent.mkdir(parents=True)
            source.write_text(text)
            with fragment_sources(root):
                return list(checker.violations(root))

    def test_the_old_helper_is_rejected(self):
        found = self.check(OLD_HELPER)
        self.assertEqual(len(found), 1)
        self.assertIn("src/tui/render.zig:3: `errdefer session.destroy();` is still in scope at line 6", found[0])
        self.assertIn("break :blk s;", found[0])

    def test_the_scoped_block_is_allowed(self):
        self.assertEqual(self.check(FIXED_HELPER), [])

    def test_a_session_given_to_published_create_is_rejected(self):
        text = "\n".join((
            "fn build(allocator: Allocator) !*Published {",
            "    const session = try testSession(allocator);",
            "    errdefer session.destroy();",
            "    return Published.createInputs(",
            "        allocator,",
            "        session,",
            "    );",
            "}",
        ))
        found = self.check(text)
        self.assertEqual(len(found), 1)
        self.assertIn("still in scope at line 4", found[0])

    def test_published_create_inputs_may_own_its_session(self):
        text = "\n".join((
            "const Published = struct {",
            "    fn createInputs(allocator: Allocator, session: *Session) !*Published {",
            "        errdefer session.destroy();",
            "        const published = try allocator.create(Published);",
            "        published.session = session;",
            "        return published;",
            "    }",
            "};",
        ))
        self.assertEqual(self.check(text), [])

    def test_a_session_field_after_the_scope_ends_and_other_uses_are_allowed(self):
        text = "\n".join((
            "fn build() !Presentation {",
            "    if (ready) {",
            "        errdefer session.destroy();",
            "        try session.initializeEnrichment();",
            "    }",
            "    errdefer other.destroy();",
            "    const projection = .{ .session = session.header, .other = other };",
            "    return Presentation.init(allocator, .{}, .{ .initial = .{ .session = session } });",
            "}",
        ))
        self.assertEqual(self.check(text), [])

    def test_comments_and_strings_are_ignored(self):
        text = "\n".join((
            "fn build() void {",
            "    errdefer session.destroy();",
            "    // .initial = .{ .session = session }",
            '    log(".session = session");',
            "}",
        ))
        self.assertEqual(self.check(text), [])

    def test_the_checkout_passes(self):
        self.assertEqual(list(checker.violations(ROOT)), [])


if __name__ == "__main__":
    unittest.main()
