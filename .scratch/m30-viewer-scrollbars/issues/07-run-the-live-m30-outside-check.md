# 07: Run the live M30 outside check

Status: resolved
Blocked by: 06
Spec: [M30 spec](../SPEC.md)

## What to build

A human proves M30 on the largest benchmark PullRequest from M28.
This check needs a Bitbucket Credential and a real terminal, so an agent cannot run it.

## Steps

Run each step in a terminal with 30 rows, then repeat it in a terminal with 80 rows.

1. Open PullRequest A. Its id is in `pullrequests.txt` outside the repository.
2. Add at least two Drafts in Files far apart.
   Make sure that the PullRequest has at least one unresolved and one resolved Thread.
3. Pick five Scroll Marks of different kinds.
   For each one, press its track cell, and make sure that the thumb then covers that cell.
   Then find its Thread, Draft, or File header in the rows of that cell with `j` and `k`.
4. Type a Buffer Search query with hits in several Files.
   Pick three hit marks, and make sure that each one leads to a real hit.
5. Clear the query, and make sure that the hit marks go away.
6. Drag the DiffPane thumb from the top to the bottom.
   Make sure that the DiffPane reaches the first and the last row.
7. Drag the pointer past the bottom of the window and past the top.
   Make sure that the DiffPane pins at the last and the first row.
8. Drag the File Tree thumb from the top to the bottom.
9. Open Review Search with a common query, and drag its list thumb from the top to the bottom.
10. Isolate one long File with `o`, and make sure that the thumb and the marks cover only that File.
11. Switch to the SideBySide Layout and back, and make sure that the thumb follows.
12. Resize the terminal during a drag, and make sure that the drag goes on.
13. Scroll with the wheel, and make sure that the wheel works as before.

## Acceptance criteria

- [x] Every checked mark sits in the track cell of a real item of its kind. This holds at 30 and at 80 rows.
- [x] Every drag reaches the first and the last row of its scroll bar. Finding 1 failed this criterion. [Ticket 12](12-drag-a-one-cell-thumb-to-the-last-row.md) fixes it, and its live check shows the last row (`02fbc285`).
- [x] A drag past the window edges pins the scroll at the end.
- [x] The thumb and the marks follow File isolation, the Layout switch, and the resize.
- [x] The wheel works as before.
- [x] Notes on how readable the marks are in a crowded track are recorded for ticket 08.
- [x] The results, the terminal sizes, and the bbr commit are recorded under `## Completion` in this ticket.

## Agent notes for the human

An agent wrote these notes from the source and the README.
No agent ran bbr or sent a request to Bitbucket.

### Prepare

1. Check out the M30 commit in a clean checkout, and record it:

   ```sh
   git status --short
   git rev-parse HEAD
   ```

   `git status --short` must print nothing.
2. Build bbr:

   ```sh
   zig build -Doptimize=ReleaseFast
   ```

   The build writes the executable to `zig-out/bin/bbr`.
3. Record the source identity with `zig-out/bin/bbr --version`.
4. Run `zig-out/bin/bbr auth status`. It must exit with `0`.
   Add `--profile <name>` to every command if you do not use the default Profile.
5. Keep mouse input on.
   `[input.mouse].enabled` is `true` by default, so remove a `false` value from `config.toml` for this check.

### Set the terminal size

Most xterm-compatible terminals, such as Terminal.app and iTerm2, take a resize request:

```sh
printf '\e[8;30;120t'   # 30 rows, 120 columns
printf '\e[8;80;160t'   # 80 rows, 160 columns
tput lines
```

`tput lines` must print `30` or `80`.
If the terminal ignores the request, set the window size in the terminal settings.

### Open the PullRequest

```sh
zig-out/bin/bbr pr-webapp <PullRequest A>
```

The M28 benchmark uses the same Repository and PullRequest ID.

### Keys

