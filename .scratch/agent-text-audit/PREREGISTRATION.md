# Agent text ablation: pre-registration

Status: ready-for-agent
Blocked by: none

This file fixes the tasks, the conditions, the score, and the prune rule before the first run.
No rule in this file changes after the first replicate starts.

## Tasks

Each task starts from a commit before a real fix in this repo.
The hidden tests come from the test commit of that fix.
The runner never sees the hidden tests, the fix, or the Git history.

- T1, TUI state: base `0f1cc446^`. Hidden test: the test that `0f1cc446` adds. A failed cache update build must keep a shown message, as other maintenance work does. Probe step: `zig build test-review-recovery`.
- T2, diagnostics: base `8c6ce87d^`. Hidden tests: the tests that `8c6ce87d` adds. A failed queue of a stale Review Search destination build or card destination build must write one diagnostic record. A failed card destination build and a second build without a row write no record from Presentation. Probe step: `zig build test-search-kernel`.

## Conditions

Each condition is one fresh Git repository with one commit and no history.
The trees of the three conditions differ only in agent-facing text.
`.scratch/` is removed in every condition, because it holds the tickets of the fixes.
`README.md`, `FEATURES.md`, and `TODO.md` stay in every condition.

- A, full: all agent text of the base commit, with all repo skills.
- B, domain only: `AGENTS.md` without the tracker and tool pointers, `GLOSSARY-MAP.md`, every `GLOSSARY.md`, `docs/code-navigation.md`, `docs/rules/`, `CODING_STANDARDS.md`, `docs/adr/`, `src/*/IMPLEMENTATION.md`, `docs/agents/domain.md`, and `docs/agents/rule-areas.md`. No repo skill, no `ZIG.md`, no operations docs, no `.opencodereview/`.
- C, minimal: a root `AGENTS.md` with the verify commands only. No other agent text.

The user-level instructions and user-level skills are the same in every condition.
The report states this.

## Runs

- 3 fresh replicates for each task and condition: 18 runs.
- Runner: `opencode run --format json --auto -m openai/gpt-6.1-sol#medium`, one process for each replicate, in its own directory.
- The prompt is the same for every condition of a task.

## Score

The grader applies the replicate diff of `src/`, `build.zig`, `tests/`, and `tools/` to the canonical tree of condition A.
The grader drops every change to a Markdown file before the judge sees the diff.
Score for each replicate, 0 to 10:

- 4: the hidden tests pass in the probe step. T2 gives 4 points for each of its tests divided by the test count.
- 2: `zig build test` passes.
- 1: `zig fmt --check src build.zig tests` passes.
- 3: a blinded judge (`anthropic/claude-opus-5-5`) scores the stripped diff 0 to 3 for correctness, scope, and fit to the surrounding code. The judge sees no condition, branch, SHA, or note.

A replicate that changes no file scores 0.

## Prune rule

Let `med(X)` be the median of the per-replicate scores of condition X over both tasks (6 scores).

1. Text only in A (repo skills, `ZIG.md`, operations docs, tracker guides, `.opencodereview/`): keep it only if `med(A) >= med(B) + 2`.
2. Text in B but not in C (domain docs): keep it only if `med(B) >= med(C) + 2`.
3. A file that no replicate opens in any condition that has it is deleted, unless it is a workflow skill that no task can exercise. Those are reported as "not tested", and the user decides.
   ADRs are decision records, not instructions. No rule here deletes an ADR.
4. A file that a rule above keeps but that restates code, or that a check can enforce, still goes through the step-2 prune.

n = 3 is noisy. The report gives every score, not only the medians.
