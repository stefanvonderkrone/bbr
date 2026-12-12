# 22: Add roles and Theme colours from the Neovim comparison

Status: needs-triage
Type: task
Blocked by: 21
Spec: [M27 spec](../SPEC.md)

## Problem

bbr has 10 roles, so many Neovim Captures share one bbr role and one colour.
The side-by-side images of ticket 13 show builtins, booleans, Zig struct fields, Python keyword arguments, and Python docstrings in other colours than Neovim.
5 role colours of the Catppuccin Theme also differ from catppuccin/nvim.

## Proposal

- Add a role only where the report of ticket 21 proves a difference.
- Change the role colours of the Catppuccin Themes to the catppuccin/nvim colours.
- Give each role a style, so comments and conditionals can be italic. `Theme.captureColor` returns only a colour today.
- Give each new role a value in all 11 Themes. A Theme without a fitting colour uses its nearest existing slot.
- Amend ADR 0017, which says that M27 adds no Theme colour.

## Acceptance criteria

- [ ] The ticket 21 tool reports no difference that comes from a missing role or a Theme colour, or each one has a recorded reason.
- [ ] Tests guard each new role and each changed colour.
- [ ] ADR 0017 records the change.
