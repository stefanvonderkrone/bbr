---
name: zig
description: Zig 0.16.0 source lookup and validation. Use for Zig source, build files, stdlib APIs, or Zig dependency changes.
---

# Zig 0.16.0

## Read the installed source first

1. Run `zig version` and `zig env`.
2. Use the reported `std_dir` to find the API in the installed stdlib.
3. Open the declaration before using or describing that API.
4. Cite the verified signature, field, or type with its source path and line.

Check every recalled API against the installed source.

For dependencies, take the exact package hash from `build.zig.zon`.
Search `global_cache_dir` from `zig env` for that hash, not another cached version.
A package can be an archive at `<global_cache_dir>/p/<hash>.tar.gz`.
An empty source search does not prove that a file is absent.
List the archive with `tar -tf`, then read a member with `tar -xOf`.

## Read the reference for the change

Before editing, read each reference that matches the work:

- [Standard library](stdlib.md) covers process environments, collections, stream failures, bounded reads, paths, directory permissions, symlink saves, and arenas.
- [Runtime ownership](runtime.md) covers task lifetimes, cancellation, HTTP headers, URI schemes, terminal cells, clipping, clipboard allocators, Session hand-over, and C object lifetimes.
- [Error handling](errors.md) covers failure boundaries, checked error handlers, native causes, and `error.Reported`.
- [Tests](testing.md) covers test discovery, module ownership, private environments, headless cells, and stalled pagination tests.
- [Builds and performance](build-performance.md) covers dependency checks, platform workarounds, benchmark checksums, allocation metrics, vector scans, and bounded algorithms.

## Validate the change

1. For a CI failure, read the first failed step in `.github/workflows/ci.yml`.
2. After the final Zig source edit, run `zig fmt --check build.zig src tests`.
   Require exit code zero for the full scope on any host.
3. For behavior or build changes, run `zig build` and `zig build test --summary all`.
4. State the native target tested. Cross-compilation proves compilation, not native runtime behavior.
5. For a new test file, run `zig build zig-facts`, then `python3 tools/check_test_reach.py .` to check its explicit test import chain.

## Keep the references current

Leave API signatures in the source.
Put a recurring mistake in a check or a test. Put a verified pitfall that no check can catch in the matching reference beside this skill.
After a Zig upgrade, recheck the facts against the installed stdlib before using them.
