# Check inline-code paths and heading anchors in agent docs

Status: needs-triage
Blocked by: none

## Problem

`tools/check_agent_docs.py` checks the Markdown links in the agent docs and reports a target file that does not exist. Two kinds of reference stay unchecked:

- **Paths in inline code.** `prose()` removes inline code before the link check, so a path such as `src/tui/presentation.zig` is never checked. Most file references in bbr are inline code. The area docs in `docs/rules/*.md` and `CODING_STANDARDS.md` name many source and test files. A renamed or deleted file leaves a dead path, and the check still passes.
- **Heading anchors.** The check reads only the file part of a link and ignores `#anchor`. A renamed heading leaves a dead anchor, and the check still passes.

This ticket prevents future drift. An agent session retro found this kind of drift in another repo. There, a skill still named a file that no longer existed.

## Proposal

- In the documents that the check already reads, also check each inline-code span that is a repo-relative path. A path counts when it has a file extension and starts with a known prefix. The prefixes are `src/`, `tests/`, `tools/`, `docs/`, `skills/`, `.agents/skills/`, and `.scratch/`. A root file such as `CODING_STANDARDS.md` or `GLOSSARY-MAP.md` also counts. Triage decides the exact pattern and if glob patterns such as `src/**/GLOSSARY.md` are skipped.
- For each link with `#anchor` to a Markdown file, check that the target file has a heading with that anchor. Use the GitHub anchor rules: lower case, and spaces become `-`. Punctuation is removed, but `-` and `_` stay. Triage decides if a same-file link such as `#entry-points` is also checked. The current check skips it, because its path is empty.
- Keep fenced code blocks excluded, as they are today.
- Triage decides if `skills/bbr/*.md` and the other `docs/*.md` files join the checked documents.
- The inline-path check skips `.scratch/` by default. Tickets name planned and example files that do not exist yet, this ticket too. Triage can add a way for a ticket to mark a planned path instead.

## Acceptance criteria

- [ ] A missing file in an inline-code path such as `src/missing.zig` fails the check, with the document and the line number.
- [ ] A link to a missing heading fails the check. The error names the document, the line, and the anchor.
- [ ] Paths inside fenced code blocks are still not checked.
- [ ] The current agent docs outside `.scratch/` pass.
- [ ] `tests/check_agent_docs_test.py` covers a missing inline path, a missing anchor, an existing anchor, and a path in a fenced block.
- [ ] Existing tests in `tests/check_agent_docs_test.py` that the new check breaks are updated. Two examples are `test_valid_links_and_historical_metadata` and `test_compile_claims_with_a_mechanism_pass`.
- [ ] `docs/rules/build-and-checks.md` has a rule section for the new check, with an Enforcement line.
- [ ] `zig build test` passes.
