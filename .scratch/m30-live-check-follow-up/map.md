# M30 live check follow-up

## Notes

This effort holds findings of the live M30 outside check that are outside the M30 scope.
The operator filed them on 2026-11-16.

| Ticket | Finding | File |
| --- | --- | --- |
| 01 | 2 | [01-clear-an-accepted-buffer-search-query.md](issues/01-clear-an-accepted-buffer-search-query.md) |
| 02 | 5 | [02-clear-the-review-search-input-with-ctrl-u.md](issues/02-clear-the-review-search-input-with-ctrl-u.md) |

## Decisions so far

- 2026-12-01 triage: tickets 01 and 02 are `ready-for-human`. Each ticket names the product question and a recommended answer.
- 2026-12-03. Ticket 01 adds `clear_buffer_search` through `g /` and the Command Palette without a current key change.
- 2026-12-03. Ticket 02 makes `ctrl-u` clear Review Search and keeps `ctrl-k` clear, `PageUp` up, and `PageDown`/`ctrl-d` down.
- 2026-12-03 review fix. The Command Palette title is "Clear Buffer Search". A config that binds `g` alone must unbind `clear_buffer_search`.
