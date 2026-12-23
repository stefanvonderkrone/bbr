# 04: Show images in tmux with Unicode placeholders

Status: ready-for-agent
Blocked by: 02
Spec: [M34 spec](../SPEC.md)

## What to build

In tmux, bbr writes kitty Unicode placeholder cells, because a direct placement draws in another pane.
It does this only when `allow-passthrough` is on. In every other case it shows the text fallback.

## Notes

- tmux returns no graphics reply, so bbr must ask tmux itself. A candidate is `tmux display-message -p` with the `allow-passthrough` option and `client_termtype`, which can name the outer terminal. Prove the formats with a private tmux server in a test, or record that they do not work.
- `TMUX` wins over `HERDR_ENV`, as the M32 detection rule says.
- The prototype commit `8dec106` holds the working cell form.

## Acceptance criteria

- [ ] bbr shows the text fallback, never empty rows, when `allow-passthrough` is off, when the query fails, and when tmux hides the outer terminal or the outer terminal has no placeholders.
- [ ] The query has a time limit, runs outside the paint path, and passes no Comment text to a process.
- [ ] Each kitty sequence and each chunk has its own passthrough wrapper with doubled `ESC` bytes and `q=2`.
- [ ] A placeholder cell carries its row, column, and id-byte diacritics only on the first cell of each image row.
- [ ] bbr deletes only its own images by id. In tmux it never sends a delete for all images, also not through vaxis.
- [ ] Image ids are unlikely to match the ids of another program in the same terminal.
- [ ] Tests read the exact bytes and cells for a scroll, a crop at each edge, an Overlay, and a resize.
- [ ] The link and the state behave as in ticket 02.