| Work | Key |
| --- | --- |
| Switch the focus between the File Tree and the DiffPane | `Tab` |
| Open Buffer Search | `/` |
| Accept the Buffer Search query | `Enter` |
| Delete the whole Buffer Search query | `Ctrl-U` |
| Cancel the Buffer Search input | `Esc` |
| Next and previous Search Occurrence | `n` and `N` |
| Open Review Search | `g f` |
| Close Review Search | `Esc` |
| Isolate the File at the cursor, and end the isolation | `o` |
| Switch between the Unified and the SideBySide Layout | `s` |
| Start an inline Draft on a source Line | `i` |
| Save the Draft in the Composer | `Ctrl-S` or `Ctrl-D` |
| Open or close a resolved Thread disclosure | `Enter` on the disclosure row |
| Delete the Draft at the cursor | `D`, then confirm |
| Show the help Overlay | `?` |

A saved Draft stays local.
Do not press `X`, because `X` submits the review.
Use `D` only on your own test Drafts, not on a published Comment.

### What to look for

The DiffPane scroll bar is the right border of the DiffPane.
The thumb is the run of `┃` cells.
Each Scroll Mark is one glyph in a track cell:

| Glyph | Scroll Mark | Style off the thumb |
| --- | --- | --- |
| `◆` | Buffer Search hit | Accent color, bold |
| `✎` | Draft | Draft color, bold |
| `●` | Unresolved Thread | Renamed-status color, bold |
| `✓` | Resolved Thread | Added-status color, dim |
| `━` | File header | Border color |

A cell shows only its highest priority Scroll Mark, in the order of this table.
A Scroll Mark on a thumb cell keeps its glyph in the thumb style.
So a thumb can show `┃`, `◆`, and `●` cells together.

Per step:

- Step 2. Add each Draft with `i` on a source Line, type a short body, and save it.
  Each Draft gives a `✎` mark.
  A collapsed resolved Thread gives one `✓` mark on its disclosure row.
  `Enter` on that row opens the Thread, and its mark then covers the root ReviewCard and its Replies.
- Step 3. A press on a mark cell off the thumb jumps the scroll.
  The thumb then covers the pressed cell.
  The jump centers the pressed cell's first row when it can.
  One cell can hold many rows, so the item can be outside the visible rows.
  This is the SPEC design, not a failure.
  Move with `j` and `k` through the rows of the cell, and make sure that the item is there.
  A press that shows the item at once is out of scope for M30.
  Ticket 10 holds that request.
- Step 4. The mouse does nothing while the Buffer Search input is open.
  Press `Enter` to accept the query before you press a hit mark.
  A Search Occurrence inside a closed Fold has no hit mark.
- Step 5. The hit marks follow the DiffPane search highlights.
  To clear the query, press `/`, type the query, then press `Ctrl-U` in the same input.
  The source shows that an empty query in a later input falls back to the accepted query.
  That is a reading of the source, not a run.
  If the hit marks and the highlights stay after `/` and `Ctrl-U`, record it. Also record whether the highlights stay.
- Steps 6 to 8. The pointer column does not matter during a Scroll Drag.
  The drag follows the pointer row over the other Pane, the status, and outside the window.
- Step 9. The Review Search Results list scroll bar is the `│` thumb in the padding ring right of the list.
  It shows no Scroll Marks.
- Step 10. With an isolated File, the track shows only the rows of that File.
  Only one `━` File header mark shows.
- Step 12. Resize with the `printf` commands from a second shell, or with the window edge.
- Step 13. Scroll with the wheel over the Pane content.
  The wheel over a track does nothing, as before M30.
  This is by design, so it is not a failure.

### Record

Under `## Completion`, record the bbr commit from `git rev-parse HEAD`, the `--version` output, the terminal program, and both terminal sizes.
For ticket 08, record how readable the marks are in a crowded track.
Record whether the thumb style hides the mark kinds, and whether the `━` marks crowd the border.

## Comments

### 2026-11-02 review finding M30-3

