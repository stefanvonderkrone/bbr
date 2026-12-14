# 07: Age whole build folders instead of single files

Status: resolved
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

## Comments

OCR round 1, 2026-12-14, on `dffd502d..b3550cde`:

- Fixed. Medium, the age check and the deletes of the cleanup were not atomic, so a build that started during the cleanup of another build could lose its file before the `dlopen`. A load now holds a shared `flock` on its build folder, and the cleanup takes an exclusive `flock` without a wait and reads the age under it.
- Fixed. Low, two loader tasks of one process could both run the cleanup. An atomic flag per store in the loader lets the cleanup run at most once per process.
- Fixed. Low, the status message named the parent folder when the build folder failed the owner check. It now names the build folder of the store and of the temp store, as `bbr grammar status` does.
- Fixed. Low, the test of two builds in turns passed with a 30-day limit, because new folders got the real time. The test now sets the folder times and checks the margin of 31 days minus 1 minute.
- Fixed. Nitpick, `touchBuild` set the time through the name in `<target_name>`. It now calls `futimens` on the open build folder through `std.Io.File.setTimestamps`.
- Fixed. Nitpick, the README said "16 hex digits". It now says "16 lowercase hex digits".
- Fixed. The README, ADR-0020, and the SPEC said that a build that runs keeps its folder. They now say that only a load from a store keeps a build folder in that store, and they describe the lock.

OCR round 2, 2026-12-14, on `dffd502d..490d31d3`:

- Fixed. The cleanup removed a folder by name without a check that the name still pointed to the locked folder. Two cleanups and a new load could make it remove the new empty folder of the load. The cleanup now makes an identity check right before `deleteDir`.
- Fixed. The identity check compared only the inode number, which a new folder can reuse. `isLinked` now also requires at least one link on the open folder. The load and the cleanup share this one function.
- Dismissed. A second identity check before the loop over the files. The cleanup deletes the files through the open folder, so only `deleteDir` goes by name. With two checks, a guard that removes either check passes.
- Dismissed. The device number in the identity check. `std.Io.File.Stat` of Zig 0.16 has no device field, and the name and the open folder come from the same open `<target_name>` folder. Only a mount on `<build_id>` gives another device, and that needs root.
- Fixed. A lock error of the load other than `FileLocksUnsupported` failed the step with `store_io`. Each lock error other than `error.Canceled` now lets the load go on without the lock and goes to the diagnostic log.
- Fixed. The load took a blocking `flock(LOCK_SH)`, so a stopped cleanup could block the load and `deinit` forever. The load now takes the lock without a wait and opens the folder again after 10 ms, at most 20 times. Then the step fails with `store_io` and `BuildFolderBusy`.
- Fixed. The README, ADR-0020, and the SPEC said "at most once per process" and "at most once a day per build". They now say once per process for each store, that two processes of one build can both clean up, what a file system without `flock` does, the lock without a wait, and the identity check.
- Noted. In a Linux arm64 container, `flock` on an `O_PATH` handle of a test failed with `EBADF`. The parent fixed the test in `22c1a03f`. The loader opens build folders with `iterate`, so it was not affected. All 76 loader tests then passed in Linux arm64 as uid 1000 and as root.

OCR round 3, 2026-12-14, on `dffd502d..1e6b092e`:

- Fixed. A retry after a busy lock lost the fact that the first try made the build folder, so the cleanup of old build folders came up to 1 day late. `openBuild` now keeps `made` across the tries. The test "a load that made its build folder still cleans up after a busy lock" failed before with `TestUnexpectedResult` at `!exists(old)`. Guard `m33-build-lock-keeps-made`.
- Fixed. The load slept 10 ms after its last busy try. It now gives up at once. README, ADR-0020, and the SPEC say "at most 20 tries in all".
- Fixed. The doc comment of `BuildLock.unlocked` now covers every lock error.
- Dismissed. A busy lock shows `store_io` in the status message, and `BuildFolderBusy` goes only to the diagnostic log. The message names the step and the folder, which is what the user can act on.
- Dismissed. No test removes the 10 ms sleep. The seam releases the lock by the count of opens, so a test of the sleep would depend on time.
- The loader tests passed in the Linux arm64 container as uid 1000 and as root: 78 passed, 2 skipped, 0 failed.

