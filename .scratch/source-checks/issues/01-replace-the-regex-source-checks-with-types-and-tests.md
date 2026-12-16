# 01: Replace the regex source checks with types and tests

Status: needs-triage
Blocked by: none

## Problem

The operator's rule is: types and tests carry a code rule. A check that matches source lines by a regular expression or by a name is not allowed.

Main still has many tools under `tools/` that read Zig source as text and match lines or names. M24 and M28 deleted their own checks of this kind. The checks on main stayed, because those milestones did not own them.

A line check breaks when the code changes its spelling, and it passes code that breaks the rule in another spelling. It also needs a baseline file or an allowlist when the code has a valid exception.

## Candidates

These tools read source text and use `re` or `tools/zig_facts.py`. Each one needs a verdict.

- `check_action_errors.py`
- `check_benchmark_metrics.py`
- `check_box_glyphs.py`
- `check_diagnostics.py`, with `diagnostic_catch_baseline.txt` and `diagnostic_record_baseline.txt`
- `check_doc_symbols.py`, with `doc_symbols_allowlist.txt`
- `check_error_comparisons.py`
- `check_navigation_fields.py`
- `check_read_limits.py`
- `check_row_scans.py`, with `row_scan_baseline.txt`
- `check_scratch_paths.py`
- `check_search_index.py`
- `check_session_ownership.py`
- `check_stdio_writers.py`
- `check_task_spawns.py`
- `check_test_cache_home.py`
- `check_test_reach.py`
- `check_tui_boundaries.py`
- `check_xdg_reads.py`

These tools check data or build output, not source lines. They stay out of scope unless the audit finds a line match on Zig source:
`check_agent_docs.py`, `check_benchmark_builds.py`, `check_live_run_denial.py`, `check_dependency_pins.py`, `check_grammar_library_delivery.py`, `check_guard_mutations.py`, `check_review_rules.py`, `check_vendored_grammars.py`.

## What to build

1. For each candidate, write down the rule it protects and how it finds a break.
2. Give each candidate one verdict. Try the verdicts in this order, and take the first one that can carry the rule:
   - **Type:** a type, an API boundary, or a private field makes the break impossible to compile. Then delete the check.
   - **Test:** a behavior test or a guard mutation in `tools/check_guard_mutations.py` proves the rule. Then delete the check.
   - **AST check:** only when a type and a test cannot carry the rule. Rewrite the check on the syntax facts of `tools/zig_facts.zig`, which parses with `std.zig.Ast`. Drop `re` and `source_lines.py` from it. Say why a type and a test cannot carry the rule. An AST check sees syntax only. It does not know types, follow imports, or run comptime, so an alias can still pass it.
   - **Delete:** the rule no longer matters, or the compiler already enforces it.
   - **Keep:** the tool does not match source lines after all. Say why.
3. Split the work into one ticket per tool or per group of tools, so that each change gets its own review.
4. Remove each deleted tool from `.github/workflows/ci.yml` and `build.zig`, with its test and its baseline or allowlist file.

## Check

- The audit table lists every candidate with its rule and its verdict.
- Each replacement test fails when the rule breaks, and the ticket shows that failure.
- No remaining check matches Zig source with `re` or `source_lines.py`.
- `zig build test`, `zig fmt --check src build.zig tests`, and `python3 tools/check_agent_docs.py` pass.
