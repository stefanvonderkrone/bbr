# Standard library corrections

These notes record verified Zig 0.16.0 behavior. Recheck the installed source before using an API.

## Process initialization

`main` takes `std.process.Init`.
Use its `gpa`, `arena`, `io`, `environ_map`, and `minimal.args` fields.
Read environment values through `init.environ_map.get("KEY")`.
Zig 0.16 removed `std.process.getEnvVarOwned`.
The default runtime already backs `init.io` with `std.Io.Threaded`.
Use that runtime instead of building a second worker pool.

Values from `init.environ_map.get` borrow the map's storage.
Do not free an individual returned value.
`std.process.Environ.Map.get` asserts that a key contains neither `=` nor NUL.
Validate an external key before passing it to the map.

## Collections and writers

`std.ArrayList(T)` is unmanaged. Its methods take the allocator.
Initialize it with `.empty`, then use `append(gpa, item)`, `deinit(gpa)`, and `toOwnedSlice(gpa)`.
The managed variant is `std.array_list.Managed(T)`.
`std.ArrayListUnmanaged` is a deprecated alias for `std.ArrayList`.

An unmanaged `std.ArrayList(u8)` has no `.writer()`.
Use `list.print(gpa, fmt, args)` or `list.appendSlice(gpa, bytes)`.

`std.Io.Reader` and `std.Io.Writer` are non-generic interfaces with vtables and caller-supplied buffers.
Use `*std.Io.Reader` at the interface boundary.
Format through `writer.print(...)`.

`tools/check_stdio_writers.py` checks stdout ownership and streaming stderr writers.
A `std.Io.File.Writer` interface returns `error.WriteFailed`.
Its `err` field holds the native cause.
Returning only `WriteFailed` loses that cause.

A failed streaming write can leave bytes in the writer's buffer.
A second flush can retry those bytes.
Do not treat a failed flush as an empty buffer.
See `std.Io.File.Writer.drainStreaming` in `std/Io/File/Writer.zig:123`.
`std.debug.unlockStderr` flushes the locked stderr writer.

## Reads, paths, and child processes

`tools/check_read_limits.py` checks inclusive byte limits under `zig build test`.

A blocking open of a FIFO waits until a writer appears.
`std.Io.Dir.openFile` and `readFileAlloc` set `O_NONBLOCK` only with a lock and `lock_nonblocking`.
A separate `statFile` before the open leaves a race.
To read a path that a user controls, open it with `std.posix.openat` and `.NONBLOCK = true`.
Wrap the descriptor as `std.Io.File`, then check `file.stat(io)` for `.kind == .file` before the read.
`src/config_source.zig` (`Snapshot.readRegular`) shows the pattern.
Nonblocking mode does not change a regular file read.

`error.ReadFailed` from a `std.Io.File.Reader` interface hides the cause.
The cause is in the `err` field of the `std.Io.File.Reader`. Return `reader.err.?`, not `ReadFailed`.

Zig 0.16 has no `std.Io.Dir.realpathAlloc`.
`std.testing.tmpDir(.{})` exposes `dir`, `std.testing.TmpDir.parent_dir`, and `sub_path`.
For a C API path, build `.zig-cache/tmp/{s}/pending.db` from `tmp.sub_path`.
Use `std.fmt.allocPrintSentinel(a, fmt, args, 0)` for a NUL-terminated path.
`std.fmt.allocPrintZ` is removed.

### Directory permission changes

On Linux, `std.Io.Dir.openDir` uses an O_PATH handle unless iteration is enabled.
Changing permissions through that handle fails with BADF.
Use `.iterate = true` when the opened directory needs a permission change.
For a directory created and opened in one call, put that option in the nested open options.
See `std/Io/Threaded.zig:5268` and `std/Io/Threaded.zig:8948`.
A native macOS test cannot prove this Linux behavior.

### Atomic saves through symlinks

`std.Io.Dir.realPathFileAlloc` follows symlink chains and requires an existing target.
Handle a dangling link separately from a missing ordinary file.

`std.Io.File.Atomic.replace` renames over the destination entry.
If that entry is a symlink, the rename replaces the symlink rather than its target.
To keep the symlink, create the atomic file in the resolved target directory and replace the target entry.

### Child processes

`std.process.run(gpa, io, .{ .argv, .cwd })` returns `std.process.RunResult` with `term`, `stdout`, and `stderr`.
`Term` is a tagged union. `Cwd` accepts `inherit`, `dir`, or `path`.

## Names, maps, and arenas

Integer type names such as `i2` and `u3` are reserved.
Use names such as `oi` and `ni` for indexes.

`std.StringHashMapUnmanaged.getOrPut` returns borrowed key and value pointers.
Initialize each new value when the entry did not exist.
Default field values do not initialize that storage.
The caller owns the bytes referenced by a stored string key.
A later map insertion can move the entries and invalidate the returned pointers.

`std.heap.ArenaAllocator.queryCapacity` excludes internal node storage.
It reports arena capacity, not the sum of live application allocations.
Scratch allocations can contribute to retained capacity after individual free calls.
An arena frees an individual allocation only when that allocation is the last one.
Use capacity accounting for an arena budget, not the sum of the application slices.
See `std/heap/ArenaAllocator.zig:64`.

`std.heap.ArenaAllocator.reset` takes `free_all`, `retain_capacity`, or `retain_with_limit` through `std.heap.ArenaAllocator.ResetMode`.
Use a byte limit for reused Buffer and frame arenas.
A reset invalidates the old application allocations, even when it retains their backing storage.
`retain_capacity` tries to preheat the arena for later use.
`retain_with_limit` also tries to bound that capacity.
A `false` result means that the backing allocator could not complete the resize or replacement allocation.
The arena remains usable.
See the contract at `std/heap/ArenaAllocator.zig:104` and the implementation at `std/heap/ArenaAllocator.zig:184`.

The implementation resets the retained node before it attempts the replacement allocation.
If that allocation fails, it keeps the old node, possibly above the requested limit.
The source comment that says all memory is released does not describe that branch.
Do not rely on a failed retention attempt to release all old backing memory.

`Session.resolveMentions` in `src/tui/session.zig` treats a false reset result as `error.OutOfMemory`.
That caller policy stops mention resolution even though the scratch arena remains usable.
