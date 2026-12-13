# 21: Build a cell-by-cell colour comparison with Neovim

Status: ready-for-agent
Type: task
Blocked by: none
Spec: [M27 spec](../SPEC.md)

## Problem

Ticket 13 compared bbr with Neovim by role. bbr has 10 roles, so many Neovim Captures fold into one bbr role, and the role diff counts them as the same.
The side-by-side images in ticket 13 still show visible differences:

- Builtins such as `@bitCast`, `min`, and `enumerate` are blue in bbr and peach in Neovim.
- Booleans and `None` are yellow in bbr and peach in Neovim.
- Zig struct fields are teal in bbr and white in Neovim.
- Python keyword arguments are plain in bbr and peach in Neovim. Python docstrings are green in bbr and teal in Neovim.
- Bash in a Dockerfile `RUN` line is mostly plain in bbr. bbr uses the upstream Bash query of M13, and Neovim uses the nvim-treesitter query.
- 5 role colours of the Catppuccin Theme differ from catppuccin/nvim (ticket 20).

A reviewer sees colours, not roles. The check must compare what the terminal draws.

## Approach

1. Reproduce the operator's Neovim colour setup in a separate profile (`NVIM_APPNAME`), never in the operator's own configuration.
   On 2026-12-11 the setup was: colorscheme `catppuccin-mocha`, catppuccin/nvim `edefef77`, `termguicolors` on, italic comments and italic conditionals.
   The background colour is out of scope.
2. Use nvim-treesitter at the commit that `vendors/tree-sitter/manifest.zig.zon` pins (`a2f69447`), and parsers built from the vendored sources. So the diff shows only bbr differences, not upstream drift.
3. Draw the same File at the same terminal size in bbr and in Neovim, and capture each screen with its escape sequences (for example tmux `capture-pane -e`).
   Set Neovim `tabstop=4`, `nowrap`, `nonumber`, and `signcolumn=no`. bbr draws a tab 4 cells wide.
4. Parse the SGR sequences into one record per code cell: foreground colour, bold, italic, and underline. Map the cells of both sides by text line and column.
   Leave out the gutter, the borders, the status lines, and every background colour.
5. Report the differing cells per File, grouped by the Neovim highlight group and the bbr role of the cell.
6. Keep the tool in `tools/`, so a later Grammar or Theme change can run it again. It changes nothing in bbr.

## Acceptance criteria

- [ ] A tool draws a File in both programs and reports the differing cells by highlight group and role.
- [ ] It runs on the ticket 13 Files: `Key.zig`, `codevember-3.html`, `README.md`, `about.php`, `Dockerfile`, `Makefile`, and `textwrap.py`.
- [ ] Its report for these Files is recorded in this ticket, and it feeds tickets 22 and 23.
- [ ] A test covers the SGR parser and the cell mapping.

## Comments

This ticket replaces ticket 20.
On 2026-12-11 the operator split the old ticket 21 into this ticket (the tool), ticket 22 (roles and Theme), and ticket 23 (queries of the M13 Grammars).
It lands after M27.
