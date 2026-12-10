# Add a symbol outline command for large Zig files

Status: needs-triage
Blocked by: none

## Problem

Agents read large source files again and again to find one declaration. A 30-day retro of agent sessions found many such reads. Its counts come from a private session store, so this repo cannot verify them:

- `src/tui/presentation.zig` had 784 reads in 90 sessions. The file now has over 40,000 lines.
- `src/bitbucket/client.zig` had 271 reads. The file now has over 6,000 lines.

`docs/code-navigation.md` names the owner file for each kind of work. It links the code entry points table of `src/tui/IMPLEMENTATION.md`. That table maps each responsibility of `presentation.zig` to its owner. But it gives no symbol and no line. So an agent reads the file in slices or greps it many times. The command adds a symbol and line lookup inside one file.

Repeated reads show the lookup cost. They do not prove that every read was unnecessary.

## Proposal

Add a small read-only command that prints a symbol outline of a Zig file from the current checkout. Triage decides the command name and its location: `tools/`, a build step, or a `bbr` dev subcommand. Follow the rules of the chosen location: `docs/rules/build-and-checks.md` for `tools/` and the build, `docs/rules/cli.md` for `bbr`.

- Scope: only container-level declarations. These are top-level declarations, members of nested containers, and `test` blocks. Function-local `const` and `var` declarations are not listed.
- Input: a file path, and optionally a name pattern.
- Output for each match: the declaration kind, the name, the container path, and the line range. The kinds are `fn`, `const`, `var`, `struct`, `union`, `enum`, and `test`. An example container path is `Published.jumpToFileHeader`.
- Optional: the tests in the same file that name the symbol, and a short source excerpt with a line limit.
- The command computes the outline from the source each time. It writes no line-number document that can go stale.
- `zig_files` in `tools/source_lines.py` removes all comments, so it cannot find a doc comment. A Python tool needs its own doc comment scan. Zig's own parser, `std.zig.Ast`, is an alternative.

## Acceptance criteria

- [ ] For a small fixture file, the command prints the kind, name, container path, and line range of each declaration.
- [ ] For the fixture file, a name pattern limits the output to the matching declarations.
- [ ] In the fixture file, a declaration's line range starts at its doc comment. It ends at its closing brace or semicolon.
- [ ] The full outline of `src/tui/presentation.zig` has at most 5% of the lines of the file. It lists no function-local declaration. This is a manual check, not a test.
- [ ] `docs/code-navigation.md` points to the command for large files.
- [ ] The fixture tests are in `tests/outline_test.py`, or in a Zig test if the command is Zig code. `zig build test` runs them and passes.
