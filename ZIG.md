# Zig 0.16.0 notes for bbr

These notes cover errors that can compile but change behavior or break ownership.
For API signatures, read the installed source.
On a Zig upgrade, recheck every section against that source and the pinned dependency source.
The [Zig skill](.agents/skills/zig/SKILL.md#keep-the-references-current) gives the source lookup and validation steps.

## Find toolchain and dependency sources

Run `zig version` and `zig env` in the checkout.
Use `std_dir` for standard library searches and `global_cache_dir` for package searches.
For a dependency, take the exact package hash from `build.zig.zon`.
The cache can hold several versions of one package.
The checkout's hash selects the relevant source.

Zig can store a package as `<hash>.tar.gz` under `<global_cache_dir>/p`.
An empty search for a source file does not prove that the package lacks that file.
List the archive before reading a member:

```sh
archive="<global_cache_dir>/p/<hash>.tar.gz"
tar -tf "$archive"
tar -xOf "$archive" "<hash>/src/Cell.zig"
```

## 1. Readers and writers

For stdout and stderr writer rules, see [Streaming writers](docs/rules/cli.md#streaming-writers).

A `std.Io.File.Writer` returns `error.WriteFailed` through its interface.
The `err` field holds the native cause.
Returning only `WriteFailed` loses that cause even when the error path compiles.

A failed streaming write can leave bytes in the writer's buffer.
A second flush can retry those bytes.
Do not treat a failed flush as an empty buffer.
See `std.Io.File.Writer.drainStreaming` in `std/Io/File/Writer.zig:123`.

`std.debug.unlockStderr` flushes the locked stderr writer.

## 2. Concurrency and worker lifetimes

Production tasks follow [A task gets its slot by pointer](docs/rules/diagnostics.md#a-task-gets-its-slot-by-pointer).
For the state owners and event path, see [Presentation entry points](src/tui/IMPLEMENTATION.md#code-entry-points).

A concurrent start copies its argument tuple by value.
A slice copies only its pointer and length.
Pass a fixed-size array for short data whose backing storage the task cannot own.
Otherwise keep the backing storage alive until the task ends.

Await every future before destroying any state that a worker can reach.
This includes the event queue, the HTTP Client, and a Session.
Canceling a task does not replace the join.

bbr keeps the main allocator on the main thread.
Workers use `std.heap.page_allocator` or an arena that the worker owns.
This is bbr's ownership policy, not a claim that `std.process.Init.gpa` lacks thread safety.
Move ownership through the completion event.

`std.Io.failing` rejects concurrent starts.
It does not support `swapCancelProtection`.
That vtable entry calls an unreachable implementation in `std/Io.zig:2742`.
Enter cancel protection only after a worker starts.
The sequential fallback must not execute a worker-only cancel-protection path.

The terminal reader of `vaxis.Loop` posts the event variants that it recognizes.
It guards some variants with `@hasField`.
The worker that owns a custom completion must post it.
Check the pinned loop source for the fields that it posts without a guard.

## 2.5. Process entry and environment

Use the runtime from `init.io` at process entry.
Building another `std.Io.Threaded` runtime adds a second worker pool instead of configuring the existing pool.

Values from `init.environ_map.get` borrow the map's storage.
Do not free an individual returned value.
`std.process.Environ.Map.get` asserts that a key contains neither `=` nor NUL.
Validate an external key before passing it to the map.

## 3. HTTP ownership and response data

One `std.http.Client` can serve concurrent requests.
Each worker owns and deinitializes its own Request.
The Client's allocator must support concurrent use.
Await all workers before Client deinitialization.
See `std/http/Client.zig:1`, `:27`, `:1304`, and `:1675`.

`std.http.Client.fetch` returns a status, not the response body.
Supply a response writer when the caller needs the body.
It also hides the response headers.
Use the request path when a seam needs a header such as Retry-After.

Copy needed header values before starting the body reader.
`std.http.Client.Response.reader` invalidates the response head's borrowed strings.
Saving a slice into the head and then reading the body can leave a stale slice.
See `std/http/Client.zig:736`.

`std.Uri.parse` requires a scheme.
A bare host and path do not mean an HTTPS URL.
Keep the scheme-default policy at the adapter boundary.

For proxy support and its limits, see [ADR-0003](docs/adr/0003-swappable-seams-std-http-sqlite-treesitter.md).

## 4. Arena and map ownership

`std.heap.ArenaAllocator.queryCapacity` excludes internal node storage.
It reports arena capacity, not the sum of live application allocations.
Scratch allocations can still contribute to retained capacity after individual free calls.
An arena frees an individual allocation only when that allocation is the last one.
Use capacity accounting for an arena budget, not the sum of the application slices.
See `std/heap/ArenaAllocator.zig:64`.

`std.heap.ArenaAllocator.reset` invalidates the old application allocations.
The retention mode controls backing storage, not the lifetime of those allocations.
A retained page does not keep an old slice valid for use after reset.

A reset with `retain_capacity` tries to preheat the arena for later use.
A reset with `retain_with_limit` also tries to bound that capacity.
A `false` result means the backing allocator could not complete the resize or replacement allocation.
The arena remains usable.
See the contract at `std/heap/ArenaAllocator.zig:104` and the implementation at `:184`.

The implementation resets the retained node before it attempts the replacement allocation.
If that allocation fails, it keeps the old node.
Thus `false` can leave backing memory above the requested limit.
The source comment that says all memory is released does not describe that branch.
Do not rely on a failed retention attempt to release all old backing memory.

`Session.resolveMentions` in `src/tui/session.zig` treats a false reset result as `error.OutOfMemory`.
That is a stricter caller policy, not a requirement of the arena API.
It stops mention resolution even though the scratch arena remains usable.

`std.StringHashMapUnmanaged.getOrPut` returns borrowed key and value pointers.
The caller initializes a new value when the entry did not exist.
Default field values do not initialize that storage.
The caller also owns the bytes referenced by a stored string key.
A later map insertion can move the entries and invalidate the returned pointers.

## 4.5. Error handling

For error drops, cause records, and `error.Reported`, see [Diagnostics rules](docs/rules/diagnostics.md).

## 5. Build and dependency checks

For dependency pins, test discovery, benchmark metrics, and the C-free core, see [Build and checks](docs/rules/build-and-checks.md).

For the current SDK and native dependency workarounds, see [Builds and performance](.agents/skills/zig/build-performance.md).

## 5.5. Bounded reads and cancellation

For inclusive limits at byte-limited reads, see [Inclusive byte limits](docs/rules/build-and-checks.md#inclusive-byte-limits).

A plain file open can block on a FIFO before the code can inspect its kind.
`std.Io.Dir.openFile` sets nonblocking mode only for a lock with `lock_nonblocking`.
A path stat before the open leaves a race.
`Snapshot.readRegular` in `src/config_source.zig` shows a nonblocking open followed by a descriptor kind check.
Nonblocking mode does not change a regular file read.

A `std.Io.File.Reader` stores the native cause in its `err` field.
Its interface returns `error.ReadFailed`.
Return the native cause when the caller needs to distinguish file read failures.

Blocked cancel protection suppresses `error.Canceled` from I/O calls.
Use it for work that must finish, such as a diagnostic record after a failure.
Restore the old protection state in the same scope.
See `std/Io.zig:1322`.

## 6. Tests and stalled fakes

For explicit test import chains, see [Explicit test import chains](docs/rules/build-and-checks.md#explicit-test-import-chains).
For pure test seams, see [Code navigation](docs/code-navigation.md#seams).

A test block does not get the process entry's environment map.
Build a private `std.process.Environ.Map` for a test.
`std.process.Environ.Block.global` exists on Windows, WASI, and freestanding targets, not POSIX.

A replaying `FakeHttpClient` can make a pagination test loop forever.
Use scripted `responses` whose final page has no next link, or use one page without a next link.
The fake otherwise returns the same body on each send.

A stalled suite can be a running `test --listen=-` binary, not a slow compiler.
Run the relevant test root directly with a time limit to get the live test name.
Do not kill every Zig process to stop one test.
Stop the specific process and check that the cache still builds.

## 6.5. Benchmark interpretation

A stable checksum can detect a behavior change between benchmark samples.
A faster sample that changes the checksum does not establish an optimization.

Put a counting allocator at the same layer in each compared benchmark.
Outside an arena, it counts arena backing allocations.
Inside the workload, it counts workload allocation requests.
Report retained arena capacity separately from requested bytes.

Keep a scalar tail for a vectorized scan.
Compare the vectorized path with the scalar path at short lengths and unaligned starts.
An ASCII early exit must leave controls, DEL, and non-ASCII bytes on the terminal-width path.
Bound quadratic work before allocating its storage.
Use saturating arithmetic for the bound and a deterministic fallback above it.

## 7. Terminal cells and clipping

Check negative mouse coordinates before converting them to unsigned Frame cells.
A coordinate from outside the window must not become a large positive index.

vaxis cells borrow their grapheme text until render.
Keep synthesized text alive through the complete draw and render.
Reset a per-frame arena only after render or after the last cell assertion in a headless test.
Reusing one stack buffer for several rows can make earlier rows show the last row's bytes.

The clipboard allocator option is for clipboard requests.
An OSC 52 copy supplies its encoding allocator to the copy operation.
Check the pinned Vaxis source when changing either path.

For headless cell assertions, use the screen setup in `src/tui/selected_version_hardening_test.zig`.
`vaxis.Window.print` does not need Vaxis initialization.
Use a slice of styled segments for partial-line styling rather than manual column arithmetic.

Disabling wrapping does not create an arbitrary clipping boundary.
Print into a one-row child window whose width is the desired region.
Without that child, a long side-by-side line can paint across the divider.

## 9. Directory permission changes

On Linux, `std.Io.Dir.openDir` uses an O_PATH handle unless iteration is enabled.
Changing permissions through that handle fails with BADF.
Use `.iterate = true` when the opened directory needs a permission change.
For a directory created and opened in one call, put that option in the nested open options.
See `std/Io/Threaded.zig:5268` and `:8948`.
macOS does not expose this error, so a native macOS test cannot prove the Linux path.

For the auth storage checks that run on Linux, see [Persist and Bitbucket rules](docs/rules/persist-and-bitbucket.md).

## 10. Atomic saves through symlinks

`std.Io.Dir.realPathFileAlloc` follows symlink chains and requires an existing target.
Account for a dangling link separately from a missing ordinary file.

`std.Io.File.Atomic.replace` renames over the destination entry.
If that entry is a symlink, the rename replaces the symlink rather than its target.
To keep the symlink, create the atomic file in the resolved target directory and replace the target entry.
