# 16: Add the Zig package licences to THIRD_PARTY_NOTICES

Status: resolved
Type: task
Blocked by: none
Spec: [M27 spec](../SPEC.md)

## Problem

`tools/third_party_notices.py` writes the `THIRD_PARTY_NOTICES` file of each release archive.
The file covers the components under `vendors/`.
`bbr` also links Zig packages that `build.zig.zon` fetches: `vaxis` and `zf`, and their dependencies `zigimg` and `uucode`.
Their licences are MIT, but the file does not hold their text.
This gap existed before M27. The fix of review finding M27-2 found it.

## Options

1. Add a `build.zig` step that reads each package `LICENSE` from its dependency path and appends it.
2. Copy each package `LICENSE` into `vendors/` with a checksum, and list it in a manifest.
3. Keep the gap and record the decision.

## Decision

On 2026-12-10, the operator chose option 1.
A `build.zig` step reads `LICENSE` from the dependency path of `vaxis`, `zf`, `zigimg`, and `uucode`.
The step appends each licence to `THIRD_PARTY_NOTICES`.
This ticket does not land in M27. It lands as a small pull request right after M27.

## Comments

Zig 0.16 keeps a fetched package as a `.tar.gz` in the global cache.
So a Python script cannot read the licence text without the Zig build.

## Completion

`zig build notices` writes `zig-out/THIRD_PARTY_NOTICES`.
The `zig_packages` table in `build.zig` lists `vaxis`, `zf`, `zigimg`, and `uucode` with their licence files.
The step takes each licence from the dependency path and passes it to `tools/third_party_notices.py`.
The script appends one section for each package after the vendored components.
Each section names the package and its hash from `build.zig.zon`.
The step fails when a licence file is missing.
It also fails when bbr or a listed package has a Zig dependency that `zig_packages` does not list.
`release.yml` runs `zig build notices` and packs the file from `zig-out`.
`tests/third_party_notices.zig` runs in `zig build test`.
It checks that the generated file holds each package header and licence text once.
The test failed before the step passed the packages to the script.
