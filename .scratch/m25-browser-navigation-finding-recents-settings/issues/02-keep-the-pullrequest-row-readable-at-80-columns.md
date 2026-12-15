# 02: Keep the PullRequest row readable at 80 columns

Status: needs-triage
Blocked by: 01

## Finding

The agent found this during a rerun of the live M24 outside check, M24 ticket 07, on 2026-12-15 at commit `c870b0e9`.
The terminal had 80 columns.

Many PullRequest rows in the Browser show only the id, for example `#12`.
The title, the author, the update date, the Branches, and the participant counts are all gone.
Other rows in the same list show a cut title, for example `#13 Up… Jane Doe  2026-12-15  renovate/deps → main  ✓1 ✗0`.

Suspected cause, not proved: when the full row does not fit, the row drops every field after the id instead of cutting the long fields.
Long Branch names make a row too wide.

## Steps

1. Use a terminal with 80 columns.
2. Run `bbr` outside Git.
3. Expand a Repository that has PullRequests with long Branch names.

## What to do

The M25 PullRequest view from [ticket 01](01-rework-the-browser-into-repository-and-pullrequest-views.md) replaces this row.
Its row layout must keep the id and the title visible at 80 columns.
Cut the Branch names and the title first, and drop the other fields only when they still do not fit.
Add a render test at 80 columns with a long Branch name.

## Comments

### Partial fix in the M24 PR on 2026-12-15

Commit `1a081249` keeps the id and the title visible in the current Browser row.
When the right facts would leave the title fewer than 8 cells, the row drops the right facts and gives their cells to the title.
The test "M24 browser a PullRequest row keeps its title when a long Branch does not fit at 80 columns" covers it.

Still open for the M25 PullRequest view: cut the Branch names first, so that the author, the date, and the participant counts stay visible.
