# 18: Decide Injection for Dockerfile, Make, and Rust

Status: resolved
Blocked by: none
Spec: [M27 spec](../SPEC.md)

## Problem

The SPEC section "Injection" gives an injection query only to Markdown, inline Markdown, HTML, and PHP.
nvim-treesitter has more Injection hosts.
The machine comparison in ticket 13 found the largest role differences in three of them.

| File | Neovim Injection | Bytes with another role | Example |
| --- | --- | --- | --- |
| `Dockerfile` | Bash in each `RUN` command | 2686 | line 14 `now="$(date '+%s')"` |
| `Makefile` | Bash in recipes and in `$(shell ...)` | 5910 | line 19 `$(shell sh -c './mkreleasehdr.sh')` |
| `main.rs` | Rust in macro token trees, JSON in `json!` | 258 | line 133 `messages::stderr_path(haystack.path())` |

bbr shows this text in the default foreground or with the host roles.
A reviewer reads shell code in Dockerfiles and Makefiles often.
Rust macros such as `format!` and `assert!` hold much code.

The SPEC decided this scope, so the difference is not a defect.
The operator must decide whether bbr adds these hosts.

## Options

1. Add the Bash Injection to Dockerfile and Make, and the Rust self-Injection to Rust.
   Each needs the host injection query from nvim-treesitter and a test.
2. Keep the SPEC scope.

## Acceptance criteria

- [x] The operator chose an option, and this ticket records the choice with the date.

## Decision

On 2026-12-10, the operator chose option 1: add the Injections in M27.

## Completion

- `tools/vendor_grammar.py --injections` vendored the injection queries of `dockerfile`, `make`, and `rust` at the pinned nvim-treesitter commit.
- The adaptation removed the patterns for `comment` and `regex`. Bash, Rust, JSON, HTML, and XML are BuiltInGrammars, so no new Grammar was needed.
- The test "M27 injection Dockerfile, Make, and Rust inject Bash, Rust, and JSON as nvim-treesitter does" failed before the change.
- The SPEC section "Injection" and the README list the new hosts.
- After the change, bbr and Neovim inject the same regions.
  The rerun still shows 5131 bytes in Bash and 32 bytes in JSON with another role.
- These bytes come from the queries, not from the Injections.
  Bash and JSON are M13 Grammars, so bbr uses their upstream queries.
- Proof: with `BBR_QUERY_OVERRIDE`, Neovim used the same M13 upstream queries.
  Then no Bash or JSON byte differed. See `diff-m13-queries.tsv`.
- A highlight of a 4016-line Rust File with 108 macros took 0.044 s with the Injection and 0.04 s without it.