## Completion notes

2026-12-14, branch `m33-builtin-grammar-libraries`, commits `b7a6c10e` to `86936fa4` and the commit of these notes.

### Data shapes

- `BuildId = [16]u8` holds 16 lowercase hex digits. `buildId(table: *const Table) BuildId` hashes the name, a 0 byte, and the pin of each entry in `BuiltInGrammar` order. The executable computes `grammar_library_delivery.build_id` at comptime, and the tests call the same function on the fixture table.
- `Folders.build_id` carries the id into `GrammarLibraries.init`, next to the table.
- `Store` is the open build folder: the open `<target_name>` folder for the cleanup, the open build folder, its absolute path for `dlopen`, and `made`, which is true when this open made the build folder.
  `Opened.open` holds a `Store`. `openStore` and `openTempStore` both end in one `openBuild`, so the store and the temp store share the code below `<target_name>`.
- `openPrivate` returns `Private`, the result of the check of one private folder, with `made`. The build folder, the cleanup candidates, and the other store folders all use it.
- `FileCheck` is a plain enum again, because no file time is read.

### Change

- The store and the temp store put each file in `<target_name>/<build_id>/`. The build folder gets `mkdirat` with mode 0700 and the owner and mode check. A failure gives `store_io`, or `temp_store_foreign` in the temp store.
- Before the pin check, `touchBuild` sets the time of the build folder to `LoaderOs.now` when the folder is older than 1 day. The touch of single files is gone.
- After `touchBuild` set the time, or after the open made the build folder, `deleteOldBuilds` lists `<target_name>/`. It opens each other entry with a build id name through `openPrivate` and deletes it when it is older than 31 days. It deletes only regular files inside, then calls `deleteDir`. A symlink, a folder of another owner, and a folder open to others stay. Each other failure goes to the diagnostic log as a closed cause.
- After an unpack, `deleteOldPartials` deletes each `.partial-` file older than 1 hour in the own build folder. `maxAge`, `isFileOf`, and the 30-day rule for other digests are gone.
- `bbr grammar status` shows the build folder in the store line and in the temp store line, and the file paths below it. The temp store line says `not made` until the build folder exists.
- `tools/check_grammar_library_delivery.py` takes the store and temp store folders from the status lines and requires a single build folder with a 16-hex-digit name below `<target_name>/`.
- README, ADR-0020, and the SPEC sections "GrammarLibrary store", "Temp store", "Commands", and "Tests" describe the build folder and the new rule.

### Tests and fail-before proof

- "the build id is equal for equal tables and changes when one pin changes" failed to compile before the code: `root source file struct 'grammar_libraries' has no member named 'buildId'`. With the pin left out of the hash, it failed with `TestUnexpectedResult` at the check for another pin.
- Before the build folders, 20 loader tests failed. Examples:
  - "an empty store gets the file with mode 0600 in its build folder, all folders with mode 0700": `error.FileNotFound` at the mode of the build folder.
  - "a build folder open to other users gives store_io ...": `expected failed .{ .store = .store_io, ... }, found .{ .ready = ... }`.
  - "the cleanup deletes another build folder older than 31 days and keeps a younger one": `TestUnexpectedResult` at `expect(!exists(old))`.
  - "a build folder older than 1 day gets the clock's time before the open of its file" and "a build folder used within the last day keeps its modification time": `expectEqualStrings` of the opened path.
  - "a file in use is never deleted: build B cleans up at day 30 and at day 31 minus 1 minute" and "two builds that run in turns for 90 days": `TestUnexpectedResult` at the file of the first build.
  - "a build folder that the cleanup cannot delete leaves the load ready and logs only the cause": `expected 1, found 2`.
  - "the temp store gets a build folder and deletes another build folder older than 31 days" and "an unpack deletes a partial file older than 1 hour in its own build folder": `TestUnexpectedResult`.
  - The status tests failed with the old path in `expectEqualStrings`.
