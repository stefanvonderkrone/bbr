# Runtime ownership corrections

## Concurrent work

Use `std.Io` and `std.Io.Threaded` for I/O and concurrency.
Use `std.Io` operations rather than `std.Thread.Pool`.

`std.Io.concurrent(fn, args)` copies the argument tuple by value.
A slice copies only its header. Pass owned data or keep its backing storage alive through the task.
Pass a fixed-size array for short data whose backing storage the task cannot own.
The call returns `std.Io.Future(R)`. Reclaim the future with `future.await(io)`.
Await every future before destroying state that a worker can still access.
This includes the event queue, the HTTP Client, and a Session.
Canceling a task does not replace the join.
`tools/check_task_spawns.py` checks production task entry points.

Each `Io` call with `error.Canceled` in its error set is a cancelation point.
Block cancellation with `io.swapCancelProtection(.blocked)` for a write that must finish, such as a diagnostic record.
Restore the old protection state in the same scope.
Otherwise a canceled worker gets `error.Canceled` from the write, and the writer can treat its file as broken.
`Sink.record` in `src/diagnostics.zig` shows the pattern.
See `std/Io.zig:1322`.

This toolchain has no `std.heap.ThreadSafeAllocator`.
Keep the main allocator on the main thread.
Give workers `std.heap.page_allocator` or an arena that the worker owns.
Transfer ownership through completion events.
This is bbr's ownership policy, not a claim that `std.process.Init.gpa` lacks thread safety.

`std.Io.failing` rejects concurrent starts.
It does not support `swapCancelProtection`.
That vtable entry calls an unreachable implementation in `std/Io.zig:2742`.
Enter cancel protection only after a worker starts.
Keep the sequential fallback out of worker-only cancel-protection paths.

## HTTP clients

`std.http.Client.fetch` returns a status and streams the body to a writer.
Use an allocating writer through `.response_writer = &aw.writer`, then call `std.Io.Writer.Allocating.toOwnedSlice`.
The client takes `.allocator` and `.io`. Classify a status with `status.class()`.
`fetch` hides the response headers.
Use the request path when a seam needs a header such as Retry-After.

Share the Client, not a Request.
Client requests are thread-safe, and the connection pool handles its own locks.
Use a thread-safe Client allocator.
Each worker owns and deinitializes its Request.
Await all workers before deinitializing the Client.
bbr uses one TUI-lifetime Client backed by `page_allocator` to reuse connections.
See `std/http/Client.zig:1`, `std/http/Client.zig:27`, `std/http/Client.zig:1304`, and `std/http/Client.zig:1675`.

Copy needed header values before starting the body reader.
`std.http.Client.Response.reader` invalidates the response head's borrowed strings.
Saving a slice into the head and then reading the body can leave a stale slice.
See `std/http/Client.zig:736`.

`std.Uri.parse` requires a scheme.
A bare host and path do not mean an HTTPS URL.
Keep the scheme-default policy at the adapter boundary.
For proxy support and its limits, see [ADR-0003](../../../docs/adr/0003-swappable-seams-std-http-sqlite-treesitter.md).

## Terminal cells and events

vaxis cells borrow their text until `render`.
Use static text for fixed glyphs and a per-frame arena for synthesized text.
Reset that arena after rendering.
In a headless test, reset it after the last cell assertion.
A draw-loop stack buffer can make every row display the last value or invalid bytes.

Check negative mouse coordinates before converting them to unsigned Frame cells.
A coordinate from outside the window must not become a large positive index.

`vaxis.Loop(T)` uses the application's event union.
Post worker completions through `loop.postEvent(...)`.
The terminal reader posts only variants that it recognizes.
It guards some variants with `@hasField`.
Check the pinned loop source for the fields that it posts without a guard.
An exhaustive tagged-union switch must omit an `else` branch.

The clipboard allocator option is for clipboard requests.
An OSC 52 copy supplies its encoding allocator to the copy operation.
Check the pinned Vaxis source when changing either path.

Use a slice of styled segments for partial-line styling rather than manual column arithmetic.
Disabling wrapping does not create an arbitrary clipping boundary.
Print into a one-row child window whose width is the desired region.
Without that child, a long side-by-side line can paint across the divider.

## Session hand-over

Presentation.init consumes a Session also when it fails, so end an `errdefer session.destroy();` scope before the hand-over. `tools/check_session_ownership.py` enforces this.

## C object lifetimes

An arbitrary integer converted to a function pointer can fail the alignment check.
This affects the `c.SQLITE_TRANSIENT` sentinel cast.
Use `null` for `c.SQLITE_STATIC` only when the bound bytes remain alive through `sqlite3_step` and statement finalization.

Destroy cached tree-sitter queries and runtime packages before closing their UserGrammar dynamic library.
Their language pointers depend on the loaded library.

## Interface convention

The `ptr` and `*const VTable` interface follows Zig's Allocator and Io interfaces.
bbr deliberately uses this convention for `HttpClient`, `PendingReviewStore`, and `Highlighter`.
