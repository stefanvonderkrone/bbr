# Draw tabs with a width of 4

Status: resolved
Blocked by: none
Spec: [M27 spec](../SPEC.md)

## Problem

Diff lines lose tab indentation because the display path passes source tabs directly to vaxis.
The terminal cell metrics measure each tab as a zero-width control character.
Wrapping and search paint also use that raw width.
The Configuration has no tab width setting.

`origin/main` has the same bug at commit `2850272c555257f5757fc08da52e2d13c3c23e3c`.
Its `src/tui/render.zig` passes raw decoration runs to `win.print` at lines 855 to 859.
Its `src/tui/frame.zig` measures source tabs without a column at line 552.
Its diff search paint uses raw widths at `src/tui/render.zig` lines 197 to 198.
The branch changes to `src/tui` did not cause this bug.

## Acceptance criteria

- [x] Diff tabs use four-column tab stops from the start of the source line.
- [x] One diff-text helper owns tab measurement and display expansion.
- [x] Unified and side-by-side diff lines paint their indentation.
- [x] Wrapped rows keep logical tab stops and original source byte boundaries.
- [x] Syntax spans and search ranges keep the correct cells after a tab.
- [x] Search paint for a clipped tab cannot cross the side-by-side divider.
- [x] Source Lines, Selection text, and Comment anchors keep their original bytes and line numbers.
- [x] Headless cell tests fail before the fix and pass after the fix.
- [x] The full test suite, format check, and agent document check pass.
- [x] A ReleaseSafe build shows the indentation in tmux with private XDG directories.

## Completion

`src/tui/diff_text.zig` owns the four-column rule.
Wrapping uses its measurements.
Painting expands clipped decoration runs after their source byte ranges determine their styles.
Diff search paint uses the same tab-aware cell widths.
Global CellMetrics and the source model stay unchanged.
Wrapping now carries tab columns into paint, with a metric-call test that bounds long-line work.

The new headless tests cover both diff layouts, syntax spans, search paint, and wrapped source byte boundaries.
The first test expected a space but found `x` before the fix.
The search test expected `n` but found `l`.
The failing run exited with code 1 and reported 2067 of 2069 tests passed.
Another headless test covers a four-cell tab in a two-cell side body.
Before the clipping fix, its divider check failed with `expected .default, found .rgb`.
That run exited with code 1 and reported 2070 of 2071 tests passed.

The ReleaseSafe artifact ran against a temporary Git repository with this source line.

```text
\t\t<div class="about__section">
```

The tmux capture showed these source cells before and after the fix.

```text
Before:          1 <div class="about__section">
After:           1         <div class="about__section">
```

The source kept both tab bytes.
The capture placed `<div` eight cells farther right.
The side-by-side capture also showed eight indentation cells.
The tmux server stopped after the check.
The run used private config, data, state, and cache directories.

Verification used `zig build test`.
The final full test run exited with code 0.
It also used `zig fmt --check src build.zig tests` and `python3 tools/check_agent_docs.py`.
The artifact build used `zig build -Doptimize=ReleaseSafe` on native aarch64-macos.
The test import check used `zig build zig-facts` and `python3 tools/check_test_reach.py .`.

The diff cursor and Selection use rows, not character columns.
Cursor restoration and wrapping keep source byte offsets.
Comment anchors keep source line numbers.
Review-body tab handling and source-search previews remain outside this diff-paint change.
