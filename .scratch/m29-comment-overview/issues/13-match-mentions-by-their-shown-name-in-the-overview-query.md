# 13: Match mentions by their shown name in the Overview query

Status: ready-for-agent
Blocked by: none
Spec: [M29 spec](../SPEC.md)

## Problem

The Overview query matches `record.haystack`.
The haystack holds the author, the scope path, and the visible body text.
A mention can show a name, such as `@Ada`, that differs from its raw markup in the body.
The query must find the mention by the name that the reviewer sees.

## Decision

The operator decided on 2026-12-15.
The query matches a mention by its shown name, such as `@Ada`, and not by the raw markup.
This is a follow-up after M29. It does not land in the M29 pull request.

## What to build

1. Check which text of a mention `comment_overview.buildIndex` puts in the haystack today.
2. Put the shown name in the haystack, with the mention names that the excerpt already applies.
3. Add a test with a mention whose shown name differs from its markup. The query by the shown name matches, and the query by the raw markup does not.
