# Persist and Bitbucket rules

This doc is the area doc for `src/persist/` and `src/bitbucket/`. `src/persist/sqlite_store.zig` holds the SQLite store, its schema migration steps in `migrate`, and the migration tests. `src/bitbucket/client.zig` holds the Bitbucket client and its REST paths. `src/bitbucket/url.zig` holds the pull-request URL parse. `src/bitbucket/summary_cache.zig` holds the Summary Cache. `src/bitbucket/credential.zig` and `src/bitbucket/auth.zig` hold the credential and auth code. A checked rule that governs only these modules goes here as a new section.

A rule about a failure in these modules is in [`diagnostics.md`](diagnostics.md). These `diagnostics.md` rules also apply to code in these modules:

- [Paged list cleanup joins before it records](diagnostics.md#paged-list-cleanup-joins-before-it-records)
- [A SQLite result goes through SqliteStore.native](diagnostics.md#a-sqlite-result-goes-through-sqlitestorenative)
- [A boundary records every error except error.Reported](diagnostics.md#a-boundary-records-every-error-except-errorreported)
- [A client notes leaf evidence in the boundary slot](diagnostics.md#a-client-notes-leaf-evidence-in-the-boundary-slot)
- [A Bitbucket client error return notes fresh evidence](diagnostics.md#a-bitbucket-client-error-return-notes-fresh-evidence)

## Bitbucket URL paths

A Bitbucket URL that names a Workspace or a Repository goes through `appendPath` in `src/bitbucket/client.zig`.
Call `repositoryEndpoint` or `pathUrl`. They percent-encode each segment and refuse a dot segment.
Never format a Workspace or a Repository slug into a URL with `{s}`.

Enforcement: `tools/check_bitbucket_paths.py`, run by `zig build test`. It fails on a `/repositories` or `/workspaces` literal that takes a segment from outside the literal. Only the bare root as an argument of `appendPath`, `pathUrl`, or `repositoryEndpoint` passes. It skips comments and `test` blocks. The test "Repository paths percent-encode the Workspace and the Repository slug and refuse dot segments" in `src/bitbucket/client.zig` checks the encoding.

## Summary Cache fields

The Summary Cache holds only Repository Summary and PullRequest Summary fields and the account field.
The account field is the SHA-256 digest of the Credential email.
The Summary Cache holds no Credential and no description.
A Summary Cache of another account or another Workspace gives an empty result.

Enforcement: the `comptime` block after `allowlist` in `src/bitbucket/summary_cache.zig` has a `@compileError` for a record field outside the allowlist, and the error names the field. The test "M24 cache a saved Summary Cache holds no Credential or description" in the same file. The `M24 cache` tests in `src/tui/presentation_adapter.zig` check the empty result for another account and for a missing, broken, or foreign Summary Cache. `zig build test` runs them.