The review found that a press on a Scroll Mark does not show the marked item on a long Buffer.
A model of the press offset shows 1.8 percent of a cell at 30 rows and 20,000 Buffer rows.
So the old step 3 and the first acceptance criterion asked for more than the design gives.
The SPEC lists "A press on a Scroll Mark that jumps to the item of the mark" under Out of Scope.
The brief asks only to compare each mark position with the real row of its item.
The runner kept the SPEC and narrowed step 3 and the first criterion to the mark position.
Ticket 10 records the jump to the item for triage.

## Completion

The runner ran the check on 2026-11-11 at the operator's request.
The operator made the two Drafts of step 2.

- bbr commit: `5ec0ed3`. `bbr --version`: `bbr 2026.11.10-0+g5ec0ed32d1ba`.
- Terminal: tmux 3.7 with mouse input on, at 120 × 30 and at 160 × 80.
  The runner sent SGR mouse events with `tmux send-keys -H` and read glyphs and styles with `tmux capture-pane -e`.
- State: a separate `XDG_STATE_HOME`, so the operator's database stayed unchanged.
- PullRequest A has about 111,700 Buffer rows, two local Drafts, one current unresolved Thread, and six outdated unresolved Threads.
  It has no resolved Thread. So the runner checked the `✓` mark on PullRequest B, which has 18 resolved inline Threads.

The runner did not use `j` and `k` alone to find an item in a cell. One cell holds up to about 4,500 rows.
It went to the item with Buffer Search, `]`, or `10j` steps instead, and read the thumb there.
The thumb covers the cell of every visible row. So the item is in the cell when the thumb sits on the mark cell.

### Results

| Step | 30 rows | 80 rows |
| --- | --- | --- |
| 3. `✎` mark, first and last cell | Pass | Pass |
| 3. `●` mark | Pass | Pass |
| 3. `━` mark, then `]` to the File header | Pass | Pass |
| 3. `✓` mark, PullRequest B | Pass | Pass |
| 4. Three `◆` marks for a query with 634 hits | Pass | Pass |
| 5. Clear the query | See finding 2 | See finding 2 |
| 6. Drag the DiffPane thumb from top to bottom | Partial, see finding 1 | Partial, see finding 1 |
| 7. Drag past the bottom and the top | Pass | Pass |
| 8. Drag the File Tree thumb | Partial, see finding 1 | Pass |
| 9. Drag the Review Search list thumb | Pass | Pass |
| 10. Isolate one File with `o` | Pass | Pass after a restart, see finding 4 |
| 11. SideBySide and back | Pass | Pass |
| 12. Resize during a drag | Pass, 30 to 40 rows and back | Pass, 80 to 60 rows and back |
| 13. Wheel | Pass | Pass |

Step 3: each press on a mark off the thumb moved the thumb over the pressed cell.
Step 4: after each press, `j` and then `n` went to a real hit, and the thumb stayed on the pressed cell.
Step 10: with an isolated File, the track showed one `━` mark and no other marks. A drag reached the last row of that File.
Step 13: three wheel notches moved the DiffPane and three notches back restored it. The wheel over the track did nothing.
The branch changes no production wheel code.

### Findings

1. A drag that stops on the last track cell does not reach the last row. This happens when the thumb is one cell long.
   `dragScrollBar` maps the pointer cell to the first row of that cell.
   On PullRequest A, one cell holds about 4,500 rows at 30 rows and about 1,500 rows at 80 rows.
   The last row comes only when the pointer goes past the track, onto the border or further.
   The 30-row File Tree shows the same behavior. A longer thumb, as in the 80-row File Tree and in an isolated File, reaches the last row.
   Ticket [12](12-drag-a-one-cell-thumb-to-the-last-row.md) fixes this finding.
   2026-11-16: Ticket 12 is resolved. `view.dragOffset` maps the pointer of every Scroll Drag through `view.thumbOffset`, the inverse of `view.thumb`. The check used a large local Review at 30 rows, with a one-cell DiffPane thumb. A drag to the last track cell now shows the last row.
