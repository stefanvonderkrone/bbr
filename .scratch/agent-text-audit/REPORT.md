# Agent text audit and ablation: report

Status: ready-for-human
Blocked by: none

## Result

The pre-registered prune rule failed for both text sets, so the branch `agent-text-audit` deletes both.
The agent-facing text in scope went from about 603 KB to about 102 KB. The prune first cut it to about 51 KB, and the user then restored four skills.
`README.md`, `FEATURES.md`, `TODO.md`, and the ADRs were out of scope and stay.

## Scorecard

Two tasks, three conditions, three fresh replicates each. The runner was `openai/gpt-6.1-sol#medium` in a history-free repository for each replicate.
`scorecard.md` has every replicate. `results/` has the grades and the judge scores.

| Condition | Median score (with judge) | Median score (without judge, max 7) | Median minutes |
|---|---|---|---|
| A, full text | 10.0 | 7 | 9.8 |
| B, domain docs only | 9.0 | 7 | 7.1 |
| C, minimal `AGENTS.md` | 9.5 | 7 | 9.6 |

- 17 of 18 replicates passed every hidden test, `zig build test`, and `zig fmt`.
- T2-B-2 missed one of three retry sites. It is the only failure.
- Rule 1 (keep A-only text if A beats B by 2): failed.
- Rule 2 (keep B-only text if B beats C by 2): failed.
- Without the judge, the medians are equal. So the judge cannot change the result.

## The judge and the ground truth disagree

On T2, the judge gave A 3/3/3 and C 2/2/2.
It marked C down for `reportFailure(.buffer_build, .prepare, ...)` and for a record in the user path `jumpToSubmissionCard`.
The maintainer fix `223d851d` does both of these things on purpose.
So C matched the real fix, and the judge preferred a different convention that it read from the docs.
Treat the judge score as a weak signal.

## Which text the agents opened

The transcripts show the files that each replicate read with a tool.

- A and B replicates read about 10 to 12 doc files in every run, because `AGENTS.md` told them to. They read `CODING_STANDARDS.md`, three of the six `docs/rules/` docs, `GLOSSARY-MAP.md`, `docs/code-navigation.md`, `src/tui/IMPLEMENTATION.md`, and ADRs 0012 and 0014.
- A replicates loaded the repo `zig` skill in 6 of 6 runs, because of its description. No score changed.
- No replicate opened any of the 35 vendored skills, `ZIG.md`, the operations docs, `verify-bbr`, `open-code-review-delegate`, `skills/bbr`, `.opencodereview/rule.json`, or the `tui-paint`, `cli`, and `persist-and-bitbucket` rule docs.
- 35 vendored skills were byte-identical copies of the user-level install in `~/.agents/skills`. OpenCode shows only one copy of a skill name, so in A only 3 repo skills reached the system prompt.

## Leaks and confounds

- No replicate read the main repository, `.scratch/`, or Git history. Each repository had one commit.
- The user-level `AGENTS.md`, rules, and skills reached every condition. The user-level `bbr` skill loaded in one C replicate.
- `tests/convert_drops_test.py` read a script under `.scratch/`, so `zig build test` failed in every condition. The grader restored the script. The branch moves it into `tools/` and adds a check that no tool or test reads `.scratch/`.
- B and C also lost files that tests read (`skills/bbr/VERBS.md`, the `verify-bbr` script). The grader used the full tree, so this did not change a score.
- C also removed the `doc_symbols` step from `build.zig`, because the check needs the deleted rule docs. So the C trees differed from A in one build line, not only in text.
- In B and C, `zig build test` also failed on the tests that read `skills/bbr/VERBS.md` and the `verify-bbr` script. T2-C-3 shows this.
- Only macOS ran the tests. The Linux CI targets did not run.
- The tasks touch only the TUI state and diagnostics areas. A ceiling effect is likely, and n = 3 is noisy.

## What the branch changes

- Step 1: `classify-zig.md`, `classify-rules.md`, and `classify-domain.md` classify each claim. `inventory-before.tsv` and `inventory-after.tsv` give the sizes.
- Step 2, checks added before the prune: Presentation import ban, reason comments on `withErrorOrigin` overrides, caller allowlists for `projectRanges` and `enrichment.hold`, a source-scan allocation ban, the `.hunk_line` ban, named `error.Canceled` prongs, required `cell_metrics` in benchmarks, inclusive read limits, full commit pins in `build.zig.zon`, explicit test imports, a test that `rule.json` matches its generator, and code-name checks for the docs that remain.
- Step 2 also fixed the live violations that these checks found: four benchmark builds, five read limits, three override comments, and stale names in the glossaries.
- Step 4, from the T2-B-2 failure: `tools/check_diagnostics.py` now rejects a catch prong that passes `.out_of_memory` to a helper without a record.
- The checks now carry the reason and the fix in their failure messages, because the rule docs are gone.
- `AGENTS.md` keeps the verify commands, the tracker states, and the ADR pointer. A first draft also kept five judgment lines from `CODING_STANDARDS.md`. That text failed rule 2, so the branch removes them too.

## Stale product docs (out of scope, not changed)

- `FEATURES.md`: M15, M17, M21, and M26 are done in `TODO.md` but unchecked. M20 is missing. It lists "decline" as a non-feature, but `bbr api decline-pull-request` exists.
- `README.md`: the status says "M19 complete". It still says "once code lands" and "tree-sitter post-MVP".

## Open decisions

- The pitfalls of ZIG.md now live in the zig skill references, at the user's request.

- The user restored `.agents/skills/zig` and `.agents/skills/open-code-review-delegate` after the prune. The `ocr-review` agent in `opencode.jsonc` loads `open-code-review-delegate`, and no task exercised that agent. A replicates loaded `zig` in 6 of 6 runs, and two tasks cannot show that it is useless. Both skills are an override of rule 1.

- `.agents/skills/code-review`, `implement`, and `implement-spec` are local workflow skills that no task could exercise. The user kept them. They are untested, and they are stricter than the user-level copies.
- The user restored the `verify-bbr` skill after the prune. The prune had kept only its script, which a test reads. No task drove the TUI, so the eval could not test the skill.
- The arena note: `retain_with_limit` returning false leaves the arena usable, but `src/tui/session.zig:117` treats it as `OutOfMemory`. The behavior did not change.