- "the cleanup keeps a symlink with a build id name and a build folder open to other users" passed before, because the old code deleted no folder. The guard `m33-cleanup-owner` shows that it fails without the check.
- A folder of another owner needs `chown`. "the cleanup keeps a build folder of another owner" runs only as root and skips otherwise. The owner branch is the same `openPrivate` line that the guard `m33-temp-store-owner` covers with a fake `LoaderOs.euid`.
- A folder that vanishes between the listing and the open needs a race. The closest test uses an entry with a build id name that is a file, and a folder whose `deleteDir` fails with `DirNotEmpty`. These failures go through the same branches as a vanished folder (`FileNotFound`). The load stays `ready`, and the log holds `error=NotDir` and `error=DirNotEmpty` and no path.
- `tools/check_grammar_library_delivery_test.py` got the case `test_store_without_build_folder_fails`. Against the old checker it failed with `AssertionError: 0 == 0`. Against the old checker, nine other cases failed with `store status has the wrong folder`, because the fake now prints build folders.

### Guard entries

| Entry | Mutation | Result |
| --- | --- | --- |
| `m33-touch-old-file` | Never touch the build folder | caught |
| `m33-touch-once-a-day` | Touch the build folder on every open | caught |
| `m33-cleanup-age` | Delete another build folder of any age | caught |
| `m33-cleanup-owner` | Open each candidate without the owner and mode check | caught |
| `m33-pin-before-open-file` | New snippet for the changed switch | caught |
| `m33-temp-store-owner`, `m33-store-owner` | New snippets for `Private` | caught |

| `m33-cleanup-margin` | `max_build_age` of 30 days instead of 31 | caught |
| `m33-cleanup-lock` | The cleanup deletes a folder whose lock another process holds | caught |
| `m33-build-lock` | A load takes no lock on its build folder | caught |
| `m33-build-lock-recheck` | A load uses a build folder that a cleanup removed while the load waited | caught |
| `m33-cleanup-once` | Each loader task that sets the folder time runs the cleanup | caught |
| `m33-cleanup-same-folder` | The cleanup removes a folder without the identity check | caught |
| `m33-build-lock-retry` | A load tries the lock once | caught |
| `m33-build-lock-wait` | A load waits on the lock | caught |

All 39 `m33-*` entries report `caught` after the fixes of OCR round 1, each run alone with `--jobs 1`.
After the fixes of OCR round 2, `m33-build-lock-recheck` mutates `.gone => cause = error.BuildFolderGone,` to `.gone => break build,`, and all 42 `m33-*` entries report `caught`, each run alone with `--jobs 1`.
No guard covers the link count in `isLinked`. No test can make a new folder reuse the inode number of a deleted one.
The first snippet of `m33-cleanup-age` removed the age check and left two unused names, so it did not compile. The entry now compares with the smallest `i96` instead.

### OCR round 1 fixes

- Commits `f63252e3` to `bb1b1aa5` and the commit of these notes.
- A load takes `flock(LOCK_SH)` on its build folder in `openBuild` and keeps it until the `Store` closes, after the `dlopen` or the unpack. After the lock, `lockBuild` checks that `<build_id>` in `<target_name>` has the inode of the open folder. When a cleanup removed it first, `openBuild` opens again once and makes a new folder. On a file system without `flock`, the load goes on without the lock, because the cleanup there locks and deletes no folder.
- `deleteOldBuild` takes `flock(LOCK_EX | LOCK_NB)` on each candidate, returns on a busy lock, logs any other lock failure as a closed cause, and reads the age only under the lock. It keeps the lock until after `deleteDir`.
- `Loader.cleaned` holds one atomic flag per store kind. `fromFolder` sets it with `swap`, so the cleanup of each store runs at most once per process.
- `touchBuild` calls `futimens` on the open build folder through `std.Io.File.setTimestamps`. Zig 0.16 has no `std.Io.Dir` call for this, so `asFile` wraps the folder handle.
- `messageFolders` returns the build folders.
- `flock` on a folder works on macOS. The lock tests pass there. The Linux run is left to CI.
- Tests that failed before the fixes:
  - "the cleanup keeps an old build folder while its build loads, and deletes it at the next cleanup after the load": `error.FileNotFound` in `entryCount` of the locked folder.
  - "a load that waits on the cleanup of its build folder makes the folder again and loads from it": `TestUnexpectedResult` at `exists(h.storeFile(.javascript))`.
  - "two first loads in one process that both see an old build folder run one cleanup": `expected 1, found 2`. Its first version passed before the fix, because the first cleanup deleted a file in the folder and so gave the folder the real time. The test now uses a folder that holds only a subfolder.
  - "a store file that fails its open keeps the dlopen text for the status message", "when every step fails one status message names the store, the Memory load, and the temp store", and "the status message names each step that ran in lookup order": `expectEqualStrings` with the parent folder in place of the build folder.