2. No input clears an accepted Buffer Search query.
   `/`, `Ctrl-U`, and `Enter` repeat the accepted query. `Esc` and a motion keep the highlights.
   The hit marks follow the highlights in every case, as the SPEC asks.
   Only a query with no hits removes the marks and the highlights.
3. An outdated unresolved Thread in a collapsed Outdated group has no `●` mark.
   `scroll_marks.rowMarks` marks only a visible root ReviewCard and a resolved Thread disclosure.
   On PullRequest A, only the one current Thread has a `●` mark.
4. In the 80-row Session, a Review Search for `e` started File Enrichment of the Files.
   After that, a worker used 100 percent CPU for more than 25 minutes.
   A sample showed repeated `DisclosureBuild.buildBuffer`, `buildVisualRowsWithOptions`, and `SearchProjection.create` calls.
   During that time, `o` did not isolate a File. A restart cleared it.
   The 30-row Session did not show it. The runner did not check `main`.
5. `Ctrl-U` does not clear the Review Search input.

### 2026-11-16 operator decisions on findings 2 to 5

- Finding 2 is [ticket 01 of the M30 live check follow-up](../../m30-live-check-follow-up/issues/01-clear-an-accepted-buffer-search-query.md).
- Finding 3 is [ticket 13](13-mark-an-outdated-thread-in-a-collapsed-group.md).
- Finding 4 goes with the rebuild cascade fix, PullRequest https://github.com/stefanvonderkrone/bbr/pull/33 from `enrichment-rebuild-cascade`. It needs no ticket.
- Finding 5 is [ticket 02 of the M30 live check follow-up](../../m30-live-check-follow-up/issues/02-clear-the-review-search-input-with-ctrl-u.md).

### Where each finding goes

| Finding | Owner | State |
| --- | --- | --- |
| 1 | [Ticket 12](12-drag-a-one-cell-thumb-to-the-last-row.md) | Resolved in `02fbc285` |
| 2 | [Follow-up ticket 01](../../m30-live-check-follow-up/issues/01-clear-an-accepted-buffer-search-query.md) | Open, outside M30 |
| 3 | [Ticket 13](13-mark-an-outdated-thread-in-a-collapsed-group.md) | Open |
| 4 | [Review Search Batch memory ticket 04](../../review-search-batch-memory/issues/04-share-immutable-batch-chunks.md) | Open, outside M30. Not seen again on 2026-12-01, see the recheck below |
| 5 | [Follow-up ticket 02](../../m30-live-check-follow-up/issues/02-clear-the-review-search-input-with-ctrl-u.md) | Open, outside M30 |

The 2026-11-19 diagnosis in [Review Search Batch memory ticket 01](../../review-search-batch-memory/issues/01-find-why-review-search-holds-gigabytes.md) replaced the 2026-11-16 decision on finding 4.
Ticket 04 of that effort infers that the whole Batch copy of each accepted source scan explains finding 4.
Ticket 04 owns the fix and the criterion "Recheck M30 finding 4 at 80 rows".
Every criterion of this ticket is met, so the open findings do not block it.

### 2026-12-01 recheck of finding 4

An agent ran the Review Search scenario of finding 4 again on the M30 head.
Finding 4 did not come back. After each Review Search, bbr used no CPU time while it was idle.

Setup:

- bbr commit `f43c2b40`, ReleaseFast. `bbr --version`: `bbr 2026.11.28-0+gf43c2b40ef78`.
  This commit holds the rebuild cascade fix (`f6378a45`) and the cache update fix (`143ffe9c`). The 2026-11-11 run used `5ec0ed3`, which holds neither.
- `bbr local fb701b1 1836261` in this repository: 479 Files and 187,827 Buffer rows.
  This is the local Review of [Review Search Batch memory ticket 01](../../review-search-batch-memory/issues/01-find-why-review-search-holds-gigabytes.md). It needs no Credential.
