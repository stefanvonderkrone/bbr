# 18: Decide Injection for Dockerfile, Make, and Rust

Status: needs-triage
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

- [ ] The operator chose an option, and this ticket records the choice with the date.
