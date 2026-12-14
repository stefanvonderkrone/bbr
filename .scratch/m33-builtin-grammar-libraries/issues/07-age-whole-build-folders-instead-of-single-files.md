# 07: Age whole build folders instead of single files

Status: ready-for-agent
Blocked by: 06
Spec: [M33 SPEC](../SPEC.md)

## Why

OCR round 3 of ticket 06 found a gap in the age rule of ticket 04.
The rule runs after an unpack and only for the Grammar of that unpack.
After an upgrade, the file of an old build stays in the store when no later build unpacks its Grammar more than 30 days after its last use.
That can be never, so the store can grow by one build's files at each upgrade.

The operator decided on 2026-12-14 to replace the rule for single files with folders per build.

## What to build

### Build folder

- The store and the temp store get one build folder per bbr build below `<target_name>/`:
  `<store>/<target_name>/<build_id>/bbr-grammar-<name>-<sha16>.<ext>`.
  The package folder does not change, because it belongs to one installed build.
- `build_id` is the first 16 hex digits of a SHA-256 over the Embedded GrammarLibrary table: for each entry in `BuiltInGrammar` order, the name, a 0 byte, and the 32 bytes of the pin.
  One function computes it at comptime from a `Table`, so the executable and the test fixture table use the same code.
- Why the pins and not the version of bbr: two builds share a build folder exactly when they embed the same bytes.
  So a new bbr version whose parsers did not change reuses the unpacked files, and no build can load a file of another pin set from its own folder.
- A Debug and a ReleaseSafe build of the same source do not share a build folder.
  Each GrammarLibrary uses the optimize mode of the executable, so their pins differ, and a shared folder would give no reuse.
  Separate folders let each build age on its own.
- The build folder gets the rules of the other store folders of ticket 04: `mkdirat` with mode 0700, `openat` with `O_DIRECTORY | O_NOFOLLOW`, the owner must be `LoaderOs.euid`, and the mode must give no access to group and others. A failure gives `store_io`, or `temp_store_foreign` in the temp store.

### Folder time instead of file time

- Before the pin check of a file in its build folder, the loader sets the modification time of the build folder to `LoaderOs.now` when the folder is older than 1 day.
- The touch of single files before `dlopen` goes away. The age rule reads only the time of build folders, so the time of a file does not matter.
  A test proves that a file in use is never deleted without the file touch.

### Cleanup of other build folders

- The cleanup runs in the loader task right after the loader made its build folder or set the time of its build folder.
  So it runs at most once a day per build, and a warm start in the same day lists no folder.
  A cleanup at startup would list `<target_name>/` on every start. A cleanup only after an unpack would never run in a build that has unpacked all its Grammars, so the folder of an old build could stay forever.
- The cleanup deletes each other build folder in the same `<target_name>/` whose modification time is older than 31 days.
  The limit is 30 days plus the 1-day touch interval. A build folder that its build used in the last 30 days is at most 31 days old, so two builds that each run at least once in 30 days never delete each other's folder.
- The cleanup considers only entries whose name is 16 lowercase hex digits.
  It opens each with `openat` and `O_DIRECTORY | O_NOFOLLOW` and checks the owner and the mode as for the build folder. A symlink, a folder of another owner, or a folder open to group or others stays.
  Inside the folder, it deletes only regular files with `unlinkat` on the open folder, then removes the folder. It never follows a symlink.
- A folder that vanishes, or that fails to delete, is harmless. The cleanup records the closed cause in the diagnostic log and goes on.
- The `.partial-` rule stays: after an unpack, the loader deletes each `.partial-` file older than 1 hour in its own build folder.
- M33 is not released, so no store holds files of the old layout directly in `<target_name>/`. bbr does not delete them.

### Other changes

- `bbr grammar status` shows the build folder in the store line and in the temp store line, and the file paths below it.
- `README.md`, ADR-0020, the SPEC section "GrammarLibrary store" and "Temp store", and the section "Commands" describe the build folder and the new rule.
- Guards in `tools/check_guard_mutations.py`:
  - Adapt `m33-touch-old-file` and `m33-touch-once-a-day` to the folder touch.
  - Add `m33-cleanup-age`: the cleanup deletes a folder of any age. A test with a folder younger than 31 days fails.
  - Add `m33-cleanup-owner`: the cleanup skips the owner and mode check. A test with a folder of mode 0755 fails.
- Measure the warm start in the TUI against the head of ticket 06. It must not get slower.

## Check

- Tests fail before the code, each with its failure text recorded:
  - The build id is equal for equal tables and changes when one pin changes.
  - The loader makes `<target_name>/<build_id>/` with mode 0700 and writes the file there.
  - A build folder older than 1 day gets the clock's time before the pin check. A younger one keeps its time.
  - A file in use is never deleted: build A loads at day 0, build B runs its cleanup at day 30 and at day 31 minus 1 minute while A did not run again. A's folder stays.
  - Two builds run in turns with the clock seam for 90 days, each at least once in 30 days, and each cleanup runs. Both folders and their files stay.
  - A build folder older than 31 days is deleted. A younger one stays.
  - A symlink with a build id name, a folder with mode 0755, and a folder of another owner stay with their contents.
  - A folder that vanishes during the cleanup leaves the load `ready`.
  - The temp store follows the same rules.
- `zig build test` passes. Check the exit code.
- Each guard reports `caught`.
