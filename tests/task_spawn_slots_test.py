from pathlib import Path
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

SPAWN = """const std = @import("std");
const diagnostics = @import("diagnostics");
const Handle = diagnostics.Handle;
const Leaf = diagnostics.Leaf;

{declarations}

fn task(argument: Argument, own: *?Leaf) void {{
    _ = argument;
    _ = own;
}}

test "spawn" {{
    var handle: Handle = .{{}};
    var slot: ?Leaf = null;
    _ = &handle;
{spawn}
}}
"""

# One spawn per task wrapper. Each wrapper must run the compile check of the task arguments.
WRAPPERS = {
    "concurrent": """    var future = try diagnostics.concurrent(std.testing.io, task, .{ {argument}, &slot });
    future.await(std.testing.io);""",
    "selectConcurrent": """    const Done = union(enum) { done: void, other: u8 };
    var buffer: [1]Done = undefined;
    var select = std.Io.Select(Done).init(std.testing.io, &buffer);
    try diagnostics.selectConcurrent(&select, .done, task, .{ {argument}, &slot });
    _ = try select.await();""",
    "groupConcurrent": """    var group: std.Io.Group = .init;
    try diagnostics.groupConcurrent(&group, std.testing.io, task, .{ {argument}, &slot });
    try group.await(std.testing.io);""",
}

FIX = "Pass the Handle by value, and give the task its own slot as *?Leaf."


def compile_spawn(declarations, argument, wrapper="concurrent"):
    with tempfile.TemporaryDirectory() as temporary:
        file = Path(temporary) / "spawn.zig"
        spawn = WRAPPERS[wrapper].replace("{argument}", argument)
        file.write_text(SPAWN.format(declarations=declarations, spawn=spawn))
        return subprocess.run(
            [
                os.environ.get("ZIG", "zig"), "test", "-fno-emit-bin",
                "--dep", "diagnostics", f"-Mroot={file}",
                f"-Mdiagnostics={ROOT / 'src/diagnostics.zig'}",
            ],
            capture_output=True, text=True, timeout=300, cwd=ROOT,
        )


class TaskSpawnSlotsTest(unittest.TestCase):
    def assert_rejected(self, declarations, argument, holder, wrapper="concurrent"):
        result = compile_spawn(declarations, argument, wrapper)
        self.assertNotEqual(result.returncode, 0, "the bad spawn compiled")
        self.assertIn("which the slot strip cannot reach", result.stderr)
        self.assertIn(holder, result.stderr)
        self.assertIn(FIX, result.stderr)

    def test_a_handle_by_value_and_a_slot_pointer_compile(self):
        result = compile_spawn("const Argument = Handle;", "handle")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_each_wrapper_compiles_a_handle_by_value(self):
        for wrapper in ("selectConcurrent", "groupConcurrent"):
            with self.subTest(wrapper=wrapper):
                result = compile_spawn("const Argument = Handle;", "handle", wrapper)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_each_wrapper_rejects_a_pointer_to_a_handle(self):
        for wrapper in ("selectConcurrent", "groupConcurrent"):
            with self.subTest(wrapper=wrapper):
                self.assert_rejected("const Argument = *Handle;", "&handle", "*diagnostics.Handle", wrapper)

    def test_a_pointer_to_a_handle_is_rejected(self):
        self.assert_rejected("const Argument = *Handle;", "&handle", "*diagnostics.Handle")

    def test_a_pointer_in_a_struct_field_is_rejected(self):
        self.assert_rejected("const Argument = struct { handle: *Handle };", ".{ .handle = &handle }", "*diagnostics.Handle")

    def test_a_slice_of_handles_is_rejected(self):
        self.assert_rejected("const Argument = []const Handle;", "(&handle)[0..1]", "[]const diagnostics.Handle")

    def test_a_handle_in_an_error_union_payload_is_rejected(self):
        self.assert_rejected("const Argument = anyerror!Handle;", "handle", "anyerror!diagnostics.Handle")

    def test_a_handle_in_an_untagged_union_is_rejected(self):
        self.assert_rejected("const Argument = union { handle: Handle, count: u8 };", ".{ .handle = handle }", "spawn.Argument")

    def test_a_comptime_handle_field_is_rejected(self):
        self.assert_rejected("const Argument = struct { comptime handle: Handle = .{} };", ".{}", "spawn.Argument")


if __name__ == "__main__":
    unittest.main()