- tmux 3.7 at 160 × 80, and `env -i` with an empty private `HOME` and private XDG directories.
  The agent ran a copy of the binary from a temporary directory.
- The machine had a load average of 19 on 18 cores from other work. This changes the wall time of the scan, not the idle CPU time.

Method:
The agent read the cumulative CPU time of the bbr process (`ps -o time`, all threads) and the RSS every 5 seconds.
Each window starts at the CPU time of the end of the window before it. The CPU time delta over a window is exact. The `%cpu` column of `ps` is a decaying average. So the agent used it only to see when the scan ended.

| Window | Wall time | CPU time used | RSS at the end |
| --- | --- | --- | --- |
| Idle after the load, before Review Search | 40 s | 0.00 s | 394 MB |
| Run 1: `g f`, then `e`, including the scan | 122 s | 11.98 s, all in the first 10 s | 7.6 GB |
| Run 1: `Enter` on the first result, then idle | 60 s | 0.25 s, the `Enter` build | 4.4 GB |
| Run 1: `o` twice, then idle | 40 s | 0.00 s | 4.9 GB |
| Run 2: query `ee` by mistake, including the scan | 31 s | 6.86 s, all in the first 10 s | 4.6 GB |
| Run 2: `Esc`, then idle | 60 s | 0.00 s | 3.6 GB |
| Run 3: `ctrl-k`, then `e`, including the scan | 45 s | 6.33 s, all in the first 10 s | 9.8 GB |
| Run 3: `Esc`, then idle | 61 s | 0.00 s | 8.6 GB |

Each scan used 6 to 12 seconds of CPU time within 10 seconds of wall time. Then the process used no CPU time.
Run 1 and run 3 showed `160576 matches · 234723 candidates`.
This is the same query result as in ticket 01, so the scan did the full work.
After run 1 and run 3, `o` isolated a File (`1/57`) at once. During finding 4, `o` did nothing.
The RSS was 3.6 to 9.8 GB after the scans.
This is likely the Batch memory of tickets 02 to 04 of that effort. The agent did not measure what the RSS holds.

Limits of this recheck:

- The 2026-11-11 run used PullRequest A on Bitbucket. This recheck used a local Review, because no agent may open the real PullRequest. A remote File Enrichment can differ.
- The longest window with no scan was 61 s.
  The run 1 scan window used all its CPU time in its first 10 s. So about 112 s of that window had no CPU time.
  The windows after the run 1 scan window sum to 297 s. With the 112 s, about 409 s passed after the first scan. All windows sum to 459 s.
  Finding 4 used 100 percent CPU from the scan on, so this time covers its start.

Result for [Review Search Batch memory ticket 04](../../review-search-batch-memory/issues/04-share-immutable-batch-chunks.md):
Its criterion "Recheck M30 finding 4 at 80 rows" asks for a recheck after the chunk change. That change does not exist yet.
This run shows that the head without that change also has no idle CPU after Review Search. This holds on the local Review.
So the whole Batch copy costs seconds of scan time here, not minutes. The inference in ticket 04 that the copy explains finding 4 is not confirmed.
The likely cause of finding 4 is the rebuild cascade that `f6378a45` fixed (inferred, not proved on PullRequest A).

### Notes for ticket 08

- On PullRequest A, almost every track cell has a File header.
  At 30 rows, `━` replaces the border in 22 of 25 cells. At 80 rows, it replaces the border in 67 of 76 cells.
  The right border reads as a column of `━`.
- The `━` mark is dim and not bold. So the bold `✎`, `●`, and `◆` marks stay easy to see in that column.
- A mark on the thumb takes the thumb style, so it keeps its glyph and loses its color.
  A one-cell thumb on a `━` cell shows a bold `━`, not `┃`. In a crowded track, the thumb is hard to find.
- A common query, such as `enum` with 775 hits, puts `◆` in every cell, and the other marks disappear.

