# 20: Match catppuccin/nvim colours in the Catppuccin Themes

Status: wontfix
Type: task
Blocked by: none
Spec: [M27 spec](../SPEC.md)

## Problem

The operator compared bbr with Neovim side by side on 2026-12-10.
Neovim used catppuccin/nvim at commit `edefef779ab08ce1a4a404713e3012b0d202bd35` with the `mocha` flavour.
The roles of bbr match Neovim, but 5 of the 10 coloured roles have another colour.

`Capture.init` in `src/highlight/highlighter.zig` maps each Capture to a role.
The Theme in `src/tui/theme.zig` maps each role to a colour.
`fixedTheme` builds the four Catppuccin Themes from 11 palette slots.
It has no slot for peach or lavender, so constants and types share yellow.

| Role | bbr colour | catppuccin/nvim group | catppuccin/nvim colour | Same |
| --- | --- | --- | --- | --- |
| comment | `7f84a2` | `@comment` | `9399b2` overlay2, italic | no |
| string | `a6e3a1` | `@string` | `a6e3a1` green | yes |
| keyword | `cba6f7` | `@keyword` | `cba6f7` mauve | yes |
| function | `89b4fa` | `@function` | `89b4fa` blue | yes |
| type | `f9e2af` | `@type` | `f9e2af` yellow | yes |
| constant | `f9e2af` | `@constant` | `fab387` peach | no |
| variable | `cdd6f4` | `@variable` | `cdd6f4` text | yes |
| property | `94e2d5` | `@property` | `b4befe` lavender | no |
| punctuation | `7f84a2` | `@punctuation.delimiter` | `9399b2` overlay2 | no |
| tag | `f38ba8` | `@tag` | `89b4fa` blue | no |

The bbr value `7f84a2` is not in the Mocha palette. The overlay1 value is `7f849c`.

Some Captures share one bbr role but have their own colour in catppuccin/nvim.
Examples are `@operator` (sky), `@tag.attribute` (yellow), `@tag.delimiter` (teal), `@function.builtin` (peach), and `@type.builtin` (mauve).
A role colour change cannot fix these. Only new roles can.

## Options

1. Add peach and lavender slots, and give the five roles the colours of catppuccin/nvim.
2. Option 1, and add roles such as `operator`, `tag_attribute`, and `tag_delimiter`.
3. Keep the current colours.

## Acceptance criteria

- [x] The operator chose an option, and this ticket records the choice with the date.
- [ ] `fixedTheme` has peach and lavender slots for each Catppuccin flavour.
- [ ] constant, property, tag, comment, and punctuation use the catppuccin/nvim colours in the table.
- [ ] A test checks the colour of each of the five roles in the Mocha Theme.

## Decision

On 2026-12-10 the operator chose option 1.
It lands as a small PR after M27, not in M27.
New roles (option 2) are out of scope for this ticket.

On 2026-12-11 the operator chose a cell-by-cell comparison of the escape sequences instead. [Ticket 21](21-match-the-neovim-colours-cell-by-cell.md) replaces this ticket.
