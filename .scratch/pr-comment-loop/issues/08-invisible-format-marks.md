# Decide on the invisible marks that the text output keeps

Status: needs-triage
Blocked by: none

## Problem

Ticket 07 makes the text output of `bbr api` delete control sequences, control bytes, and bidi controls (U+202A to U+202E and U+2066 to U+2069). Some other invisible marks still reach the terminal:

- LRM U+200E and RLM U+200F change the direction of the text next to them.
- ALM U+061C does the same for Arabic text.
- LINE SEPARATOR U+2028 and PARAGRAPH SEPARATOR U+2029 can break a line in some terminals.

So a Task, a Comment, or a title can still reorder or split what the reader sees.

## Proposal

Delete these marks in the shared formatter in `src/api/output.zig`, as it deletes the bidi controls. A block can keep U+2028 and U+2029 as a line break, or delete them.

## Open questions

- Must a block keep U+2028 and U+2029, or delete them?
- Hunk does not handle these marks. Is a second difference from hunk acceptable?
- Must other format characters go too, such as the zero-width space U+200B?

## Acceptance criteria

- [ ] A test checks each mark in a one-line field and in a block.
- [ ] Each test fails before the change.
- [ ] `zig build test` passes.