- "two builds that run in turns for 93 days" passed before the fixes, because the age rule was right. The guard `m33-cleanup-margin` shows that it now fails with a 30-day limit.
- `zig build test` through the slot script and `zig build test-grammar-libraries` (Debug) exited 0 on the code of `d848bae7`.
- No test makes `flock` fail with an error other than a busy lock. That branch is the same `cleanupFailure` call as the other failures of the cleanup.

### OCR round 2 fixes

- Commits `2bc6045f` to `7e327998` and the commit of these notes.
- `isLinked` is the one identity check. It reads the open folder with `fstat` and returns false when the folder has 0 links. Then it reads `<name>` without following a symlink and compares the inode. Linux gives a deleted folder 0 links. macOS keeps the link count but gives each new folder a new inode number.
- `deleteOldBuild` calls `isLinked` right before `deleteDir` and skips the folder when it returns false.
- `lockBuild` takes `tryLock(.shared)` and returns `BuildLock`: `locked`, `busy`, `gone`, or `unlocked` with the cause. `openBuild` tries at most `build_lock_tries` (20) times. After `busy` it sleeps 10 ms with the cancelable `io.sleep`. After `gone` it opens again at once. `Store.unlocked` carries the lock cause to `fromFolder`, which logs it.
- `Loader.race` is a test seam. The loader calls it after the cleanup opened a candidate and after a load opened its build folder, both before the lock.
- Tests that failed before the fixes, with the seam in the old code:
  - "the cleanup keeps a new build folder that took the name of the old folder it opened": `TestUnexpectedResult` at `expect(exists(old))`.
  - "a load that waits on the cleanup of its build folder makes the folder again and loads from it": `error.LoadDidNotEnd` in `waitBounded`. It no longer waits a fixed 200 ms. The seam deletes the folder and ends the lock at the second open, and the test checks 3 opens: the lock held, the folder gone, and the new folder.
  - "a load whose build folder stays locked by a cleanup ends with store_io and goes on to the Memory load": `error.LoadDidNotEnd`.
  - "a load whose build folder a cleanup unlocks after some tries loads from the store": `error.LoadDidNotEnd`.
- No test makes `flock` fail with an error other than a busy lock. That branch of the load is one switch prong into `Store.unlocked`.

### Verification

- `zig build test` through the slot script exited 0 at `86936fa4`.
- `zig build test-grammar-libraries` (Debug) exited 0 at `261d0932`.
- `zig fmt --check src build.zig tests` and `python3 tools/check_agent_docs.py` pass.
- A ReleaseSafe `bbr grammar status` with an empty `XDG_CACHE_HOME` printed the store line `.../cache/bbr/grammar-libraries/macos-aarch64/6d4d6863fb502456	usable` and the cpp line `cpp	not unpacked	embedded=234584	unpacked=5768488	.../macos-aarch64/6d4d6863fb502456/bbr-grammar-cpp-23c2748b50446a12.dylib	MIT`.
- With a fake build folder 40 days old, a fake one 10 days old, and the own build folder of the Debug embedded capture dump 2 days old, one run of the dump deleted the 40-day folder. It kept the 10-day folder and set its own folder to the current time.
- The warm start measurement in the TUI is left to the parent session.
- After OCR round 2: `zig build test` through the slot script and `zig build test-grammar-libraries` (Debug) exited 0. The loader tests for `aarch64-linux-gnu` ended with "77 passed; 2 skipped; 0 failed." in Linux arm64 as uid 1000 and as root, each with exit code 0.
