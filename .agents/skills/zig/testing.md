# Test corrections

## Test discovery

`tools/check_test_reach.py` checks explicit test import chains from the test roots.
Confirm that the relevant count increases with `zig build test --summary all`.

A source file can belong to only one module.
From an executable module, reach library-owned helpers through the library API, such as `bbr.http.Canned`.
Importing a library-owned file by relative path can produce a duplicate-module error.

## Hermetic fixtures

Tests receive neither `Init` nor `Io` from the test runner.
Use fakes and embedded fixtures instead of process environment reads.
Put Credential and network checks in explicit executable steps that read `Init.environ_map` in `main`.
Build a private `std.process.Environ.Map` when a test needs an environment map.
`std.process.Environ.Block.global` exists on Windows, WASI, and freestanding targets, not POSIX.

`std.testing.allocator` detects leaks per test.
Pair owned allocations with their cleanup and test domain behavior through the existing seams.

For headless cell assertions, use the screen setup in `src/tui/selected_version_hardening_test.zig`.
`vaxis.Window.print` does not need Vaxis initialization.

## Pagination stalls

`FakeHttpClient` repeats the same body unless given a scripted `responses` sequence.
A repeated page with a `next` link can keep a pagination client in an infinite loop.
Use a response sequence whose last page omits `next`, or use a single-page fixture.

A stalled suite can be a running `test --listen=-` binary, not a slow compiler.
Run the test executable with a bounded process timeout to expose the last test name.
Use the configured build dependencies when invoking a test root directly.
Stop the relevant process rather than killing every live Zig build.
A forced global kill can orphan the cache manager and block later builds.
Check that the cache still builds after stopping the process.
