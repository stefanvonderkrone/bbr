# 21: Match the Neovim colours cell by cell

Status: needs-triage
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

1. Read the operator's Neovim colour setup and reproduce it in a separate profile (`NVIM_APPNAME`), never in the operator's own configuration.
   On 2026-12-11 the setup was: colorscheme `catppuccin-mocha`, catppuccin/nvim `edefef77`, `termguicolors` on, italic comments and italic conditionals.
   The background colour is out of scope, so `transparent_background` does not matter.
   The operator's nvim-treesitter is at `a7250f67`. The M27 manifest pins `a2f69447`. Triage decides which commit the comparison uses.
2. Draw the same File at the same terminal size in bbr and in Neovim, and capture each screen with its escape sequences (for example tmux `capture-pane -e`).
3. Parse the SGR sequences into one record per code cell: foreground colour, bold, italic, and underline.
   Compare only the code cells. Leave out the gutter, the borders, the status lines, and every background colour.
4. Report the differences per File, grouped by the Neovim highlight group of the cell and the bbr role of the cell.
5. Remove each difference in the layer that causes it:
   - Capture to role: add roles where one bbr role holds Captures with different colours.
   - Role to colour: the Theme colours, as in ticket 20.
   - Queries: adapt the nvim-treesitter queries for the M13 Grammars (for example Bash, CSS, and JSON).
6. Keep the comparison as a repeatable tool, so a later Grammar or Theme change can run it again.

## Acceptance criteria

- [ ] A tool draws a File in both programs and reports the differing cells by highlight group and role.
- [ ] It runs on the ticket 13 Files: `Key.zig`, `codevember-3.html`, `README.md`, `about.php`, `Dockerfile`, `Makefile`, and `textwrap.py`.
- [ ] Each File has 0 differing code cells, or each remaining difference has a recorded reason.
- [ ] Tests guard the new roles and colours.

## Comments

This ticket replaces ticket 20. Ticket 20 changes 5 role colours only, and this ticket covers them.
It lands after M27.
