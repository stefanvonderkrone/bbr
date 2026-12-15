# 01: Retry a failed GrammarLibrary when a prefetched File opens

Status: needs-triage
Blocked by: none
Source: [M33 SPEC](../../m33-builtin-grammar-libraries/SPEC.md), PR 82

## Why

ADR 0020 says that each File that opens gets a new load attempt for a failed GrammarLibrary.
The code gives that attempt only to the File Enrichment of the opened File.
A speculative File Enrichment can fetch a File before the reviewer opens it.
When the reviewer then opens that File, bbr makes no `open` load request.
If its GrammarLibrary failed, the File stays plain text until another File of the same Grammar opens.

CodeRabbit found this gap on PR 82 (thread 4917671476).
The operator chose a follow-up ticket on 2026-12-14.

## What to build

- When the reviewer opens a File whose Grammar has a failed GrammarLibrary, bbr makes one `open` load request, also when a speculative File Enrichment already fetched the File.
- The rule of ticket 04 stays: at most one attempt is in flight for each GrammarLibrary.
- When the load succeeds, the re-highlight of ticket 05 updates the File in place.

## Notes

- The fix needs a load request from the focus check into the loader. Presentation has no port for that today.
- Decide whether the SPEC or ADR 0020 changes, so that both say the same rule.

## Acceptance

- A test opens a prefetched File whose GrammarLibrary failed, and the loader receives one `open` request. The test fails on the code before the fix.
- A test opens the same File twice while a load is in flight, and the loader starts one attempt.
