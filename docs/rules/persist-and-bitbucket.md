# Persist and Bitbucket rules

This doc is the area doc for `src/persist/` and `src/bitbucket/`. `src/persist/sqlite_store.zig` holds the SQLite store, its schema migration steps in `SqliteStore.migrations`, and the migration tests. `src/bitbucket/client.zig` holds the Bitbucket client and its REST paths. `src/bitbucket/url.zig` holds the pull-request URL parse. `src/bitbucket/credential.zig` and `src/bitbucket/auth.zig` hold the credential and auth code. A checked rule that governs only these modules is a section in this doc.

A rule about a failure in these modules is in [`diagnostics.md`](diagnostics.md). These `diagnostics.md` rules also apply to code in these modules:

- [Paged list cleanup joins before it records](diagnostics.md#paged-list-cleanup-joins-before-it-records)
- [A SQLite result goes through SqliteStore.native](diagnostics.md#a-sqlite-result-goes-through-sqlitestorenative)
- [A boundary records every error except error.Reported](diagnostics.md#a-boundary-records-every-error-except-errorreported)
- [A client notes leaf evidence in the boundary slot](diagnostics.md#a-client-notes-leaf-evidence-in-the-boundary-slot)
- [A Bitbucket client error return notes fresh evidence](diagnostics.md#a-bitbucket-client-error-return-notes-fresh-evidence)

## Named schema migration steps

Every schema migration is one named `Step` in `SqliteStore.migrations` in `src/persist/sqlite_store.zig`. [ADR-0018](../adr/0018-a-schema-migration-step-has-a-name-that-the-store-records.md) gives the reasons. A new step appends one `Step`. Only the first `legacy_version` steps write `user_version`, which stops at 11. `migrateStep` runs each step in a `BEGIN IMMEDIATE` transaction. In that transaction, `reconcile` records the names that a store from before named steps applied. Then the step runs only when its name is not in `schema_steps`. A step has no `BEGIN`, `COMMIT`, or `user_version` of its own. `SqliteStore.open` sets the busy timeout before it migrates. A store that records every name opens without a write lock.

Enforcement: `stepError` in `src/persist/sqlite_store.zig` feeds a `@compileError` that fails the build. It fails on an empty, invalid, or repeated name, and on a list without every legacy step. It also fails on `COMMIT` or `user_version` in step SQL outside literals and comments. Its error names the step or its index, and the fix. The test "M22 read steps reject invalid names lists and migration-owned SQL at comptime" checks each case. A `BEGIN` in a step fails every open at runtime, because the step already runs in a transaction. The `M22 read` tests in `src/persist/sqlite_store.zig` check the `user_version` limit, steps from two branches, and the reconcile of old stores. They also check the open without a write lock, a step that another process applied, and the busy timeout. `tests/store_migration_race_cli_test.py` starts four bbr processes at once on each new store and on each store in the old M22 shape. It expects every open to succeed and the names of a store that one bbr made. `zig build test-cli` runs this script. `zig build test` runs this script and the `M22 read` tests.

## Migration test fixtures

A migration test that fakes a database at version 7 or later uses `downgradeTo` in `src/persist/sqlite_store.zig`. It undoes legacy steps and deletes their names from `schema_steps`. A test that fakes a store from before named steps also drops `schema_steps`. A fixture below version 7 applies the legacy step SQL and `user_version` directly, as `preTicketStore` does. Each legacy step from step 8 on has its inverse in `downgrades`.

Enforcement: the `comptime` block after `downgrades` in `src/persist/sqlite_store.zig` fails to compile when `SqliteStore.legacy_version` has no entry. `downgradeTo` fails with `error.SchemaVersionStale` when `migrate` ends at another version. The tests "v8 migration preserves every authored Draft field and lifecycle state" and "M22 read a version 10 database migrates to version 11, keeps its Drafts, and reopens once" call `downgradeTo`. `zig build test` runs them.
