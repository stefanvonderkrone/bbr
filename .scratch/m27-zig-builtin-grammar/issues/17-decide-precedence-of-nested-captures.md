# 17: Decide the precedence of nested Captures

Status: resolved
Blocked by: none
Spec: [M27 spec](../SPEC.md)

## Problem

The SPEC section "Precedence" says that nvim-treesitter and bbr both give a later pattern precedence over an earlier pattern.
That is true only when two Captures cover the same node.
For nested nodes, the two programs disagree.

Neovim highlights from `iter_captures`.
At equal priority in one tree, the extmark that Neovim sets later wins.
Captures come in document order, so a Capture on a nested node usually wins over a Capture on its parent.
bbr compares the pattern index first, so a parent Capture from a later pattern wins over the nested Capture.

The machine comparison in ticket 13 found these differences.
Each one comes from this cause.

| File | Line | bbr role | Neovim Capture | Parent Capture in bbr |
| --- | --- | --- | --- | --- |
| `ListenerListASTTransformation.groovy` | 69, 70 | function | `string`, `constant`, `variable`, `punctuation.*` | `(annotation) @function.macro` |
| `ParsableCommand.swift` | 149, 150 | keyword, function | `variable`, `punctuation.*` | `(directive) @keyword.directive`, `(availability_condition) @function.macro` |
| `textwrap.py` | 432 | string | `variable` | `(string) @string` over the f-string interpolation |
| `vector.sql` | 163 | type | `keyword` | `(double) @type.builtin` over `keyword_precision` |
| `adlist.c` | 37, 67 | variable, type | `operator`, `keyword.type` | `(pointer_declarator) @variable.parameter`, `(type_descriptor) @type` |
| `db.h`, `catch_approx.cpp` | 37, 59, 38, 81 | variable, function | `operator` | `(reference_declarator) @variable.parameter`, `(operator_name) @function` |
| `codevember-3.html` | 1 | constant | `tag.delimiter` | `(doctype) @constant` |

The Groovy and Python cases change a role that a reviewer needs.
An annotation argument string shows the function color.
The code in an f-string interpolation shows the string color.

## Options

1. Match Neovim. At equal priority and depth, the Capture whose node starts later wins, then the smaller node, then the later pattern.
2. Keep the current order, and correct the SPEC section "Precedence".

## Acceptance criteria

- [x] The operator chose an option, and this ticket records the choice with the date.
- [x] With option 1, the comparison in `neovim-compare/` shows no difference of this kind.
- [x] With option 2, the SPEC section "Precedence" names the nested case.

## Decision

On 2026-12-10, the operator chose option 1: match Neovim.

## Completion

- `higherPrecedence` in `src/highlight/tree_sitter_highlighter.zig` now compares priority, then depth, then the node start, then the node end, then the pattern, then the match order.
- A later node start wins. At the same start, the smaller node wins, so a child wins over its parent.
- This follows the order of `iter_captures` in `vim/treesitter/highlighter.lua`.
- `CaptureInterval` keeps the node range from before the clip to an Injection range.
- The test "M27 precedence a nested Capture wins over a later pattern on its parent, as in Neovim" uses real lines from Groovy, Python, C, and SQL.
  It failed before the fix. The C case also failed with only the node start rule.
- The SPEC section "Precedence" states the new order.
- The rerun of the comparison in `neovim-compare/` shows 0 bytes of this kind.
