//! `SqliteStore` — the durable `PendingReviewStore` (ADR-0002, ADR-0006). Backed
//! by the vendored SQLite amalgamation, compiled into the executable; the pure
//! `bbr` module never sees C, so its domain tests stay toolchain-free (ADR-0003).
//!
//! One row per Draft, keyed `(workspace, repository, pr_id, local_id)`. `put` is INSERT OR REPLACE,
//! `remove` a keyed DELETE, `load` a per-PR SELECT that dupes every string into
//! the caller's allocator. Each migration has a stable name in `schema_steps`.
//! `PRAGMA user_version` stops at 11 for builds that predate named steps.
//!
//! Concurrency: the store is touched only on the main thread (design §10/§11);
//! the amalgamation is compiled `SQLITE_THREADSAFE=0` to match. The Bitbucket
//! token is never written here (design §12) — only Draft prose and anchors.

const std = @import("std");
const bbr = @import("bbr");

const c = @cImport({
    @cInclude("sqlite3.h");
});

const Draft = bbr.review.Draft;
const TempId = bbr.review.TempId;
const DraftKind = bbr.review.DraftKind;
const DraftState = bbr.review.DraftState;
const CommentTarget = bbr.review.CommentTarget;
const Parent = bbr.review.draft.Parent;
const Anchor = bbr.review.Anchor;
const CommentId = bbr.review.CommentId;
const ApiError = bbr.bitbucket.ApiError;
const PendingReviewStore = bbr.review.PendingReviewStore;
const RemoteReviewIdentity = bbr.review.RemoteReviewIdentity;
const OperationId = bbr.review.OperationId;
const ActiveSubmissionRun = bbr.review.ActiveSubmissionRun;
const SubmissionRunItem = bbr.review.SubmissionRunItem;
const SubmissionOutcome = bbr.review.SubmissionOutcome;
const SubmissionPendingState = bbr.review.SubmissionPendingState;
const UnknownResolution = bbr.review.UnknownResolution;
const DraftBodyEdit = bbr.review.DraftBodyEdit;
const DraftReanchor = bbr.review.DraftReanchor;
const DraftSubtreeDelete = bbr.review.DraftSubtreeDelete;
const parentEql = bbr.review.parentEql;
const SubmissionCompletion = bbr.review.SubmissionCompletion;
const ReviewIdentity = bbr.review.ReviewIdentity;
const FileReadStore = bbr.review.FileReadStore;
const FileReadReceipt = bbr.review.FileReadReceipt;
const FileReviewFingerprint = bbr.review.FileReviewFingerprint;

pub const SqliteError = error{ Open, Exec, Prepare, Step, Reported };

/// The complete Draft-parentage closure below `?4`, as SQL. `UNION` deduplicates,
/// so a malformed parent cycle terminates instead of recursing forever. Every
/// statement that uses it binds its scope through `bindSubtreeScope`.
const subtree_cte =
    \\WITH RECURSIVE subtree(local_id) AS (
    \\ SELECT local_id FROM drafts
    \\  WHERE workspace=?1 AND repository=?2 AND pr_id=?3 AND local_id=?4
    \\ UNION
    \\ SELECT d.local_id FROM drafts d JOIN subtree s
    \\  ON d.parent_kind=1 AND d.parent_id=s.local_id
    \\  WHERE d.workspace=?1 AND d.repository=?2 AND d.pr_id=?3
    \\)
    \\
;

fn bindSubtreeScope(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, key: RemoteReviewIdentity, root_temp_id: TempId) void {
    bindText(self, stmt, 1, key.workspace);
    bindText(self, stmt, 2, key.repository);
    bindInt(self, stmt, 3, @intCast(key.pull_request_id));
    bindInt(self, stmt, 4, @intCast(root_temp_id));
}

const schema_v1 =
    \\CREATE TABLE IF NOT EXISTS drafts (
    \\  pr_id         INTEGER NOT NULL,
    \\  local_id      INTEGER NOT NULL,
    \\  kind          INTEGER NOT NULL,
    \\  target        INTEGER NOT NULL,
    \\  parent_kind   INTEGER NOT NULL,
    \\  parent_id     INTEGER,
    \\  anchor_path   TEXT,
    \\  anchor_from   INTEGER,
    \\  anchor_to     INTEGER,
    \\  anchor_commit TEXT,
    \\  body          TEXT NOT NULL,
    \\  state_kind    INTEGER NOT NULL,
    \\  state_id      INTEGER,
    \\  state_err     TEXT,
    \\  PRIMARY KEY (pr_id, local_id)
    \\) WITHOUT ROWID;
;

/// Drops the error.Reported of a finalize or bind result. `SqliteStore.native` recorded
/// the failure, and the caller has no other use for the result.
fn settled(result: error{Reported}!c_int) void {
    if (result) |_| {} else |err| switch (err) {
        error.Reported => {},
    }
}

pub const SqliteStore = struct {
    db: *c.sqlite3,
    diagnostic: bbr.diagnostics.Handle = .{},

    /// The SQLite seam. It records a failed result once and returns error.Reported, so no
    /// caller records the same failure again. Any other result returns unchanged.
    /// A failed finalize repeats the error of the statement's last step, which this
    /// function recorded, so the finalize gets no second record.
    fn native(self: *SqliteStore, result: c_int, phase: bbr.diagnostic.Phase, comptime source: std.builtin.SourceLocation) error{Reported}!c_int {
        const primary = result & 0xff;
        if (primary == c.SQLITE_OK or primary == c.SQLITE_ROW or primary == c.SQLITE_DONE) return result;
        if (phase == .finalize) return error.Reported;
        return self.diagnostic.fail(phase, .{ .sqlite = .{ .result = primary, .extended = c.sqlite3_extended_errcode(self.db) } }, source);
    }

    /// Another bbr process can hold the write lock. Writes run on the TUI thread, so the wait stays short.
    const busy_timeout_ms = 2000;

    /// Open (creating if needed) the database at `path`, a NUL-terminated path or
    /// `":memory:"`. Applies pending migrations before returning.
    pub fn open(path: [:0]const u8) SqliteError!SqliteStore {
        return openDiagnostic(path, .{});
    }

    pub fn openDiagnostic(path: [:0]const u8, diagnostic: bbr.diagnostics.Handle) SqliteError!SqliteStore {
        var db: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE;
        const result = c.sqlite3_open_v2(path.ptr, &db, flags, null);
        if (result != c.SQLITE_OK) {
            const cause: bbr.diagnostic.Cause = .{ .sqlite = .{ .result = result, .extended = if (db) |d| c.sqlite3_extended_errcode(d) else result } };
            if (db) |d| _ = c.sqlite3_close(d);
            return diagnostic.fail(.open, cause, @src());
        }
        var self: SqliteStore = .{ .db = db.?, .diagnostic = diagnostic };
        errdefer self.close();
        _ = try self.native(c.sqlite3_busy_timeout(self.db, busy_timeout_ms), .open, @src());
        try self.migrate();
        return self;
    }

    pub fn deinit(self: *SqliteStore) void {
        self.close();
        self.* = undefined;
    }

    fn close(self: *SqliteStore) void {
        const result = c.sqlite3_close(self.db);
        if (result != c.SQLITE_OK)
            _ = self.diagnostic.failure(.close, .{ .sqlite = .{ .result = result, .extended = result } }, @src());
    }

    pub fn store(self: *SqliteStore) PendingReviewStore {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// File Read Receipts share this connection with `store()`.
    pub fn fileReadStore(self: *SqliteStore) FileReadStore {
        return .{ .ptr = self, .vtable = &file_read_vtable };
    }

    // --- migrations ---------------------------------------------------------

    const Step = struct { name: [:0]const u8, sql: [:0]const u8 };
    const legacy_version = 11;

    fn stepError(comptime steps: []const Step) ?[]const u8 {
        @setEvalBranchQuota(100_000);
        if (steps.len < legacy_version)
            return std.fmt.comptimePrint("`migrations` in src/persist/sqlite_store.zig ends before step index {d}: keep all {d} legacy steps", .{ steps.len, legacy_version });
        for (steps, 0..) |step, index| {
            if (step.name.len == 0)
                return std.fmt.comptimePrint("step index {d} in `migrations` in src/persist/sqlite_store.zig has an empty name: give each step a stable name", .{index});
            for (step.name) |char| {
                if (!(char >= 'a' and char <= 'z') and !(char >= '0' and char <= '9') and char != '_')
                    return std.fmt.comptimePrint("step `{s}` in `migrations` in src/persist/sqlite_store.zig has an invalid name: use lowercase letters, digits, and underscores", .{step.name});
            }
            for (steps[0..index]) |previous| {
                if (std.mem.eql(u8, previous.name, step.name))
                    return std.fmt.comptimePrint("step `{s}` at index {d} in `migrations` in src/persist/sqlite_store.zig repeats a name: give each step a unique stable name", .{ step.name, index });
            }
            var offset: usize = 0;
            while (offset < step.sql.len) {
                const char = step.sql[offset];
                if (char == '\'' or char == '"') {
                    offset += 1;
                    while (offset < step.sql.len) {
                        if (step.sql[offset] == char) {
                            offset += 1;
                            if (offset == step.sql.len or step.sql[offset] != char) break;
                        }
                        offset += 1;
                    }
                    continue;
                }
                if (std.mem.startsWith(u8, step.sql[offset..], "--")) {
                    while (offset < step.sql.len and step.sql[offset] != '\n') : (offset += 1) {}
                    continue;
                }
                if (std.mem.startsWith(u8, step.sql[offset..], "/*")) {
                    offset += 2;
                    while (offset < step.sql.len and !std.mem.startsWith(u8, step.sql[offset..], "*/")) : (offset += 1) {}
                    offset = @min(offset + 2, step.sql.len);
                    continue;
                }
                const start = offset;
                while (offset < step.sql.len and (std.ascii.isAlphanumeric(step.sql[offset]) or step.sql[offset] == '_')) : (offset += 1) {}
                const word = step.sql[start..offset];
                for (.{ "user_version", "COMMIT" }) |reserved| {
                    if (std.ascii.eqlIgnoreCase(word, reserved))
                        return std.fmt.comptimePrint("step `{s}` in `migrations` in src/persist/sqlite_store.zig contains `{s}`: remove it because migrateStep owns the transaction and the version", .{ step.name, reserved });
                }
                if (offset == start) offset += 1;
            }
        }
        return null;
    }

    /// A name never changes after a build applies it. Otherwise the renamed
    /// step runs again on every store that recorded the old name. Append each
    /// new step. Only the first `legacy_version` steps write `user_version`.
    /// A step has no `BEGIN` of its own, because `migrateStep` owns the
    /// transaction. ADR-0018 gives the reasons.
    const migrations = [_]Step{
        .{ .name = "drafts", .sql = schema_v1 },
        // v2 (M10b): multi-line anchors. Add the range's top-line columns. They
        // append at the end of the row, so v1 column indices are unaffected.
        .{ .name = "draft_range_anchors", .sql =
        \\ALTER TABLE drafts ADD COLUMN anchor_start_from INTEGER;
        \\ALTER TABLE drafts ADD COLUMN anchor_start_to   INTEGER;
        },
        // v3: PullRequestId is only Repository-unique. Rebuild the table so
        // Workspace + Repository participate in the primary key. Legacy rows
        // retain an empty scope because the old schema did not record it.
        .{ .name = "draft_review_scope", .sql =
        \\ALTER TABLE drafts RENAME TO drafts_v2;
        \\CREATE TABLE drafts (
        \\  pr_id INTEGER NOT NULL, local_id INTEGER NOT NULL,
        \\  kind INTEGER NOT NULL, target INTEGER NOT NULL,
        \\  parent_kind INTEGER NOT NULL, parent_id INTEGER,
        \\  anchor_path TEXT, anchor_from INTEGER, anchor_to INTEGER,
        \\  anchor_commit TEXT, body TEXT NOT NULL,
        \\  state_kind INTEGER NOT NULL, state_id INTEGER, state_err TEXT,
        \\  anchor_start_from INTEGER, anchor_start_to INTEGER,
        \\  workspace TEXT NOT NULL, repository TEXT NOT NULL,
        \\  PRIMARY KEY (workspace, repository, pr_id, local_id)
        \\) WITHOUT ROWID;
        \\INSERT INTO drafts
        \\ SELECT pr_id, local_id, kind, target, parent_kind, parent_id,
        \\        anchor_path, anchor_from, anchor_to, anchor_commit,
        \\        body, state_kind, state_id, state_err,
        \\        anchor_start_from, anchor_start_to, '', ''
        \\ FROM drafts_v2;
        \\DROP TABLE drafts_v2;
        },
        // v4: durable Submission recovery state. A partial unique index makes
        // the agreed single active Submission structural across processes.
        .{ .name = "submission_runs", .sql =
        \\CREATE TABLE submission_runs (
        \\  operation_id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  workspace TEXT NOT NULL, repository TEXT NOT NULL,
        \\  pr_id INTEGER NOT NULL, source_commit TEXT NOT NULL,
        \\  current_temp_id INTEGER, state INTEGER NOT NULL DEFAULT 0
        \\);
        \\CREATE UNIQUE INDEX one_active_submission
        \\  ON submission_runs(state) WHERE state=0;
        },
        // v5 (M14): stable logical-repository aliases and transactional Draft
        // identifiers shared by concurrent bbr processes.
        .{ .name = "review_repository_aliases", .sql =
        \\CREATE TABLE review_repositories (
        \\  repository_id INTEGER PRIMARY KEY AUTOINCREMENT
        \\);
        \\CREATE TABLE review_repository_aliases (
        \\  alias TEXT PRIMARY KEY,
        \\  repository_id INTEGER NOT NULL REFERENCES review_repositories(repository_id)
        \\);
        \\CREATE TABLE draft_temp_ids (
        \\  workspace TEXT NOT NULL, repository TEXT NOT NULL, pr_id INTEGER NOT NULL,
        \\  next_id INTEGER NOT NULL,
        \\  PRIMARY KEY (workspace, repository, pr_id)
        \\) WITHOUT ROWID;
        },
        // v6 (M14): immutable fallback context for local root Draft Anchors.
        .{ .name = "draft_snapshots", .sql =
        \\ALTER TABLE drafts ADD COLUMN snapshot_text TEXT;
        \\ALTER TABLE drafts ADD COLUMN snapshot_selection_start INTEGER;
        \\ALTER TABLE drafts ADD COLUMN snapshot_selection_len INTEGER;
        },
        // v7 (M15): exhaustive root CommentScope. Legacy parentless rows map
        // from optional anchors; Replies discard echoed scope and inherit.
        .{ .name = "draft_comment_scope", .sql =
        \\ALTER TABLE drafts ADD COLUMN scope_kind INTEGER;
        \\ALTER TABLE drafts ADD COLUMN file_source_commit TEXT;
        \\UPDATE drafts SET scope_kind = CASE
        \\  WHEN parent_kind != 0 THEN NULL
        \\  WHEN anchor_path IS NULL THEN 0
        \\  ELSE 2 END;
        \\UPDATE drafts SET kind = CASE WHEN kind = 3 THEN 1 ELSE 0 END;
        },
        // v8 (M16): freeze each SubmissionRun's ordered dependency graph.
        .{
            .name = "submission_run_items",
            .sql =
            \\CREATE TABLE submission_run_items (
            \\  operation_id INTEGER NOT NULL REFERENCES submission_runs(operation_id) ON DELETE CASCADE,
            \\  ordinal INTEGER NOT NULL, temp_id INTEGER NOT NULL,
            \\  parent_kind INTEGER NOT NULL, parent_id INTEGER,
            \\  PRIMARY KEY (operation_id, ordinal),
            \\  UNIQUE (operation_id, temp_id)
            \\) WITHOUT ROWID;
            // Legacy active runs did not record membership. Preserve their
            // current item as the only participant that can be recovered safely.
            \\INSERT INTO submission_run_items(operation_id, ordinal, temp_id, parent_kind, parent_id)
            \\ SELECT r.operation_id, 0, r.current_temp_id, d.parent_kind, d.parent_id
            \\ FROM submission_runs r JOIN drafts d
            \\   ON d.workspace=r.workspace AND d.repository=r.repository
            \\  AND d.pr_id=r.pr_id AND d.local_id=r.current_temp_id
            \\ WHERE r.state=0 AND r.current_temp_id IS NOT NULL;
        },
        // v9 (M16): crash-safe bounded retry checkpoints. Durations are stored
        // as integer milliseconds; null retry_phase means no retry checkpoint.
        .{ .name = "submission_retries", .sql =
        \\ALTER TABLE submission_runs ADD COLUMN retry_phase INTEGER;
        \\ALTER TABLE submission_runs ADD COLUMN retry_attempt INTEGER;
        \\ALTER TABLE submission_runs ADD COLUMN retry_reason INTEGER;
        \\ALTER TABLE submission_runs ADD COLUMN retry_local_ms INTEGER;
        \\ALTER TABLE submission_runs ADD COLUMN retry_server_ms INTEGER;
        \\ALTER TABLE submission_runs ADD COLUMN retry_effective_ms INTEGER;
        \\ALTER TABLE submission_runs ADD COLUMN retry_pending_wait INTEGER;
        \\ALTER TABLE submission_run_items ADD COLUMN retry_reason INTEGER;
        \\ALTER TABLE submission_run_items ADD COLUMN retry_after_ms INTEGER;
        \\CREATE TABLE submission_retry_carryovers (
        \\ workspace TEXT NOT NULL, repository TEXT NOT NULL, pr_id INTEGER NOT NULL,
        \\ temp_id INTEGER NOT NULL, retry_reason INTEGER NOT NULL, retry_after_ms INTEGER NOT NULL,
        \\ PRIMARY KEY (workspace, repository, pr_id, temp_id)
        \\) WITHOUT ROWID;
        },
        // v10: the CommentId of each Draft that a clean completion removed. A
        // stale Session in another process can still save a Reply to it.
        .{ .name = "posted_drafts", .sql =
        \\CREATE TABLE posted_drafts (
        \\  workspace TEXT NOT NULL, repository TEXT NOT NULL, pr_id INTEGER NOT NULL,
        \\  temp_id INTEGER NOT NULL, comment_id INTEGER NOT NULL,
        \\  PRIMARY KEY (workspace, repository, pr_id, temp_id)
        \\) WITHOUT ROWID;
        },
        // v11 (M22): File Read Receipts, one per ReviewIdentity and canonical
        // path. The table is independent of every PendingReview table.
        .{ .name = "file_read_receipts", .sql =
        \\CREATE TABLE file_read_receipts (
        \\  review_kind   INTEGER NOT NULL,
        \\  workspace     TEXT NOT NULL,
        \\  repository    TEXT NOT NULL,
        \\  pr_id         INTEGER NOT NULL,
        \\  repository_id INTEGER NOT NULL,
        \\  base_ref      TEXT NOT NULL,
        \\  source_ref    TEXT NOT NULL,
        \\  path          TEXT NOT NULL,
        \\  fingerprint   BLOB NOT NULL,
        \\  PRIMARY KEY (review_kind, workspace, repository, pr_id,
        \\               repository_id, base_ref, source_ref, path)
        \\) WITHOUT ROWID;
        },
    };

    comptime {
        if (stepError(&migrations)) |message| @compileError(message);
    }

    fn migrate(self: *SqliteStore) SqliteError!void {
        return self.migrateSteps(&migrations);
    }

    fn migrateSteps(self: *SqliteStore, comptime steps: []const Step) SqliteError!void {
        comptime {
            if (stepError(steps)) |message| @compileError(message);
            for (steps[0..legacy_version], migrations[0..legacy_version]) |step, legacy| {
                if (!std.mem.eql(u8, step.name, legacy.name))
                    @compileError("`migrations` in src/persist/sqlite_store.zig must keep the legacy step names in order");
            }
        }
        // A store can hold every name below `legacy_version` when a process stopped between the last two legacy steps.
        if (try self.tableExists("schema_steps") and try self.userVersion() >= legacy_version) {
            for (steps) |step| {
                if (!try self.recorded(step.name)) break;
            } else return;
        }
        for (steps, 0..) |step, index| try self.migrateStep(index, step);
    }

    fn migrateStep(self: *SqliteStore, index: usize, step: Step) SqliteError!void {
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };
        try self.reconcile();
        if (!try self.recorded(step.name)) {
            try self.exec(step.sql);
            try self.recordStep(step.name);
        }
        if (index < legacy_version and try self.userVersion() < index + 1) {
            var buf: [40]u8 = undefined;
            try self.exec(std.fmt.bufPrintZ(&buf, "PRAGMA user_version = {d};", .{index + 1}) catch |err| switch (err) {
                error.NoSpaceLeft => unreachable,
            });
        }
        try self.exec("COMMIT;");
    }

    /// Old builds can advance `user_version` after a partial named migration.
    /// Version 10 can mean either table, so only versions 1 to 9 identify steps.
    /// So a later step must never create a table named `posted_drafts` or
    /// `file_read_receipts` again.
    fn reconcile(self: *SqliteStore) SqliteError!void {
        try self.exec("CREATE TABLE IF NOT EXISTS schema_steps (name TEXT PRIMARY KEY) WITHOUT ROWID;");
        const prefix: usize = @intCast(@min(@max(try self.userVersion(), 0), 9));
        for (migrations[0..prefix]) |step| try self.recordStep(step.name);
        if (try self.tableExists("posted_drafts")) try self.recordStep(migrations[9].name);
        if (try self.tableExists("file_read_receipts")) try self.recordStep(migrations[10].name);
    }

    fn recordStep(self: *SqliteStore, name: [:0]const u8) SqliteError!void {
        var stmt: ?*c.sqlite3_stmt = null;
        _ = try self.native(c.sqlite3_prepare_v2(self.db, "INSERT OR IGNORE INTO schema_steps(name) VALUES (?1);", -1, &stmt, null), .prepare, @src());
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        _ = try self.native(c.sqlite3_bind_text(stmt, 1, name.ptr, @intCast(name.len), null), .bind, @src());
        _ = try self.native(c.sqlite3_step(stmt), .step, @src());
    }

    fn tableExists(self: *SqliteStore, name: [:0]const u8) SqliteError!bool {
        return try self.queryInt("SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1;", name) != 0;
    }

    fn recorded(self: *SqliteStore, name: [:0]const u8) SqliteError!bool {
        return try self.queryInt("SELECT count(*) FROM schema_steps WHERE name=?1;", name) != 0;
    }

    fn userVersion(self: *SqliteStore) SqliteError!i64 {
        return self.queryInt("PRAGMA user_version;", null);
    }

    fn queryInt(self: *SqliteStore, sql: [:0]const u8, text: ?[:0]const u8) SqliteError!i64 {
        var stmt: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        if (text) |value| _ = try self.native(c.sqlite3_bind_text(stmt, 1, value.ptr, @intCast(value.len), null), .bind, @src());
        return switch (try self.native(c.sqlite3_step(stmt), .step, @src())) {
            c.SQLITE_ROW => c.sqlite3_column_int64(stmt, 0),
            else => error.Step,
        };
    }

    fn exec(self: *SqliteStore, sql: [*:0]const u8) SqliteError!void {
        if (try self.native(c.sqlite3_exec(self.db, sql, null, null, null), .exec, @src()) != c.SQLITE_OK) return error.Exec;
    }

    // --- vtable -------------------------------------------------------------

    const vtable: PendingReviewStore.VTable = .{
        .put = putImpl,
        .edit_draft_body = editDraftBodyImpl,
        .reanchor_draft = reanchorDraftImpl,
        .delete_draft_subtree = deleteDraftSubtreeImpl,
        .load = loadImpl,
        .begin_submission = beginSubmissionImpl,
        .checkpoint_submission = checkpointSubmissionImpl,
        .checkpoint_submission_retry = checkpointSubmissionRetryImpl,
        .complete_submission = completeSubmissionImpl,
        .abandon_submission = abandonSubmissionImpl,
        .active_submission = activeSubmissionImpl,
        .resolve_unknown = resolveUnknownImpl,
        .resolve_repository = resolveRepositoryImpl,
        .reserve_temp_id = reserveTempIdImpl,
    };

    const file_read_vtable: FileReadStore.VTable = .{
        .load = loadFileReadsImpl,
        .put = putFileReadImpl,
        .delete = deleteFileReadImpl,
    };

    fn loadFileReadsImpl(ptr: *anyopaque, allocator: std.mem.Allocator, identity: ReviewIdentity) anyerror![]FileReadReceipt {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        var stmt: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db,
            \\SELECT path, fingerprint FROM file_read_receipts
            \\ WHERE review_kind=?1 AND workspace=?2 AND repository=?3 AND pr_id=?4
            \\   AND repository_id=?5 AND base_ref=?6 AND source_ref=?7;
        , -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindReviewIdentity(self, stmt, identity);
        var receipts: std.ArrayList(FileReadReceipt) = .empty;
        errdefer {
            for (receipts.items) |receipt| allocator.free(receipt.path);
            receipts.deinit(allocator);
        }
        while (true) {
            switch (try self.native(c.sqlite3_step(stmt), .step, @src())) {
                c.SQLITE_ROW => {
                    // A malformed fingerprint makes its receipt absent, so the File stays unread.
                    const blob: [*]const u8 = @ptrCast(c.sqlite3_column_blob(stmt, 1) orelse continue);
                    if (c.sqlite3_column_bytes(stmt, 1) != 32) continue;
                    var value: FileReviewFingerprint = .{ .bytes = undefined };
                    @memcpy(&value.bytes, blob[0..32]);
                    try receipts.ensureUnusedCapacity(allocator, 1);
                    const path = (try columnTextDup(allocator, stmt, 0)) orelse continue;
                    receipts.appendAssumeCapacity(.{ .path = path, .fingerprint = value });
                },
                c.SQLITE_DONE => break,
                else => return error.Step,
            }
        }
        return receipts.toOwnedSlice(allocator);
    }

    fn putFileReadImpl(ptr: *anyopaque, identity: ReviewIdentity, path: []const u8, value: FileReviewFingerprint) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        var stmt: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db,
            \\INSERT OR REPLACE INTO file_read_receipts
            \\ (review_kind, workspace, repository, pr_id, repository_id, base_ref, source_ref, path, fingerprint)
            \\ VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
        , -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindReviewIdentity(self, stmt, identity);
        bindText(self, stmt, 8, path);
        settled(self.native(c.sqlite3_bind_blob(stmt, 9, &value.bytes, value.bytes.len, null), .bind, @src()));
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_DONE) return error.Step;
    }

    fn deleteFileReadImpl(ptr: *anyopaque, identity: ReviewIdentity, path: []const u8) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        var stmt: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db,
            \\DELETE FROM file_read_receipts
            \\ WHERE review_kind=?1 AND workspace=?2 AND repository=?3 AND pr_id=?4
            \\   AND repository_id=?5 AND base_ref=?6 AND source_ref=?7 AND path=?8;
        , -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindReviewIdentity(self, stmt, identity);
        bindText(self, stmt, 8, path);
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_DONE) return error.Step;
    }

    fn resolveRepositoryImpl(ptr: *anyopaque, aliases: []const []const u8) anyerror!bbr.review.ReviewRepositoryId {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        if (aliases.len == 0) return error.NoRepositoryAlias;
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };

        var resolved: ?bbr.review.ReviewRepositoryId = null;
        for (aliases) |alias| {
            var query: ?*c.sqlite3_stmt = null;
            if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT repository_id FROM review_repository_aliases WHERE alias=?;", -1, &query, null), .prepare, @src()) != c.SQLITE_OK)
                return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(query), .finalize, @src()));
            bindText(self, query, 1, alias);
            switch (try self.native(c.sqlite3_step(query), .step, @src())) {
                c.SQLITE_ROW => {
                    const id: bbr.review.ReviewRepositoryId = @intCast(c.sqlite3_column_int64(query, 0));
                    if (resolved != null and resolved.? != id) return error.RepositoryIdentityConflict;
                    resolved = id;
                },
                c.SQLITE_DONE => {},
                else => return error.Step,
            }
        }

        const repository_id = resolved orelse blk: {
            if (try self.native(c.sqlite3_exec(self.db, "INSERT INTO review_repositories DEFAULT VALUES;", null, null, null), .exec, @src()) != c.SQLITE_OK)
                return error.Exec;
            break :blk @as(bbr.review.ReviewRepositoryId, @intCast(c.sqlite3_last_insert_rowid(self.db)));
        };
        for (aliases) |alias| {
            var insert: ?*c.sqlite3_stmt = null;
            if (try self.native(c.sqlite3_prepare_v2(self.db, "INSERT OR IGNORE INTO review_repository_aliases(alias, repository_id) VALUES (?,?);", -1, &insert, null), .prepare, @src()) != c.SQLITE_OK)
                return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(insert), .finalize, @src()));
            bindText(self, insert, 1, alias);
            bindInt(self, insert, 2, @intCast(repository_id));
            if (try self.native(c.sqlite3_step(insert), .step, @src()) != c.SQLITE_DONE) return error.Step;
        }
        try self.exec("COMMIT;");
        return repository_id;
    }

    fn reserveTempIdImpl(ptr: *anyopaque, key: RemoteReviewIdentity) anyerror!TempId {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };

        var query: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT next_id FROM draft_temp_ids WHERE workspace=? AND repository=? AND pr_id=?;", -1, &query, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(query), .finalize, @src()));
        bindText(self, query, 1, key.workspace);
        bindText(self, query, 2, key.repository);
        bindInt(self, query, 3, @intCast(key.pull_request_id));
        const reserved: TempId = switch (try self.native(c.sqlite3_step(query), .step, @src())) {
            c.SQLITE_ROW => @intCast(c.sqlite3_column_int64(query, 0)),
            c.SQLITE_DONE => blk: {
                var maximum: ?*c.sqlite3_stmt = null;
                if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT COALESCE(MAX(local_id),0)+1 FROM drafts WHERE workspace=? AND repository=? AND pr_id=?;", -1, &maximum, null), .prepare, @src()) != c.SQLITE_OK)
                    return error.Prepare;
                defer settled(self.native(c.sqlite3_finalize(maximum), .finalize, @src()));
                bindText(self, maximum, 1, key.workspace);
                bindText(self, maximum, 2, key.repository);
                bindInt(self, maximum, 3, @intCast(key.pull_request_id));
                if (try self.native(c.sqlite3_step(maximum), .step, @src()) != c.SQLITE_ROW) return error.Step;
                break :blk @intCast(c.sqlite3_column_int64(maximum, 0));
            },
            else => return error.Step,
        };

        var upsert: ?*c.sqlite3_stmt = null;
        const sql =
            \\INSERT INTO draft_temp_ids(workspace,repository,pr_id,next_id) VALUES (?,?,?,?)
            \\ON CONFLICT(workspace,repository,pr_id) DO UPDATE SET next_id=excluded.next_id;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &upsert, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(upsert), .finalize, @src()));
        bindText(self, upsert, 1, key.workspace);
        bindText(self, upsert, 2, key.repository);
        bindInt(self, upsert, 3, @intCast(key.pull_request_id));
        bindInt(self, upsert, 4, @intCast(reserved + 1));
        if (try self.native(c.sqlite3_step(upsert), .step, @src()) != c.SQLITE_DONE) return error.Step;
        try self.exec("COMMIT;");
        return reserved;
    }

    fn putImpl(ptr: *anyopaque, key: RemoteReviewIdentity, incoming: Draft) anyerror!?Parent {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };
        if (try self.draftMutationLocked(key, incoming.local_id, incoming.target)) return error.DraftLocked;
        var d = incoming;
        if (d.parent) |parent| if (parent == .draft and !try self.draftExists(key, parent.draft)) {
            d.parent = .{ .comment = try self.postedComment(key, parent.draft) orelse return error.DraftParentMissing };
        };
        const sql =
            \\INSERT OR REPLACE INTO drafts
            \\ (pr_id, local_id, kind, target, parent_kind, parent_id,
            \\  anchor_path, anchor_from, anchor_to, anchor_commit,
            \\  body, state_kind, state_id, state_err,
            \\  anchor_start_from, anchor_start_to, workspace, repository,
            \\  snapshot_text, snapshot_selection_start, snapshot_selection_len,
            \\  scope_kind, file_source_commit)
            \\ VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));

        bindInt(self, stmt, 1, @intCast(key.pull_request_id));
        bindInt(self, stmt, 2, @intCast(d.local_id));
        bindInt(self, stmt, 3, @intFromEnum(d.kind));
        bindInt(self, stmt, 4, @intFromEnum(d.target));

        // parent: kind 0 none / 1 draft / 2 comment.
        if (d.parent) |p| switch (p) {
            .draft => |t| {
                bindInt(self, stmt, 5, 1);
                bindInt(self, stmt, 6, @intCast(t));
            },
            .comment => |cid| {
                bindInt(self, stmt, 5, 2);
                bindInt(self, stmt, 6, @intCast(cid));
            },
        } else {
            bindInt(self, stmt, 5, 0);
            bindNull(self, stmt, 6);
        }

        const root_scope = if (d.parent == null) d.effectiveScope() else null;
        const inline_anchor: ?Anchor = if (root_scope) |scope| switch (scope) {
            .@"inline" => |anchor| anchor,
            else => null,
        } else null;
        // Inline scope retains the legacy anchor columns so v6 data migrates
        // losslessly. File scope uses path plus its authored source commit.
        if (inline_anchor) |a| {
            bindText(self, stmt, 7, a.path);
            bindOptU32(self, stmt, 8, a.from);
            bindOptU32(self, stmt, 9, a.to);
            bindOptText(self, stmt, 10, a.commit);
            bindOptU32(self, stmt, 15, a.start_from);
            bindOptU32(self, stmt, 16, a.start_to);
        } else {
            if (root_scope) |scope| switch (scope) {
                .file => |file| bindText(self, stmt, 7, file.path),
                else => bindNull(self, stmt, 7),
            } else bindNull(self, stmt, 7);
            bindNull(self, stmt, 8);
            bindNull(self, stmt, 9);
            bindNull(self, stmt, 10);
            bindNull(self, stmt, 15);
            bindNull(self, stmt, 16);
        }

        bindText(self, stmt, 11, d.body);

        // state: 0 draft / 1 submitting / 2 posted(id) / 3 failed(err) / 4 outcome unknown.
        switch (d.state) {
            .draft => {
                bindInt(self, stmt, 12, 0);
                bindNull(self, stmt, 13);
                bindNull(self, stmt, 14);
            },
            .submitting => {
                bindInt(self, stmt, 12, 1);
                bindNull(self, stmt, 13);
                bindNull(self, stmt, 14);
            },
            .posted => |id| {
                bindInt(self, stmt, 12, 2);
                bindInt(self, stmt, 13, @intCast(id));
                bindNull(self, stmt, 14);
            },
            .failed => |e| {
                bindInt(self, stmt, 12, 3);
                bindNull(self, stmt, 13);
                bindText(self, stmt, 14, @errorName(e));
            },
            .outcome_unknown => {
                bindInt(self, stmt, 12, 4);
                bindNull(self, stmt, 13);
                bindNull(self, stmt, 14);
            },
        }
        bindText(self, stmt, 17, key.workspace);
        bindText(self, stmt, 18, key.repository);
        if (d.snapshot) |snapshot| {
            bindText(self, stmt, 19, snapshot.text);
            bindInt(self, stmt, 20, @intCast(snapshot.selection_start));
            bindInt(self, stmt, 21, @intCast(snapshot.selection_len));
        } else {
            bindNull(self, stmt, 19);
            bindNull(self, stmt, 20);
            bindNull(self, stmt, 21);
        }
        if (root_scope) |scope| {
            bindInt(self, stmt, 22, switch (scope) {
                .review => 0,
                .file => 1,
                .@"inline" => 2,
            });
            switch (scope) {
                .file => |file| bindText(self, stmt, 23, file.source_commit),
                else => bindNull(self, stmt, 23),
            }
        } else {
            bindNull(self, stmt, 22);
            bindNull(self, stmt, 23);
        }

        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_DONE) return error.Step;
        try self.exec("COMMIT;");
        return d.parent;
    }

    /// One transaction: recheck identity, expected shape, editable state, and
    /// SubmissionRun participation, then replace the body. Nothing else about
    /// the row — kind, parent, scope, anchor, snapshot — is touched.
    fn editDraftBodyImpl(ptr: *anyopaque, key: RemoteReviewIdentity, edit: DraftBodyEdit) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };
        if (try self.draftMutationLocked(key, edit.temp_id, null)) return error.DraftLocked;

        var query: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT kind, parent_kind, parent_id, state_kind FROM drafts WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?;", -1, &query, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(query), .finalize, @src()));
        bindText(self, query, 1, key.workspace);
        bindText(self, query, 2, key.repository);
        bindInt(self, query, 3, @intCast(key.pull_request_id));
        bindInt(self, query, 4, @intCast(edit.temp_id));
        switch (try self.native(c.sqlite3_step(query), .step, @src())) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return error.DraftNotFound,
            else => return error.Step,
        }
        const state_kind = columnInt(query, 3);
        switch (state_kind) {
            0, 3 => {},
            1, 2 => return error.DraftNotEditable,
            else => return error.DraftLocked,
        }
        if (columnInt(query, 0) != @intFromEnum(edit.expected_kind)) return error.DraftEditConflict;
        const stored_parent: ?Parent = switch (columnInt(query, 1)) {
            1 => .{ .draft = @intCast(columnInt(query, 2)) },
            2 => .{ .comment = @intCast(columnInt(query, 2)) },
            else => null,
        };
        if (!parentEql(stored_parent, edit.expected_parent)) return error.DraftEditConflict;

        // A changed body is a new attempt, so a confirmed failure resets.
        var update: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "UPDATE drafts SET body=?, state_kind=?, state_err=NULL WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?;", -1, &update, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(update), .finalize, @src()));
        bindText(self, update, 1, edit.body);
        bindInt(self, update, 2, 0);
        bindText(self, update, 3, key.workspace);
        bindText(self, update, 4, key.repository);
        bindInt(self, update, 5, @intCast(key.pull_request_id));
        bindInt(self, update, 6, @intCast(edit.temp_id));
        if (try self.native(c.sqlite3_step(update), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.DraftNotFound;
        try self.exec("COMMIT;");
    }

    /// One transaction: recheck identity, inline root shape, expected kind,
    /// editable state, and SubmissionRun participation, then replace the Anchor
    /// columns and the AnchorSnapshot. Body, kind, parentage, and every Reply
    /// row are untouched.
    fn reanchorDraftImpl(ptr: *anyopaque, key: RemoteReviewIdentity, reanchor: DraftReanchor) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        reanchor.anchor.validateShape() catch |err| switch (err) {
            error.AnchorRangeDescending, error.AnchorRangeTooLong, error.AnchorSideAmbiguous => return error.InvalidAnchor,
        };
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };
        if (try self.draftMutationLocked(key, reanchor.temp_id, null)) return error.DraftLocked;

        var query: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT kind, parent_kind, state_kind, scope_kind FROM drafts WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?;", -1, &query, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(query), .finalize, @src()));
        bindText(self, query, 1, key.workspace);
        bindText(self, query, 2, key.repository);
        bindInt(self, query, 3, @intCast(key.pull_request_id));
        bindInt(self, query, 4, @intCast(reanchor.temp_id));
        switch (try self.native(c.sqlite3_step(query), .step, @src())) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return error.DraftNotFound,
            else => return error.Step,
        }
        switch (columnInt(query, 2)) {
            0, 3 => {},
            1, 2 => return error.DraftNotEditable,
            else => return error.DraftLocked,
        }
        if (columnInt(query, 0) != @intFromEnum(reanchor.expected_kind)) return error.DraftEditConflict;
        if (columnInt(query, 1) != 0) return error.DraftNotAnchorable;
        if (c.sqlite3_column_type(query, 3) == c.SQLITE_NULL or columnInt(query, 3) != 2) return error.DraftNotAnchorable;
        // Bitbucket refuses to apply a Suggestion over removed lines.
        if (reanchor.expected_kind == .suggestion and reanchor.anchor.to == null) return error.InvalidAnchor;

        var update: ?*c.sqlite3_stmt = null;
        const sql =
            \\UPDATE drafts SET anchor_path=?, anchor_from=?, anchor_to=?,
            \\ anchor_start_from=?, anchor_start_to=?, anchor_commit=?,
            \\ snapshot_text=?, snapshot_selection_start=?, snapshot_selection_len=?,
            \\ state_kind=0, state_id=NULL, state_err=NULL
            \\ WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &update, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(update), .finalize, @src()));
        bindText(self, update, 1, reanchor.anchor.path);
        bindOptU32(self, update, 2, reanchor.anchor.from);
        bindOptU32(self, update, 3, reanchor.anchor.to);
        bindOptU32(self, update, 4, reanchor.anchor.start_from);
        bindOptU32(self, update, 5, reanchor.anchor.start_to);
        bindOptText(self, update, 6, reanchor.anchor.commit);
        if (reanchor.snapshot) |snapshot| {
            bindText(self, update, 7, snapshot.text);
            bindInt(self, update, 8, @intCast(snapshot.selection_start));
            bindInt(self, update, 9, @intCast(snapshot.selection_len));
        } else {
            bindNull(self, update, 7);
            bindNull(self, update, 8);
            bindNull(self, update, 9);
        }
        bindText(self, update, 10, key.workspace);
        bindText(self, update, 11, key.repository);
        bindInt(self, update, 12, @intCast(key.pull_request_id));
        bindInt(self, update, 13, @intCast(reanchor.temp_id));
        if (try self.native(c.sqlite3_step(update), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.DraftNotFound;
        try self.exec("COMMIT;");
    }

    /// One transaction: recheck identity and expected parentage, recompute the
    /// complete Draft-parentage closure, prove it is exactly the confirmed
    /// cascade, refuse any run-owned or immutable member, then delete every
    /// member. A refusal at any point leaves every row in place.
    fn deleteDraftSubtreeImpl(ptr: *anyopaque, key: RemoteReviewIdentity, deletion: DraftSubtreeDelete) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        try bbr.review.validateCascadeShape(deletion);
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };

        var root: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT parent_kind, parent_id FROM drafts WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?;", -1, &root, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(root), .finalize, @src()));
        bindText(self, root, 1, key.workspace);
        bindText(self, root, 2, key.repository);
        bindInt(self, root, 3, @intCast(key.pull_request_id));
        bindInt(self, root, 4, @intCast(deletion.root_temp_id));
        switch (try self.native(c.sqlite3_step(root), .step, @src())) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return error.DraftNotFound,
            else => return error.Step,
        }
        const stored_parent: ?Parent = switch (columnInt(root, 0)) {
            1 => .{ .draft = @intCast(columnInt(root, 1)) },
            2 => .{ .comment = @intCast(columnInt(root, 1)) },
            else => null,
        };
        if (!parentEql(stored_parent, deletion.expected_parent)) return error.DraftEditConflict;

        // The closure and every eligibility fact, read in one statement so no
        // partial verdict is possible.
        var survey: ?*c.sqlite3_stmt = null;
        const survey_sql = subtree_cte ++
            \\SELECT
            \\ (SELECT COUNT(*) FROM subtree),
            \\ (SELECT COUNT(*) FROM subtree s JOIN drafts d
            \\   ON d.workspace=?1 AND d.repository=?2 AND d.pr_id=?3 AND d.local_id=s.local_id
            \\   WHERE d.state_kind IN (1,2)),
            \\ (SELECT COUNT(*) FROM subtree s JOIN drafts d
            \\   ON d.workspace=?1 AND d.repository=?2 AND d.pr_id=?3 AND d.local_id=s.local_id
            \\   WHERE d.state_kind=4),
            \\ (SELECT EXISTS(SELECT 1 FROM submission_runs r
            \\   JOIN submission_run_items i ON i.operation_id=r.operation_id
            \\   WHERE r.workspace=?1 AND r.repository=?2 AND r.pr_id=?3 AND r.state=0
            \\     AND i.temp_id IN (SELECT local_id FROM subtree)));
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, survey_sql, -1, &survey, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(survey), .finalize, @src()));
        bindSubtreeScope(self, survey, key, deletion.root_temp_id);
        if (try self.native(c.sqlite3_step(survey), .step, @src()) != c.SQLITE_ROW) return error.Step;
        if (columnInt(survey, 0) != @as(i64, @intCast(deletion.cascade.len))) return error.DraftCascadeConflict;
        if (columnInt(survey, 3) != 0) return error.DraftLocked;
        if (columnInt(survey, 2) != 0) return error.DraftLocked;
        if (columnInt(survey, 1) != 0) return error.DraftNotEditable;

        // Equal counts alone would accept a cascade naming other Drafts, so
        // every confirmed member must also be in the recomputed closure.
        var member: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, subtree_cte ++ "SELECT EXISTS(SELECT 1 FROM subtree WHERE local_id=?5);", -1, &member, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(member), .finalize, @src()));
        bindSubtreeScope(self, member, key, deletion.root_temp_id);
        for (deletion.cascade) |temp_id| {
            if (try self.native(c.sqlite3_reset(member), .reset, @src()) != c.SQLITE_OK) return error.Step;
            bindInt(self, member, 5, @intCast(temp_id));
            if (try self.native(c.sqlite3_step(member), .step, @src()) != c.SQLITE_ROW) return error.Step;
            if (columnInt(member, 0) == 0) return error.DraftCascadeConflict;
        }

        try self.retainTempIdFloor(key);

        var delete: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "DELETE FROM drafts WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?;", -1, &delete, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(delete), .finalize, @src()));
        for (deletion.cascade) |temp_id| {
            if (try self.native(c.sqlite3_reset(delete), .reset, @src()) != c.SQLITE_OK) return error.Step;
            bindText(self, delete, 1, key.workspace);
            bindText(self, delete, 2, key.repository);
            bindInt(self, delete, 3, @intCast(key.pull_request_id));
            bindInt(self, delete, 4, @intCast(temp_id));
            if (try self.native(c.sqlite3_step(delete), .step, @src()) != c.SQLITE_DONE) return error.Step;
            if (c.sqlite3_changes(self.db) != 1) return error.DraftCascadeConflict;
        }
        try self.exec("COMMIT;");
    }

    /// A TempId is never reused. `reserveTempId` falls back to MAX(local_id)+1
    /// whenever no counter row exists — which is every resumed review — so
    /// removing the highest Draft would hand its id straight back. Pin the
    /// counter at or above every id in use before any row disappears, inside
    /// the caller's transaction.
    fn retainTempIdFloor(self: *SqliteStore, key: RemoteReviewIdentity) !void {
        var floor: ?*c.sqlite3_stmt = null;
        const floor_sql =
            \\INSERT INTO draft_temp_ids(workspace,repository,pr_id,next_id)
            \\ VALUES (?1,?2,?3,
            \\   (SELECT COALESCE(MAX(local_id),0)+1 FROM drafts
            \\     WHERE workspace=?1 AND repository=?2 AND pr_id=?3))
            \\ ON CONFLICT(workspace,repository,pr_id)
            \\ DO UPDATE SET next_id=MAX(next_id, excluded.next_id);
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, floor_sql, -1, &floor, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(floor), .finalize, @src()));
        bindText(self, floor, 1, key.workspace);
        bindText(self, floor, 2, key.repository);
        bindInt(self, floor, 3, @intCast(key.pull_request_id));
        if (try self.native(c.sqlite3_step(floor), .step, @src()) != c.SQLITE_DONE) return error.Step;
    }

    fn loadImpl(ptr: *anyopaque, allocator: std.mem.Allocator, key: RemoteReviewIdentity) anyerror![]Draft {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        // v2 and older could not record repository identity. The first load of
        // an upgraded PR claims those otherwise-unreachable rows for the
        // repository the user actually opened.
        try self.claimLegacyRows(key);
        const sql =
            \\SELECT local_id, kind, target, parent_kind, parent_id,
            \\ anchor_path, anchor_from, anchor_to, anchor_commit,
            \\ body, state_kind, state_id, state_err,
            \\ anchor_start_from, anchor_start_to,
            \\ snapshot_text, snapshot_selection_start, snapshot_selection_len,
            \\ scope_kind, file_source_commit
            \\ FROM drafts
            \\ WHERE workspace=? AND repository=? AND pr_id=? ORDER BY local_id;
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindText(self, stmt, 1, key.workspace);
        bindText(self, stmt, 2, key.repository);
        bindInt(self, stmt, 3, @intCast(key.pull_request_id));

        var out: std.ArrayList(Draft) = .empty;
        errdefer out.deinit(allocator);

        while (true) {
            switch (try self.native(c.sqlite3_step(stmt), .step, @src())) {
                c.SQLITE_ROW => try out.append(allocator, try rowToDraft(allocator, stmt)),
                c.SQLITE_DONE => break,
                else => return error.Step,
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn beginSubmissionImpl(ptr: *anyopaque, key: RemoteReviewIdentity, source_commit: []const u8, items: []const SubmissionRunItem) anyerror!OperationId {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        if (items.len == 0) return error.EmptySubmission;
        const first_temp_id = items[0].temp_id;
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };
        if (try self.hasActiveSubmission()) return error.SubmissionAlreadyActive;

        var carryover: ?bbr.review.SubmissionRetryCheckpoint = null;
        var carry: ?*c.sqlite3_stmt = null;
        const carry_sql =
            \\SELECT retry_reason,retry_after_ms FROM submission_retry_carryovers
            \\ WHERE workspace=? AND repository=? AND pr_id=? AND temp_id=?;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, carry_sql, -1, &carry, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(carry), .finalize, @src()));
        bindText(self, carry, 1, key.workspace);
        bindText(self, carry, 2, key.repository);
        bindInt(self, carry, 3, @intCast(key.pull_request_id));
        bindInt(self, carry, 4, @intCast(first_temp_id));
        if (try self.native(c.sqlite3_step(carry), .step, @src()) == c.SQLITE_ROW) {
            const delay: u64 = @intCast(columnInt(carry, 1));
            carryover = .{
                .phase = .post,
                .attempt = 0,
                .reason = @enumFromInt(columnInt(carry, 0)),
                .local_delay_ms = 0,
                .server_delay_ms = delay,
                .effective_delay_ms = delay,
                .pending_wait = true,
            };
        }

        var insert: ?*c.sqlite3_stmt = null;
        const insert_sql =
            \\INSERT INTO submission_runs
            \\ (workspace, repository, pr_id, source_commit, current_temp_id, state,
            \\  retry_phase,retry_attempt,retry_reason,retry_local_ms,retry_server_ms,
            \\  retry_effective_ms,retry_pending_wait)
            \\ VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?);
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, insert_sql, -1, &insert, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(insert), .finalize, @src()));
        bindText(self, insert, 1, key.workspace);
        bindText(self, insert, 2, key.repository);
        bindInt(self, insert, 3, @intCast(key.pull_request_id));
        bindText(self, insert, 4, source_commit);
        bindInt(self, insert, 5, @intCast(first_temp_id));
        if (carryover) |retry| {
            bindInt(self, insert, 6, @intFromEnum(retry.phase));
            bindInt(self, insert, 7, retry.attempt);
            bindInt(self, insert, 8, @intFromEnum(retry.reason));
            bindInt(self, insert, 9, @intCast(retry.local_delay_ms));
            bindInt(self, insert, 10, @intCast(retry.server_delay_ms.?));
            bindInt(self, insert, 11, @intCast(retry.effective_delay_ms));
            bindInt(self, insert, 12, 1);
        } else for (6..13) |index| bindNull(self, insert, @intCast(index));
        if (try self.native(c.sqlite3_step(insert), .step, @src()) != c.SQLITE_DONE) return error.Step;
        const operation_id: OperationId = @intCast(c.sqlite3_last_insert_rowid(self.db));
        if (carryover != null) {
            var consume: ?*c.sqlite3_stmt = null;
            if (try self.native(c.sqlite3_prepare_v2(self.db, "DELETE FROM submission_retry_carryovers WHERE workspace=? AND repository=? AND pr_id=? AND temp_id=?;", -1, &consume, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(consume), .finalize, @src()));
            bindText(self, consume, 1, key.workspace);
            bindText(self, consume, 2, key.repository);
            bindInt(self, consume, 3, @intCast(key.pull_request_id));
            bindInt(self, consume, 4, @intCast(first_temp_id));
            if (try self.native(c.sqlite3_step(consume), .step, @src()) != c.SQLITE_DONE) return error.Step;
        }

        for (items, 0..) |item, ordinal| {
            var participant: ?*c.sqlite3_stmt = null;
            const participant_sql =
                \\INSERT INTO submission_run_items(operation_id, ordinal, temp_id, parent_kind, parent_id)
                \\ SELECT ?, ?, local_id, parent_kind, parent_id FROM drafts
                \\ WHERE workspace=? AND repository=? AND pr_id=? AND local_id=? AND target=0
                \\   AND parent_kind=? AND (parent_id IS ? OR parent_id=?);
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, participant_sql, -1, &participant, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(participant), .finalize, @src()));
            bindInt(self, participant, 1, @intCast(operation_id));
            bindInt(self, participant, 2, @intCast(ordinal));
            bindText(self, participant, 3, key.workspace);
            bindText(self, participant, 4, key.repository);
            bindInt(self, participant, 5, @intCast(key.pull_request_id));
            bindInt(self, participant, 6, @intCast(item.temp_id));
            const parent_kind: i64 = if (item.parent) |parent| switch (parent) {
                .draft => 1,
                .comment => 2,
            } else 0;
            bindInt(self, participant, 7, parent_kind);
            if (item.parent) |parent| {
                const parent_id = switch (parent) {
                    .draft => |id| id,
                    .comment => |id| id,
                };
                bindInt(self, participant, 8, @intCast(parent_id));
                bindInt(self, participant, 9, @intCast(parent_id));
            } else {
                bindNull(self, participant, 8);
                bindNull(self, participant, 9);
            }
            if (try self.native(c.sqlite3_step(participant), .step, @src()) != c.SQLITE_DONE) return error.Step;
            if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionGraph;
        }

        var update: ?*c.sqlite3_stmt = null;
        const update_sql =
            \\UPDATE drafts SET state_kind=1, state_id=NULL, state_err=NULL
            \\ WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?
            \\   AND target=0 AND state_kind IN (0,3);
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, update_sql, -1, &update, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(update), .finalize, @src()));
        bindText(self, update, 1, key.workspace);
        bindText(self, update, 2, key.repository);
        bindInt(self, update, 3, @intCast(key.pull_request_id));
        bindInt(self, update, 4, @intCast(first_temp_id));
        if (try self.native(c.sqlite3_step(update), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.DraftNotSubmittable;

        try self.exec("COMMIT;");
        return operation_id;
    }

    fn hasActiveSubmission(self: *SqliteStore) SqliteError!bool {
        var stmt: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT EXISTS(SELECT 1 FROM submission_runs WHERE state=0);", -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK)
            return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_ROW) return error.Step;
        return columnInt(stmt, 0) != 0;
    }

    fn activeSubmissionImpl(ptr: *anyopaque, allocator: std.mem.Allocator) anyerror!?ActiveSubmissionRun {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        var stmt: ?*c.sqlite3_stmt = null;
        const sql =
            \\SELECT operation_id, workspace, repository, pr_id,
            \\       source_commit, current_temp_id, retry_phase, retry_attempt,
            \\       retry_reason, retry_local_ms, retry_server_ms,
            \\       retry_effective_ms, retry_pending_wait
            \\ FROM submission_runs WHERE state=0 LIMIT 1;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        return switch (try self.native(c.sqlite3_step(stmt), .step, @src())) {
            c.SQLITE_DONE => null,
            c.SQLITE_ROW => blk: {
                const operation_id: OperationId = @intCast(columnInt(stmt, 0));
                var items_stmt: ?*c.sqlite3_stmt = null;
                if (try self.native(c.sqlite3_prepare_v2(self.db, "SELECT temp_id,parent_kind,parent_id FROM submission_run_items WHERE operation_id=? ORDER BY ordinal;", -1, &items_stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
                defer settled(self.native(c.sqlite3_finalize(items_stmt), .finalize, @src()));
                bindInt(self, items_stmt, 1, @intCast(operation_id));
                var items: std.ArrayList(SubmissionRunItem) = .empty;
                errdefer items.deinit(allocator);
                while (true) switch (try self.native(c.sqlite3_step(items_stmt), .step, @src())) {
                    c.SQLITE_ROW => try items.append(allocator, .{
                        .temp_id = @intCast(columnInt(items_stmt, 0)),
                        .parent = switch (columnInt(items_stmt, 1)) {
                            1 => .{ .draft = @intCast(columnInt(items_stmt, 2)) },
                            2 => .{ .comment = @intCast(columnInt(items_stmt, 2)) },
                            else => null,
                        },
                    }),
                    c.SQLITE_DONE => break,
                    else => return error.Step,
                };
                break :blk .{
                    .operation_id = operation_id,
                    .key = .{
                        .workspace = (try columnTextDup(allocator, stmt, 1)).?,
                        .repository = (try columnTextDup(allocator, stmt, 2)).?,
                        .pull_request_id = @intCast(columnInt(stmt, 3)),
                    },
                    .source_commit = (try columnTextDup(allocator, stmt, 4)).?,
                    .current_temp_id = if (c.sqlite3_column_type(stmt, 5) == c.SQLITE_NULL) null else @intCast(columnInt(stmt, 5)),
                    .items = try items.toOwnedSlice(allocator),
                    .retry = if (c.sqlite3_column_type(stmt, 6) == c.SQLITE_NULL) null else .{
                        .phase = @enumFromInt(columnInt(stmt, 6)),
                        .attempt = @intCast(columnInt(stmt, 7)),
                        .reason = @enumFromInt(columnInt(stmt, 8)),
                        .local_delay_ms = @intCast(columnInt(stmt, 9)),
                        .server_delay_ms = if (c.sqlite3_column_type(stmt, 10) == c.SQLITE_NULL) null else @intCast(columnInt(stmt, 10)),
                        .effective_delay_ms = @intCast(columnInt(stmt, 11)),
                        .pending_wait = columnInt(stmt, 12) != 0,
                    },
                };
            },
            else => error.Step,
        };
    }

    fn checkpointSubmissionRetryImpl(ptr: *anyopaque, operation_id: OperationId, key: RemoteReviewIdentity, temp_id: TempId, checkpoint: bbr.review.SubmissionRetryCheckpoint) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        if (checkpoint.effective_delay_ms != @max(checkpoint.local_delay_ms, checkpoint.server_delay_ms orelse 0))
            return error.InvalidSubmissionCheckpoint;
        var stmt: ?*c.sqlite3_stmt = null;
        const sql =
            \\UPDATE submission_runs SET retry_phase=?, retry_attempt=?, retry_reason=?,
            \\ retry_local_ms=?, retry_server_ms=?, retry_effective_ms=?, retry_pending_wait=?
            \\ WHERE operation_id=? AND workspace=? AND repository=? AND pr_id=?
            \\   AND current_temp_id=? AND state=0;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindInt(self, stmt, 1, @intFromEnum(checkpoint.phase));
        bindInt(self, stmt, 2, checkpoint.attempt);
        bindInt(self, stmt, 3, @intFromEnum(checkpoint.reason));
        bindInt(self, stmt, 4, @intCast(checkpoint.local_delay_ms));
        if (checkpoint.server_delay_ms) |delay| bindInt(self, stmt, 5, @intCast(delay)) else bindNull(self, stmt, 5);
        bindInt(self, stmt, 6, @intCast(checkpoint.effective_delay_ms));
        bindInt(self, stmt, 7, @intFromBool(checkpoint.pending_wait));
        bindInt(self, stmt, 8, @intCast(operation_id));
        bindText(self, stmt, 9, key.workspace);
        bindText(self, stmt, 10, key.repository);
        bindInt(self, stmt, 11, @intCast(key.pull_request_id));
        bindInt(self, stmt, 12, @intCast(temp_id));
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCheckpoint;
    }

    fn resolveUnknownImpl(ptr: *anyopaque, key: RemoteReviewIdentity, temp_id: TempId, resolution: UnknownResolution) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };
        var stmt: ?*c.sqlite3_stmt = null;
        const sql =
            \\UPDATE drafts SET state_kind=?, state_id=?, state_err=NULL
            \\ WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?
            \\   AND state_kind=4
            \\   AND NOT EXISTS(SELECT 1 FROM submission_runs r
            \\     JOIN submission_run_items i ON i.operation_id=r.operation_id
            \\     WHERE r.workspace=? AND r.repository=? AND r.pr_id=? AND r.state=0 AND i.temp_id=?);
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        switch (resolution) {
            .posted => |id| {
                bindInt(self, stmt, 1, 2);
                bindInt(self, stmt, 2, @intCast(id));
            },
            .unpublished => {
                bindInt(self, stmt, 1, 0);
                if (try self.native(c.sqlite3_bind_null(stmt, 2), .bind, @src()) != c.SQLITE_OK) return error.Bind;
            },
        }
        bindText(self, stmt, 3, key.workspace);
        bindText(self, stmt, 4, key.repository);
        bindInt(self, stmt, 5, @intCast(key.pull_request_id));
        bindInt(self, stmt, 6, @intCast(temp_id));
        bindText(self, stmt, 7, key.workspace);
        bindText(self, stmt, 8, key.repository);
        bindInt(self, stmt, 9, @intCast(key.pull_request_id));
        bindInt(self, stmt, 10, @intCast(temp_id));
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.InvalidUnknownResolution;
        try self.exec("COMMIT;");
    }

    fn checkpointSubmissionImpl(ptr: *anyopaque, operation_id: OperationId, key: RemoteReviewIdentity, completed_temp_id: TempId, outcome: SubmissionOutcome, next_temp_id: ?TempId) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        if (next_temp_id == completed_temp_id) return error.InvalidSubmissionCheckpoint;
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };

        if (next_temp_id) |next_id| {
            var order: ?*c.sqlite3_stmt = null;
            const order_sql =
                \\SELECT (SELECT ordinal FROM submission_run_items WHERE operation_id=? AND temp_id=?),
                \\       (SELECT ordinal FROM submission_run_items WHERE operation_id=? AND temp_id=?);
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, order_sql, -1, &order, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(order), .finalize, @src()));
            bindInt(self, order, 1, @intCast(operation_id));
            bindInt(self, order, 2, @intCast(completed_temp_id));
            bindInt(self, order, 3, @intCast(operation_id));
            bindInt(self, order, 4, @intCast(next_id));
            if (try self.native(c.sqlite3_step(order), .step, @src()) != c.SQLITE_ROW or c.sqlite3_column_type(order, 0) == c.SQLITE_NULL or c.sqlite3_column_type(order, 1) == c.SQLITE_NULL or columnInt(order, 1) <= columnInt(order, 0))
                return error.InvalidSubmissionCheckpoint;
        }

        var completed: ?*c.sqlite3_stmt = null;
        const completed_sql =
            \\UPDATE drafts SET state_kind=?, state_id=?, state_err=?
            \\ WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?
            \\   AND state_kind=1;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, completed_sql, -1, &completed, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(completed), .finalize, @src()));
        bindSubmissionOutcome(self, completed, outcome);
        bindText(self, completed, 4, key.workspace);
        bindText(self, completed, 5, key.repository);
        bindInt(self, completed, 6, @intCast(key.pull_request_id));
        bindInt(self, completed, 7, @intCast(completed_temp_id));
        if (try self.native(c.sqlite3_step(completed), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCheckpoint;

        if (next_temp_id) |next_id| {
            var next: ?*c.sqlite3_stmt = null;
            const next_sql =
                \\UPDATE drafts SET state_kind=1, state_id=NULL, state_err=NULL
                \\ WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?
                \\   AND target=0 AND state_kind IN (0,3);
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, next_sql, -1, &next, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(next), .finalize, @src()));
            bindText(self, next, 1, key.workspace);
            bindText(self, next, 2, key.repository);
            bindInt(self, next, 3, @intCast(key.pull_request_id));
            bindInt(self, next, 4, @intCast(next_id));
            if (try self.native(c.sqlite3_step(next), .step, @src()) != c.SQLITE_DONE) return error.Step;
            if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCheckpoint;
        }

        var run: ?*c.sqlite3_stmt = null;
        const run_sql =
            \\UPDATE submission_runs SET current_temp_id=?
            \\ WHERE operation_id=? AND workspace=? AND repository=? AND pr_id=?
            \\   AND current_temp_id=? AND state=0;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, run_sql, -1, &run, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(run), .finalize, @src()));
        if (next_temp_id) |next_id| bindInt(self, run, 1, @intCast(next_id)) else bindNull(self, run, 1);
        bindInt(self, run, 2, @intCast(operation_id));
        bindText(self, run, 3, key.workspace);
        bindText(self, run, 4, key.repository);
        bindInt(self, run, 5, @intCast(key.pull_request_id));
        bindInt(self, run, 6, @intCast(completed_temp_id));
        if (try self.native(c.sqlite3_step(run), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCheckpoint;

        if (outcome == .failed) {
            var retain: ?*c.sqlite3_stmt = null;
            const retain_sql =
                \\INSERT INTO submission_retry_carryovers
                \\ (workspace,repository,pr_id,temp_id,retry_reason,retry_after_ms)
                \\ SELECT workspace,repository,pr_id,?,retry_reason,retry_server_ms
                \\ FROM submission_runs WHERE operation_id=? AND retry_server_ms IS NOT NULL
                \\ ON CONFLICT(workspace,repository,pr_id,temp_id) DO UPDATE SET
                \\ retry_reason=excluded.retry_reason,retry_after_ms=excluded.retry_after_ms;
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, retain_sql, -1, &retain, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(retain), .finalize, @src()));
            bindInt(self, retain, 1, @intCast(completed_temp_id));
            bindInt(self, retain, 2, @intCast(operation_id));
            if (try self.native(c.sqlite3_step(retain), .step, @src()) != c.SQLITE_DONE) return error.Step;
        }
        var clear: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "UPDATE submission_runs SET retry_phase=NULL,retry_attempt=NULL,retry_reason=NULL,retry_local_ms=NULL,retry_server_ms=NULL,retry_effective_ms=NULL,retry_pending_wait=NULL WHERE operation_id=?;", -1, &clear, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(clear), .finalize, @src()));
        bindInt(self, clear, 1, @intCast(operation_id));
        if (try self.native(c.sqlite3_step(clear), .step, @src()) != c.SQLITE_DONE) return error.Step;

        try self.exec("COMMIT;");
    }

    fn completeSubmissionImpl(ptr: *anyopaque, operation_id: OperationId, key: RemoteReviewIdentity, completion: SubmissionCompletion) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };

        if (completion == .aborted) {
            var restore: ?*c.sqlite3_stmt = null;
            const restore_sql =
                \\UPDATE drafts SET state_kind=?, state_id=?, state_err=?
                \\ WHERE workspace=? AND repository=? AND pr_id=? AND state_kind=1
                \\   AND local_id=(SELECT current_temp_id FROM submission_runs
                \\     WHERE operation_id=? AND workspace=? AND repository=? AND pr_id=?
                \\       AND current_temp_id IS NOT NULL AND state=0);
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, restore_sql, -1, &restore, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(restore), .finalize, @src()));
            bindSubmissionPendingState(self, restore, completion.aborted);
            bindText(self, restore, 4, key.workspace);
            bindText(self, restore, 5, key.repository);
            bindInt(self, restore, 6, @intCast(key.pull_request_id));
            bindInt(self, restore, 7, @intCast(operation_id));
            bindText(self, restore, 8, key.workspace);
            bindText(self, restore, 9, key.repository);
            bindInt(self, restore, 10, @intCast(key.pull_request_id));
            if (try self.native(c.sqlite3_step(restore), .step, @src()) != c.SQLITE_DONE) return error.Step;
            if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCompletion;
        }

        var run: ?*c.sqlite3_stmt = null;
        const run_sql = if (completion == .aborted)
            \\UPDATE submission_runs SET state=?, current_temp_id=NULL
            \\ WHERE operation_id=? AND workspace=? AND repository=? AND pr_id=?
            \\   AND current_temp_id IS NOT NULL AND state=0;
        else
            \\UPDATE submission_runs SET state=?, current_temp_id=NULL
            \\ WHERE operation_id=? AND workspace=? AND repository=? AND pr_id=?
            \\   AND current_temp_id IS NULL AND state=0;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, run_sql, -1, &run, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(run), .finalize, @src()));
        bindInt(self, run, 1, switch (completion) {
            .clean => 1,
            .partial, .aborted => 2,
        });
        bindInt(self, run, 2, @intCast(operation_id));
        bindText(self, run, 3, key.workspace);
        bindText(self, run, 4, key.repository);
        bindInt(self, run, 5, @intCast(key.pull_request_id));
        if (try self.native(c.sqlite3_step(run), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCompletion;

        if (completion == .clean) {
            var dirty: ?*c.sqlite3_stmt = null;
            const dirty_sql =
                \\SELECT EXISTS(
                \\  SELECT 1 FROM drafts
                \\  WHERE workspace=? AND repository=? AND pr_id=?
                \\    AND local_id IN (SELECT temp_id FROM submission_run_items WHERE operation_id=?)
                \\    AND state_kind!=2
                \\);
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, dirty_sql, -1, &dirty, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(dirty), .finalize, @src()));
            bindText(self, dirty, 1, key.workspace);
            bindText(self, dirty, 2, key.repository);
            bindInt(self, dirty, 3, @intCast(key.pull_request_id));
            bindInt(self, dirty, 4, @intCast(operation_id));
            if (try self.native(c.sqlite3_step(dirty), .step, @src()) != c.SQLITE_ROW) return error.Step;
            if (columnInt(dirty, 0) != 0) return error.SubmissionNotClean;

            try self.retainTempIdFloor(key);

            var record: ?*c.sqlite3_stmt = null;
            const record_sql =
                \\INSERT OR REPLACE INTO posted_drafts(workspace,repository,pr_id,temp_id,comment_id)
                \\ SELECT workspace, repository, pr_id, local_id, state_id FROM drafts
                \\ WHERE workspace=? AND repository=? AND pr_id=?
                \\   AND local_id IN (SELECT temp_id FROM submission_run_items WHERE operation_id=?)
                \\   AND state_kind=2;
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, record_sql, -1, &record, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(record), .finalize, @src()));
            bindText(self, record, 1, key.workspace);
            bindText(self, record, 2, key.repository);
            bindInt(self, record, 3, @intCast(key.pull_request_id));
            bindInt(self, record, 4, @intCast(operation_id));
            if (try self.native(c.sqlite3_step(record), .step, @src()) != c.SQLITE_DONE) return error.Step;

            var remap: ?*c.sqlite3_stmt = null;
            const remap_sql =
                \\UPDATE drafts AS reply SET parent_kind=2, parent_id=parent.state_id
                \\ FROM drafts AS parent JOIN submission_run_items AS item
                \\   ON item.operation_id=?1 AND item.temp_id=parent.local_id
                \\ WHERE parent.workspace=?2 AND parent.repository=?3 AND parent.pr_id=?4
                \\   AND parent.state_kind=2
                \\   AND reply.workspace=parent.workspace AND reply.repository=parent.repository
                \\   AND reply.pr_id=parent.pr_id AND reply.parent_kind=1
                \\   AND reply.parent_id=parent.local_id;
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, remap_sql, -1, &remap, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(remap), .finalize, @src()));
            bindInt(self, remap, 1, @intCast(operation_id));
            bindText(self, remap, 2, key.workspace);
            bindText(self, remap, 3, key.repository);
            bindInt(self, remap, 4, @intCast(key.pull_request_id));
            if (try self.native(c.sqlite3_step(remap), .step, @src()) != c.SQLITE_DONE) return error.Step;

            var remove: ?*c.sqlite3_stmt = null;
            const remove_sql =
                \\DELETE FROM drafts
                \\ WHERE workspace=? AND repository=? AND pr_id=?
                \\   AND local_id IN (SELECT temp_id FROM submission_run_items WHERE operation_id=?)
                \\   AND state_kind=2;
            ;
            if (try self.native(c.sqlite3_prepare_v2(self.db, remove_sql, -1, &remove, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
            defer settled(self.native(c.sqlite3_finalize(remove), .finalize, @src()));
            bindText(self, remove, 1, key.workspace);
            bindText(self, remove, 2, key.repository);
            bindInt(self, remove, 3, @intCast(key.pull_request_id));
            bindInt(self, remove, 4, @intCast(operation_id));
            if (try self.native(c.sqlite3_step(remove), .step, @src()) != c.SQLITE_DONE) return error.Step;
        }

        var cleanup_items: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "DELETE FROM submission_run_items WHERE operation_id=?;", -1, &cleanup_items, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(cleanup_items), .finalize, @src()));
        bindInt(self, cleanup_items, 1, @intCast(operation_id));
        if (try self.native(c.sqlite3_step(cleanup_items), .step, @src()) != c.SQLITE_DONE) return error.Step;

        var cleanup_run: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "DELETE FROM submission_runs WHERE operation_id=? AND state!=0;", -1, &cleanup_run, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(cleanup_run), .finalize, @src()));
        bindInt(self, cleanup_run, 1, @intCast(operation_id));
        if (try self.native(c.sqlite3_step(cleanup_run), .step, @src()) != c.SQLITE_DONE) return error.Step;

        try self.exec("COMMIT;");
    }

    fn abandonSubmissionImpl(ptr: *anyopaque, operation_id: OperationId, key: RemoteReviewIdentity) anyerror!void {
        const self: *SqliteStore = @ptrCast(@alignCast(ptr));
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch |err| switch (err) {
            error.Exec, error.Open, error.Prepare, error.Step, error.Reported => {},
        };

        var draft: ?*c.sqlite3_stmt = null;
        const draft_sql =
            \\UPDATE drafts SET state_kind=4, state_id=NULL, state_err=NULL
            \\ WHERE workspace=? AND repository=? AND pr_id=? AND state_kind=1
            \\   AND local_id=(SELECT current_temp_id FROM submission_runs
            \\     WHERE operation_id=? AND workspace=? AND repository=? AND pr_id=? AND state=0);
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, draft_sql, -1, &draft, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(draft), .finalize, @src()));
        bindText(self, draft, 1, key.workspace);
        bindText(self, draft, 2, key.repository);
        bindInt(self, draft, 3, @intCast(key.pull_request_id));
        bindInt(self, draft, 4, @intCast(operation_id));
        bindText(self, draft, 5, key.workspace);
        bindText(self, draft, 6, key.repository);
        bindInt(self, draft, 7, @intCast(key.pull_request_id));
        if (try self.native(c.sqlite3_step(draft), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCompletion;

        var items: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "DELETE FROM submission_run_items WHERE operation_id=?;", -1, &items, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(items), .finalize, @src()));
        bindInt(self, items, 1, @intCast(operation_id));
        if (try self.native(c.sqlite3_step(items), .step, @src()) != c.SQLITE_DONE) return error.Step;

        var run: ?*c.sqlite3_stmt = null;
        if (try self.native(c.sqlite3_prepare_v2(self.db, "DELETE FROM submission_runs WHERE operation_id=? AND workspace=? AND repository=? AND pr_id=? AND state=0;", -1, &run, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(run), .finalize, @src()));
        bindInt(self, run, 1, @intCast(operation_id));
        bindText(self, run, 2, key.workspace);
        bindText(self, run, 3, key.repository);
        bindInt(self, run, 4, @intCast(key.pull_request_id));
        if (try self.native(c.sqlite3_step(run), .step, @src()) != c.SQLITE_DONE) return error.Step;
        if (c.sqlite3_changes(self.db) != 1) return error.InvalidSubmissionCompletion;
        try self.exec("COMMIT;");
    }

    /// Must be called inside a write transaction so a clean completion
    /// cannot record or remove the Draft between this read and the write.
    fn postedComment(self: *SqliteStore, key: RemoteReviewIdentity, temp_id: TempId) SqliteError!?CommentId {
        var stmt: ?*c.sqlite3_stmt = null;
        const sql = "SELECT comment_id FROM posted_drafts WHERE workspace=? AND repository=? AND pr_id=? AND temp_id=?;";
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindText(self, stmt, 1, key.workspace);
        bindText(self, stmt, 2, key.repository);
        bindInt(self, stmt, 3, @intCast(key.pull_request_id));
        bindInt(self, stmt, 4, @intCast(temp_id));
        return switch (try self.native(c.sqlite3_step(stmt), .step, @src())) {
            c.SQLITE_ROW => @intCast(c.sqlite3_column_int64(stmt, 0)),
            c.SQLITE_DONE => null,
            else => error.Step,
        };
    }

    /// Must be called inside a write transaction so a clean completion
    /// cannot remove the Draft between this check and the write.
    fn draftExists(self: *SqliteStore, key: RemoteReviewIdentity, local_id: TempId) SqliteError!bool {
        var stmt: ?*c.sqlite3_stmt = null;
        const sql = "SELECT EXISTS(SELECT 1 FROM drafts WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?);";
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindText(self, stmt, 1, key.workspace);
        bindText(self, stmt, 2, key.repository);
        bindInt(self, stmt, 3, @intCast(key.pull_request_id));
        bindInt(self, stmt, 4, @intCast(local_id));
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_ROW) return error.Step;
        return columnInt(stmt, 0) != 0;
    }

    /// Must be called inside a write transaction so an active SubmissionRun
    /// cannot appear between this check and the mutation.
    fn draftMutationLocked(self: *SqliteStore, key: RemoteReviewIdentity, local_id: TempId, incoming_target: ?CommentTarget) SqliteError!bool {
        var stmt: ?*c.sqlite3_stmt = null;
        const sql =
            \\SELECT
            \\  EXISTS(SELECT 1 FROM submission_runs r
            \\    JOIN submission_run_items i ON i.operation_id=r.operation_id
            \\    WHERE r.workspace=? AND r.repository=? AND r.pr_id=? AND r.state=0 AND i.temp_id=?),
            \\  COALESCE((SELECT target FROM drafts
            \\    WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?), -1),
            \\  COALESCE((SELECT state_kind FROM drafts
            \\    WHERE workspace=? AND repository=? AND pr_id=? AND local_id=?), -1);
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindText(self, stmt, 1, key.workspace);
        bindText(self, stmt, 2, key.repository);
        bindInt(self, stmt, 3, @intCast(key.pull_request_id));
        bindInt(self, stmt, 4, @intCast(local_id));
        bindText(self, stmt, 5, key.workspace);
        bindText(self, stmt, 6, key.repository);
        bindInt(self, stmt, 7, @intCast(key.pull_request_id));
        bindInt(self, stmt, 8, @intCast(local_id));
        bindText(self, stmt, 9, key.workspace);
        bindText(self, stmt, 10, key.repository);
        bindInt(self, stmt, 11, @intCast(key.pull_request_id));
        bindInt(self, stmt, 12, @intCast(local_id));
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_ROW) return error.Step;
        if (columnInt(stmt, 2) == 4) return true;
        _ = incoming_target;
        return columnInt(stmt, 0) != 0;
    }

    fn claimLegacyRows(self: *SqliteStore, key: RemoteReviewIdentity) SqliteError!void {
        var stmt: ?*c.sqlite3_stmt = null;
        const sql =
            \\UPDATE drafts SET workspace=?, repository=?
            \\ WHERE workspace='' AND repository='' AND pr_id=?;
        ;
        if (try self.native(c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null), .prepare, @src()) != c.SQLITE_OK) return error.Prepare;
        defer settled(self.native(c.sqlite3_finalize(stmt), .finalize, @src()));
        bindText(self, stmt, 1, key.workspace);
        bindText(self, stmt, 2, key.repository);
        bindInt(self, stmt, 3, @intCast(key.pull_request_id));
        if (try self.native(c.sqlite3_step(stmt), .step, @src()) != c.SQLITE_DONE) return error.Step;
    }

    fn rowToDraft(allocator: std.mem.Allocator, stmt: ?*c.sqlite3_stmt) !Draft {
        const parent: ?Parent = switch (columnInt(stmt, 3)) {
            1 => .{ .draft = @intCast(columnInt(stmt, 4)) },
            2 => .{ .comment = @intCast(columnInt(stmt, 4)) },
            else => null,
        };

        const path = if (parent == null) try columnTextDup(allocator, stmt, 5) else null;
        const scope_kind = if (c.sqlite3_column_type(stmt, 18) == c.SQLITE_NULL) null else columnInt(stmt, 18);
        var scope: ?bbr.review.CommentScope = null;
        var anchor: ?Anchor = null;
        if (parent == null) if (scope_kind) |kind| switch (kind) {
            0 => scope = .review,
            1 => scope = .{ .file = .{
                .path = path orelse return error.Step,
                .source_commit = (try columnTextDup(allocator, stmt, 19)) orelse return error.Step,
            } },
            2 => {
                anchor = .{
                    .path = path orelse return error.Step,
                    .from = columnOptU32(stmt, 6),
                    .to = columnOptU32(stmt, 7),
                    .commit = try columnTextDup(allocator, stmt, 8),
                    .start_from = columnOptU32(stmt, 13),
                    .start_to = columnOptU32(stmt, 14),
                };
                scope = .{ .@"inline" = anchor.? };
            },
            else => return error.Step,
        };

        const state: DraftState = switch (columnInt(stmt, 10)) {
            2 => .{ .posted = @intCast(columnInt(stmt, 11)) },
            3 => .{ .failed = apiErrorFromName((try columnTextDup(allocator, stmt, 12)) orelse "") },
            4 => .outcome_unknown,
            1 => .submitting,
            else => .draft,
        };

        const snapshot = if (try columnTextDup(allocator, stmt, 15)) |text| bbr.review.AnchorSnapshot{
            .text = text,
            .selection_start = @intCast(columnInt(stmt, 16)),
            .selection_len = @intCast(columnInt(stmt, 17)),
        } else null;

        return .{
            .local_id = @intCast(columnInt(stmt, 0)),
            .kind = @enumFromInt(columnInt(stmt, 1)),
            .target = @enumFromInt(columnInt(stmt, 2)),
            .scope = scope,
            .anchor = anchor,
            .snapshot = snapshot,
            .parent = parent,
            .body = (try columnTextDup(allocator, stmt, 9)) orelse "",
            .state = state,
        };
    }
};

// --- binding helpers --------------------------------------------------------

fn bindInt(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, idx: c_int, v: i64) void {
    settled(self.native(c.sqlite3_bind_int64(stmt, idx, v), .bind, @src()));
}
fn bindNull(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, idx: c_int) void {
    settled(self.native(c.sqlite3_bind_null(stmt, idx), .bind, @src()));
}
fn bindText(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, idx: c_int, s: []const u8) void {
    // SQLITE_STATIC: don't copy. Safe here — `s` (a Draft's borrowed slice)
    // stays valid through the `step` that reads it, before we finalize/return.
    settled(self.native(c.sqlite3_bind_text(stmt, idx, s.ptr, @intCast(s.len), null), .bind, @src()));
}
/// Binds `?1` to `?7` in the column order of `file_read_receipts`. The
/// columns of the other review kind hold zero and empty text.
fn bindReviewIdentity(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, identity: ReviewIdentity) void {
    switch (identity) {
        .remote => |remote| {
            bindInt(self, stmt, 1, 0);
            bindText(self, stmt, 2, remote.workspace);
            bindText(self, stmt, 3, remote.repository);
            bindInt(self, stmt, 4, @intCast(remote.pull_request_id));
            bindInt(self, stmt, 5, 0);
            bindText(self, stmt, 6, "");
            bindText(self, stmt, 7, "");
        },
        .local => |local| {
            bindInt(self, stmt, 1, 1);
            bindText(self, stmt, 2, "");
            bindText(self, stmt, 3, "");
            bindInt(self, stmt, 4, 0);
            bindInt(self, stmt, 5, @intCast(local.repository_id));
            bindText(self, stmt, 6, local.base_ref);
            bindText(self, stmt, 7, local.source_ref);
        },
    }
}
fn bindOptText(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, idx: c_int, s: ?[]const u8) void {
    if (s) |v| bindText(self, stmt, idx, v) else bindNull(self, stmt, idx);
}
fn bindOptU32(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, idx: c_int, v: ?u32) void {
    if (v) |x| bindInt(self, stmt, idx, @intCast(x)) else bindNull(self, stmt, idx);
}
fn bindSubmissionOutcome(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, outcome: SubmissionOutcome) void {
    switch (outcome) {
        .posted => |id| {
            bindInt(self, stmt, 1, 2);
            bindInt(self, stmt, 2, @intCast(id));
            bindNull(self, stmt, 3);
        },
        .failed => |err| {
            bindInt(self, stmt, 1, 3);
            bindNull(self, stmt, 2);
            bindText(self, stmt, 3, @errorName(err));
        },
        .outcome_unknown => {
            bindInt(self, stmt, 1, 4);
            bindNull(self, stmt, 2);
            bindNull(self, stmt, 3);
        },
    }
}
fn bindSubmissionPendingState(self: *SqliteStore, stmt: ?*c.sqlite3_stmt, state: SubmissionPendingState) void {
    switch (state) {
        .draft => {
            bindInt(self, stmt, 1, 0);
            bindNull(self, stmt, 2);
            bindNull(self, stmt, 3);
        },
        .failed => |err| {
            bindInt(self, stmt, 1, 3);
            bindNull(self, stmt, 2);
            bindText(self, stmt, 3, @errorName(err));
        },
        .outcome_unknown => {
            bindInt(self, stmt, 1, 4);
            bindNull(self, stmt, 2);
            bindNull(self, stmt, 3);
        },
    }
}

// --- column helpers ---------------------------------------------------------

fn columnInt(stmt: ?*c.sqlite3_stmt, col: c_int) i64 {
    return c.sqlite3_column_int64(stmt, col);
}
fn columnOptU32(stmt: ?*c.sqlite3_stmt, col: c_int) ?u32 {
    if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) return null;
    return @intCast(c.sqlite3_column_int64(stmt, col));
}
/// Dupe a TEXT column into `allocator`, or null if the column is NULL.
fn columnTextDup(allocator: std.mem.Allocator, stmt: ?*c.sqlite3_stmt, col: c_int) !?[]const u8 {
    if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) return null;
    const ptr = c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    if (ptr == null) return try allocator.dupe(u8, "");
    return try allocator.dupe(u8, ptr[0..len]);
}

/// Map a persisted ApiError name back to the error value. Unknown names (a
/// forward-incompatible db) degrade to `UnexpectedStatus` rather than crashing.
fn apiErrorFromName(name: []const u8) ApiError {
    const table = [_]struct { n: []const u8, e: ApiError }{
        .{ .n = "Unauthorized", .e = error.Unauthorized },
        .{ .n = "Forbidden", .e = error.Forbidden },
        .{ .n = "BadRequest", .e = error.BadRequest },
        .{ .n = "NotFound", .e = error.NotFound },
        .{ .n = "Conflict", .e = error.Conflict },
        .{ .n = "RateLimited", .e = error.RateLimited },
        .{ .n = "ServerError", .e = error.ServerError },
        .{ .n = "MalformedResponse", .e = error.MalformedResponse },
        .{ .n = "UnexpectedStatus", .e = error.UnexpectedStatus },
    };
    for (table) |row| {
        if (std.mem.eql(u8, row.n, name)) return row.e;
    }
    return error.UnexpectedStatus;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
const testing = std.testing;

fn testReviewKey(pull_request_id: u64) RemoteReviewIdentity {
    return .{ .workspace = "workspace", .repository = "repo", .pull_request_id = pull_request_id };
}

test "diagnostics SQLite records each real open exec prepare bind and step code once without SQL" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", home);
    var sink = bbr.diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const diagnostic = sink.handle(.persistence, .{ .command_id = 81, .draft_id = 82 });
    try testing.expectError(error.Reported, SqliteStore.openDiagnostic(home, diagnostic));
    var db = try SqliteStore.openDiagnostic(":memory:", diagnostic);
    defer db.deinit();
    try testing.expectError(error.Reported, db.exec("SELECT private_missing_column;"));
    try db.exec("DROP TABLE drafts;");
    try testing.expectError(error.Reported, db.store().load(testing.allocator, testReviewKey(7)));
    try db.exec("CREATE TABLE private_table(value INTEGER PRIMARY KEY); INSERT INTO private_table VALUES(1);");
    var stmt: ?*c.sqlite3_stmt = null;
    try testing.expectEqual(c.SQLITE_OK, try db.native(c.sqlite3_prepare_v2(db.db, "INSERT INTO private_table VALUES(?);", -1, &stmt, null), .prepare, @src()));
    bindInt(&db, stmt, 999, 1);
    bindInt(&db, stmt, 1, 1);
    try testing.expectError(error.Reported, db.native(c.sqlite3_step(stmt), .step, @src()));
    try testing.expectEqual(@as(u64, 5), sink.sequence);
    // The finalize repeats the step's error, which has its record.
    try testing.expectError(error.Reported, db.native(c.sqlite3_finalize(stmt), .finalize, @src()));
    try testing.expectEqual(@as(u64, 5), sink.sequence);
    const locked_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/locked.db", .{home}, 0);
    defer testing.allocator.free(locked_path);
    var owner = try SqliteStore.openDiagnostic(locked_path, diagnostic);
    defer owner.deinit();
    var contender = try SqliteStore.openDiagnostic(locked_path, diagnostic);
    defer contender.deinit();
    try owner.exec("BEGIN EXCLUSIVE;");
    try testing.expectError(error.Reported, contender.exec("CREATE TABLE private_blocked(value INTEGER);"));
    try testing.expectEqual(@as(u64, 6), sink.sequence);
    try owner.exec("ROLLBACK;");
    _ = sink.setEnabled(false);
    var dir = try tmp.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(8192));
    defer testing.allocator.free(bytes);
    for ([_][]const u8{ "phase=open", "result=14 extended=14", "phase=exec", "phase=prepare", "result=1 extended=1", "phase=bind", "result=25 extended=25", "phase=step", "result=19 extended=1555", "result=5 extended=5", "command_id=81", "draft_id=82", "source=persist/sqlite_store.zig:" }) |needle|
        try testing.expect(std.mem.indexOf(u8, bytes, needle) != null);
    for ([_][]const u8{ "private_", "SELECT", "INSERT", "workspace", home }) |secret|
        try testing.expect(std.mem.indexOf(u8, bytes, secret) == null);
}

test "in-memory round-trip preserves fields, anchor, parent, and state" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();

    try store.put(testReviewKey(7), .{
        .local_id = 1,
        .kind = .comment,
        .target = .bitbucket,
        .anchor = .{ .path = "src/f.zig", .from = 3, .to = 12, .start_to = 9, .commit = "deadbeef" },
        .snapshot = .{ .text = "before\nselected\nafter", .selection_start = 1, .selection_len = 1 },
        .body = "needs a test",
        .state = .{ .posted = 555 },
    });
    try store.put(testReviewKey(7), .{
        .local_id = 2,
        .kind = .comment,
        .parent = .{ .draft = 1 },
        .body = "agreed",
        .state = .{ .failed = error.RateLimited },
    });
    try store.put(testReviewKey(7), .{
        .local_id = 3,
        .kind = .comment,
        .body = "unknown outcome",
        .state = .outcome_unknown,
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try store.load(arena.allocator(), testReviewKey(7));

    try testing.expectEqual(@as(usize, 3), drafts.len);
    const d0 = drafts[0];
    try testing.expect(d0.kind == .comment);
    try testing.expectEqualStrings("src/f.zig", d0.anchor.?.path);
    try testing.expectEqual(@as(?u32, 3), d0.anchor.?.from);
    try testing.expectEqual(@as(?u32, 12), d0.anchor.?.to);
    try testing.expectEqual(@as(?u32, 9), d0.anchor.?.start_to); // range top round-trips
    try testing.expect(d0.anchor.?.start_from == null);
    try testing.expect(d0.anchor.?.isRange());
    try testing.expectEqualStrings("deadbeef", d0.anchor.?.commit.?);
    try testing.expectEqualStrings("before\nselected\nafter", d0.snapshot.?.text);
    try testing.expectEqual(@as(u32, 1), d0.snapshot.?.selection_start);
    try testing.expectEqual(@as(u32, 1), d0.snapshot.?.selection_len);
    try testing.expectEqualStrings("needs a test", d0.body);
    try testing.expectEqual(@as(CommentId, 555), d0.state.posted);

    const d1 = drafts[1];
    try testing.expect(d1.kind == .comment);
    try testing.expect(d1.parent.? == .draft and d1.parent.?.draft == 1);
    try testing.expect(d1.anchor == null);
    try testing.expectEqual(ApiError.RateLimited, d1.state.failed);
    try testing.expect(drafts[2].state == .outcome_unknown);
}

test "editing a persisted Draft body keeps every other authored fact" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(11);
    try store.put(key, .{
        .local_id = 3,
        .kind = .suggestion,
        .scope = .{ .@"inline" = .{ .path = "src/f.zig", .to = 12, .start_to = 9, .commit = "deadbeef" } },
        .snapshot = .{ .text = "before\nselected\nafter", .selection_start = 1, .selection_len = 1 },
        .body = "```suggestion\nold\n```",
        .state = .{ .failed = error.ServerError },
    });
    try store.put(key, .{ .local_id = 4, .kind = .comment, .parent = .{ .draft = 3 }, .body = "reply" });

    try store.editDraftBody(key, .{
        .temp_id = 3,
        .expected_kind = .suggestion,
        .expected_parent = null,
        .body = "```suggestion\nnew\n```",
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try store.load(arena.allocator(), key);
    const edited = drafts[0];
    try testing.expectEqual(@as(TempId, 3), edited.local_id);
    try testing.expect(edited.kind == .suggestion);
    try testing.expectEqualStrings("```suggestion\nnew\n```", edited.body);
    try testing.expect(edited.state == .draft); // a real change retries as a fresh Draft
    try testing.expectEqualStrings("src/f.zig", edited.scope.?.@"inline".path);
    try testing.expectEqual(@as(?u32, 12), edited.scope.?.@"inline".to);
    try testing.expectEqual(@as(?u32, 9), edited.scope.?.@"inline".start_to);
    try testing.expectEqualStrings("deadbeef", edited.scope.?.@"inline".commit.?);
    try testing.expectEqualStrings("before\nselected\nafter", edited.snapshot.?.text);
    try testing.expectEqualStrings("reply", drafts[1].body);
    try testing.expect(drafts[1].parent.? == .draft and drafts[1].parent.?.draft == 3);
}

test "a persisted edit refuses unknown, mismatched, in-flight, and run-owned Drafts" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(12);
    const other: RemoteReviewIdentity = .{ .workspace = "workspace", .repository = "other", .pull_request_id = 12 };
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "participant" });
    try store.put(key, .{ .local_id = 2, .kind = .comment, .body = "bystander" });
    try store.put(key, .{ .local_id = 3, .kind = .comment, .body = "posted", .state = .{ .posted = 90 } });
    const edit: DraftBodyEdit = .{ .temp_id = 1, .expected_kind = .comment, .expected_parent = null, .body = "changed" };

    try testing.expectError(error.DraftNotFound, store.editDraftBody(key, .{
        .temp_id = 77,
        .expected_kind = .comment,
        .expected_parent = null,
        .body = "changed",
    }));
    try testing.expectError(error.DraftNotFound, store.editDraftBody(other, edit));
    try testing.expectError(error.DraftEditConflict, store.editDraftBody(key, .{
        .temp_id = 1,
        .expected_kind = .comment,
        .expected_parent = .{ .draft = 2 },
        .body = "changed",
    }));
    try testing.expectError(error.DraftNotEditable, store.editDraftBody(key, .{
        .temp_id = 3,
        .expected_kind = .comment,
        .expected_parent = null,
        .body = "changed",
    }));

    _ = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});
    try testing.expectError(error.DraftLocked, store.editDraftBody(key, edit));
    try store.editDraftBody(key, .{ .temp_id = 2, .expected_kind = .comment, .expected_parent = null, .body = "still mine" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try store.load(arena.allocator(), key);
    try testing.expectEqualStrings("participant", drafts[0].body);
    try testing.expectEqualStrings("still mine", drafts[1].body);
}

test "a persisted re-anchor replaces the Anchor and snapshot and survives reopening" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/reanchor.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    const key = testReviewKey(14);
    {
        var s = try SqliteStore.open(path);
        defer s.deinit();
        const store = s.store();
        try store.put(key, .{
            .local_id = 1,
            .kind = .comment,
            .scope = .{ .@"inline" = .{ .path = "src/f.zig", .to = 12, .start_to = 9, .commit = "source" } },
            .snapshot = .{ .text = "authored", .selection_start = 0, .selection_len = 1 },
            .body = "unchanged prose",
            .state = .{ .failed = error.ServerError },
        });
        try store.put(key, .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "reply" });

        try testing.expectError(error.DraftNotAnchorable, store.reanchorDraft(key, .{
            .temp_id = 2,
            .expected_kind = .comment,
            .anchor = .{ .path = "src/f.zig", .to = 3, .commit = "source" },
        }));
        try store.reanchorDraft(key, .{
            .temp_id = 1,
            .expected_kind = .comment,
            .anchor = .{ .path = "src/g.zig", .start_from = 2, .from = 4, .commit = "base" },
            .snapshot = .{ .text = "repaired", .selection_start = 1, .selection_len = 3 },
        });
    }
    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try reopened.store().load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 2), drafts.len);
    const root = drafts[0];
    try testing.expectEqualStrings("unchanged prose", root.body);
    try testing.expect(root.state == .draft);
    try testing.expectEqualStrings("src/g.zig", root.scope.?.@"inline".path);
    try testing.expectEqual(@as(?u32, 4), root.scope.?.@"inline".from);
    try testing.expectEqual(@as(?u32, 2), root.scope.?.@"inline".start_from);
    try testing.expectEqual(@as(?u32, null), root.scope.?.@"inline".to);
    try testing.expectEqual(@as(?u32, null), root.scope.?.@"inline".start_to);
    try testing.expectEqualStrings("base", root.scope.?.@"inline".commit.?);
    try testing.expectEqualStrings("repaired", root.snapshot.?.text);
    try testing.expect(drafts[1].parent.? == .draft and drafts[1].parent.?.draft == 1);
}

test "a persisted re-anchor refuses locked, mismatched, and invalid shapes" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(15);
    const valid: Anchor = .{ .path = "f.zig", .to = 3, .commit = "source" };
    try store.put(key, .{
        .local_id = 1,
        .kind = .comment,
        .scope = .{ .@"inline" = .{ .path = "f.zig", .to = 1, .commit = "source" } },
        .body = "root",
    });
    try store.put(key, .{ .local_id = 2, .kind = .comment, .scope = .review, .body = "review level" });
    try store.put(key, .{
        .local_id = 3,
        .kind = .comment,
        .scope = .{ .@"inline" = .{ .path = "f.zig", .to = 1, .commit = "source" } },
        .body = "posted",
        .state = .{ .posted = 90 },
    });

    try testing.expectError(error.DraftNotFound, store.reanchorDraft(key, .{ .temp_id = 77, .expected_kind = .comment, .anchor = valid }));
    try testing.expectError(error.DraftNotAnchorable, store.reanchorDraft(key, .{ .temp_id = 2, .expected_kind = .comment, .anchor = valid }));
    try testing.expectError(error.DraftNotEditable, store.reanchorDraft(key, .{ .temp_id = 3, .expected_kind = .comment, .anchor = valid }));
    try testing.expectError(error.DraftEditConflict, store.reanchorDraft(key, .{ .temp_id = 1, .expected_kind = .suggestion, .anchor = valid }));
    try testing.expectError(error.InvalidAnchor, store.reanchorDraft(key, .{
        .temp_id = 1,
        .expected_kind = .comment,
        .anchor = .{ .path = "f.zig", .start_to = 1, .to = 31, .commit = "source" },
    }));

    _ = try store.beginSubmission(key, "source", &.{.{ .temp_id = 1, .parent = null }});
    try testing.expectError(error.DraftLocked, store.reanchorDraft(key, .{ .temp_id = 1, .expected_kind = .comment, .anchor = valid }));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try store.load(arena.allocator(), key);
    try testing.expectEqual(@as(?u32, 1), drafts[0].scope.?.@"inline".to);
}

test "a persisted subtree deletion removes every descendant and stays deleted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/delete.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    const key = testReviewKey(16);
    {
        var s = try SqliteStore.open(path);
        defer s.deinit();
        const store = s.store();
        try store.put(key, .{
            .local_id = 1,
            .kind = .comment,
            .scope = .{ .@"inline" = .{ .path = "f.zig", .to = 3, .commit = "source" } },
            .snapshot = .{ .text = "authored", .selection_start = 0, .selection_len = 1 },
            .body = "root",
        });
        try store.put(key, .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "reply" });
        try store.put(key, .{ .local_id = 3, .kind = .comment, .parent = .{ .draft = 2 }, .body = "deep reply" });
        try store.put(key, .{ .local_id = 4, .kind = .comment, .body = "bystander" });

        try store.deleteDraftSubtree(key, .{
            .root_temp_id = 1,
            .expected_parent = null,
            .cascade = &.{ 1, 2, 3 },
        });
        // TempIds are never reused, including when the deleted subtree held the
        // highest id and no counter row had ever been written.
        try store.deleteDraftSubtree(key, .{ .root_temp_id = 4, .expected_parent = null, .cascade = &.{4} });
        try testing.expectEqual(@as(TempId, 5), try store.reserveTempId(key));
        try store.put(key, .{ .local_id = 5, .kind = .comment, .body = "successor" });
    }
    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try reopened.store().load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 1), drafts.len);
    try testing.expectEqualStrings("successor", drafts[0].body);
    try testing.expectEqual(@as(TempId, 5), drafts[0].local_id);
    // The pinned counter is durable, so reopening cannot re-derive a lower
    // floor from the surviving rows either.
    try testing.expectEqual(@as(TempId, 6), try reopened.store().reserveTempId(key));
}

test "a persisted deletion refuses a mismatched cascade, immutable member, or run participant" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(17);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "root" });
    try store.put(key, .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "reply" });
    try store.put(key, .{ .local_id = 3, .kind = .comment, .body = "bystander" });
    try store.put(key, .{ .local_id = 4, .kind = .comment, .body = "published root" });
    try store.put(key, .{ .local_id = 5, .kind = .comment, .parent = .{ .draft = 4 }, .body = "published reply", .state = .{ .posted = 90 } });

    try testing.expectError(error.DraftNotFound, store.deleteDraftSubtree(key, .{ .root_temp_id = 77, .expected_parent = null, .cascade = &.{77} }));
    try testing.expectError(error.DraftEditConflict, store.deleteDraftSubtree(key, .{ .root_temp_id = 2, .expected_parent = null, .cascade = &.{2} }));
    // An incomplete cascade would strand the Reply; a padded one names a Draft
    // outside the closure. Both counts and membership are rechecked.
    try testing.expectError(error.DraftCascadeConflict, store.deleteDraftSubtree(key, .{ .root_temp_id = 1, .expected_parent = null, .cascade = &.{1} }));
    try testing.expectError(error.DraftCascadeConflict, store.deleteDraftSubtree(key, .{ .root_temp_id = 1, .expected_parent = null, .cascade = &.{ 1, 3 } }));
    try testing.expectError(error.DraftCascadeConflict, store.deleteDraftSubtree(key, .{ .root_temp_id = 1, .expected_parent = null, .cascade = &.{ 1, 2, 3 } }));
    try testing.expectError(error.DraftNotEditable, store.deleteDraftSubtree(key, .{ .root_temp_id = 4, .expected_parent = null, .cascade = &.{ 4, 5 } }));

    _ = try store.beginSubmission(key, "source", &.{.{ .temp_id = 1, .parent = null }});
    try testing.expectError(error.DraftLocked, store.deleteDraftSubtree(key, .{ .root_temp_id = 1, .expected_parent = null, .cascade = &.{ 1, 2 } }));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 5), (try store.load(arena.allocator(), key)).len);
}

test "a persisted edit survives reopening the database" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/edit.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    const key = testReviewKey(13);
    {
        var s = try SqliteStore.open(path);
        defer s.deinit();
        try s.store().put(key, .{ .local_id = 1, .kind = .comment, .body = "original" });
        try s.store().editDraftBody(key, .{
            .temp_id = 1,
            .expected_kind = .comment,
            .expected_parent = null,
            .body = "persisted edit",
        });
    }
    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try reopened.store().load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 1), drafts.len);
    try testing.expectEqualStrings("persisted edit", drafts[0].body);
}

test "SQLite round-trip preserves exhaustive root scope and File authored commit" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    try store.put(testReviewKey(8), .{ .local_id = 1, .kind = .comment, .scope = .review, .body = "review" });
    try store.put(testReviewKey(8), .{ .local_id = 2, .kind = .comment, .scope = .{ .file = .{ .path = "src/f.zig", .source_commit = "source-abc" } }, .body = "file" });
    try store.put(testReviewKey(8), .{ .local_id = 3, .kind = .comment, .scope = .{ .@"inline" = .{ .path = "src/f.zig", .to = 7, .commit = "source-abc" } }, .body = "line" });
    try store.put(testReviewKey(8), .{ .local_id = 4, .kind = .comment, .scope = .review, .parent = .{ .draft = 2 }, .body = "reply" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try store.load(arena.allocator(), testReviewKey(8));
    try testing.expect(drafts[0].scope.? == .review);
    try testing.expect(drafts[1].scope.? == .file);
    try testing.expectEqualStrings("src/f.zig", drafts[1].scope.?.file.path);
    try testing.expectEqualStrings("source-abc", drafts[1].scope.?.file.source_commit);
    try testing.expect(drafts[2].scope.? == .@"inline");
    try testing.expectEqual(@as(?u32, 7), drafts[2].scope.?.@"inline".to);
    try testing.expect(drafts[3].scope == null);
}

test "put replaces on key and scopes to the PR" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();

    try store.put(testReviewKey(1), .{ .local_id = 1, .kind = .comment, .body = "first" });
    try store.put(testReviewKey(1), .{ .local_id = 1, .kind = .comment, .body = "edited" }); // replace
    try store.put(testReviewKey(1), .{ .local_id = 2, .kind = .comment, .body = "second" });
    try store.put(testReviewKey(2), .{ .local_id = 1, .kind = .comment, .body = "other pr" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try store.load(arena.allocator(), testReviewKey(1));
    try testing.expectEqual(@as(usize, 2), drafts.len);
    try testing.expectEqualStrings("edited", drafts[0].body);
}

test "identical PullRequestIds remain isolated by Repository in SQLite" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const alpha: RemoteReviewIdentity = .{ .workspace = "ws", .repository = "alpha", .pull_request_id = 7 };
    const beta: RemoteReviewIdentity = .{ .workspace = "ws", .repository = "beta", .pull_request_id = 7 };

    try store.put(alpha, .{ .local_id = 1, .kind = .comment, .body = "alpha" });
    try store.put(beta, .{ .local_id = 1, .kind = .comment, .body = "beta" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alpha_drafts = try store.load(arena.allocator(), alpha);
    const beta_drafts = try store.load(arena.allocator(), beta);
    try testing.expectEqual(@as(usize, 1), alpha_drafts.len);
    try testing.expectEqual(@as(usize, 1), beta_drafts.len);
    try testing.expectEqualStrings("alpha", alpha_drafts[0].body);
    try testing.expectEqualStrings("beta", beta_drafts[0].body);
}

test "v2 rows are migrated and claimed by the first repository load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/v2.db", .{&tmp.sub_path}, 0);

    var legacy: ?*c.sqlite3 = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(path.ptr, &legacy, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null));
    defer {
        if (legacy) |db| _ = c.sqlite3_close(db);
    }
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(legacy, schema_v1, null, null, null));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(legacy,
        \\ALTER TABLE drafts ADD COLUMN anchor_start_from INTEGER;
        \\ALTER TABLE drafts ADD COLUMN anchor_start_to INTEGER;
        \\INSERT INTO drafts (pr_id, local_id, kind, target, parent_kind, body, state_kind)
        \\ VALUES (42, 1, 0, 0, 0, 'legacy review', 0);
        \\INSERT INTO drafts (pr_id, local_id, kind, target, parent_kind, body, state_kind, anchor_path, anchor_to, anchor_commit)
        \\ VALUES (42, 2, 1, 0, 0, 'legacy inline', 0, 'src/f.zig', 9, 'old-source');
        \\INSERT INTO drafts (pr_id, local_id, kind, target, parent_kind, parent_id, body, state_kind, anchor_path, anchor_to)
        \\ VALUES (42, 3, 2, 0, 1, 2, 'legacy reply', 0, 'wire-echo', 99);
        \\PRAGMA user_version = 2;
    , null, null, null));
    _ = c.sqlite3_close(legacy.?);
    legacy = null;

    var upgraded = try SqliteStore.open(path);
    defer upgraded.deinit();
    const key: RemoteReviewIdentity = .{ .workspace = "ws", .repository = "repo", .pull_request_id = 42 };
    const drafts = try upgraded.store().load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 3), drafts.len);
    try testing.expectEqualStrings("legacy review", drafts[0].body);
    try testing.expect(drafts[0].scope.? == .review);
    try testing.expect(drafts[1].scope.? == .@"inline");
    try testing.expectEqualStrings("src/f.zig", drafts[1].scope.?.@"inline".path);
    try testing.expectEqualStrings("old-source", drafts[1].scope.?.@"inline".commit.?);
    try testing.expect(drafts[2].scope == null);

    const other: RemoteReviewIdentity = .{ .workspace = "ws", .repository = "other", .pull_request_id = 42 };
    const other_drafts = try upgraded.store().load(arena.allocator(), other);
    try testing.expectEqual(@as(usize, 0), other_drafts.len);
}

test "drafts survive closing and reopening the database (resume)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // tmpDir lives at .zig-cache/tmp/<sub_path> relative to cwd; SQLite opens
    // the file relative to cwd, and tmp.cleanup() removes the whole subtree.
    const path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/pending.db", .{&tmp.sub_path}, 0);

    {
        var s = try SqliteStore.open(path);
        defer s.deinit();
        const store = s.store();
        try store.put(testReviewKey(42), .{ .local_id = 1, .kind = .comment, .body = "persist me" });
        try store.put(testReviewKey(42), .{ .local_id = 2, .kind = .comment, .parent = .{ .comment = 900 }, .body = "reply to remote" });
    }

    // Reopen: a fresh handle over the same file resumes the review.
    var s2 = try SqliteStore.open(path);
    defer s2.deinit();
    var review = try s2.store().loadReview(a, testReviewKey(42));
    try testing.expectEqual(@as(usize, 2), review.drafts.items.len);
    try testing.expectEqualStrings("persist me", review.get(1).?.body);
    try testing.expect(review.get(2).?.parent.? == .comment);
    // next_id resumes past the loaded drafts.
    const fresh = try review.add(a, .{ .kind = .comment, .body = "new" });
    try testing.expectEqual(@as(TempId, 3), fresh);
}

test "Submission checkpoint survives closing and reopening the database" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/submission.db", .{&tmp.sub_path}, 0);
    const key = testReviewKey(42);
    var operation_id: OperationId = undefined;

    {
        var s = try SqliteStore.open(path);
        defer s.deinit();
        const store = s.store();
        try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "first" });
        try store.put(key, .{ .local_id = 2, .kind = .comment, .body = "second", .state = .{ .failed = error.ServerError } });
        operation_id = try store.beginSubmission(key, "source-commit", &.{ .{ .temp_id = 1, .parent = null }, .{ .temp_id = 2, .parent = null } });
        try store.checkpointSubmission(operation_id, key, 1, .{ .posted = 900 }, 2);
    }

    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    const store = reopened.store();
    const run = (try store.activeSubmission(arena.allocator())).?;
    try testing.expectEqual(operation_id, run.operation_id);
    try testing.expectEqual(@as(?TempId, 2), run.current_temp_id);
    const drafts = try store.load(arena.allocator(), key);
    try testing.expectEqual(@as(CommentId, 900), drafts[0].state.posted);
    try testing.expect(drafts[1].state == .submitting);

    try store.checkpointSubmission(operation_id, key, 2, .{ .posted = 901 }, null);
    try store.completeSubmission(operation_id, key, .clean);
    try testing.expect((try store.activeSubmission(arena.allocator())) == null);
    const after_completion = try store.load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 0), after_completion.len);
}

test "SQLite clean completion durably remaps surviving Replies and rolls back a failed removal" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/reply-parent.db", .{&tmp.sub_path}, 0);
    const key = testReviewKey(7);
    const other = testReviewKey(8);
    const other_repository: RemoteReviewIdentity = .{ .workspace = "workspace", .repository = "other", .pull_request_id = 7 };
    const other_workspace: RemoteReviewIdentity = .{ .workspace = "other", .repository = "repo", .pull_request_id = 7 };
    {
        var sqlite = try SqliteStore.open(path);
        defer sqlite.deinit();
        const store = sqlite.store();
        try store.put(other_repository, .{ .local_id = 1, .kind = .comment, .body = "other repository parent", .state = .{ .posted = 910 } });
        try store.put(other_repository, .{ .local_id = 2, .kind = .comment, .body = "other repository Reply", .parent = .{ .draft = 1 } });
        try store.put(other_workspace, .{ .local_id = 1, .kind = .comment, .body = "other Workspace parent", .state = .{ .posted = 920 } });
        try store.put(other_workspace, .{ .local_id = 2, .kind = .comment, .body = "other Workspace Reply", .parent = .{ .draft = 1 } });
        try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "parent" });
        try store.put(key, .{ .local_id = 4, .kind = .comment, .body = "omitted posted parent", .state = .{ .posted = 904 } });
        try store.put(key, .{ .local_id = 6, .kind = .comment, .body = "second parent" });
        const operation_id = try store.beginSubmission(key, "source", &.{ .{ .temp_id = 1, .parent = null }, .{ .temp_id = 6, .parent = null } });
        try store.put(key, .{ .local_id = 2, .kind = .comment, .body = "later Reply", .parent = .{ .draft = 1 } });
        try store.put(key, .{ .local_id = 3, .kind = .comment, .body = "nested Reply", .parent = .{ .draft = 2 } });
        try store.put(key, .{ .local_id = 5, .kind = .comment, .body = "omitted Reply", .parent = .{ .draft = 4 } });
        try store.put(key, .{ .local_id = 7, .kind = .comment, .body = "second Reply", .parent = .{ .draft = 6 } });
        try store.put(other, .{ .local_id = 1, .kind = .comment, .body = "other Review parent", .state = .{ .posted = 930 } });
        try store.put(other, .{ .local_id = 2, .kind = .comment, .body = "other Review", .parent = .{ .draft = 1 } });
        try store.checkpointSubmission(operation_id, key, 1, .{ .posted = 900 }, 6);
        try store.checkpointSubmission(operation_id, key, 6, .{ .posted = 906 }, null);
        try sqlite.exec("CREATE TRIGGER fail_removal BEFORE DELETE ON drafts BEGIN SELECT RAISE(ABORT, 'test failure'); END;");
        try testing.expectError(error.Reported, store.completeSubmission(operation_id, key, .clean));
        const unchanged = try store.loadReview(arena.allocator(), key);
        try testing.expectEqual(@as(CommentId, 900), unchanged.getConst(1).?.state.posted);
        try testing.expectEqualDeep(bbr.review.draft.Parent{ .draft = 1 }, unchanged.getConst(2).?.parent.?);
        try testing.expect((try store.activeSubmission(arena.allocator())) != null);
        try sqlite.exec("DROP TRIGGER fail_removal;");
        try store.completeSubmission(operation_id, key, .clean);
    }
    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    const store = reopened.store();
    const review = try store.loadReview(arena.allocator(), key);
    try testing.expect(review.getConst(1) == null);
    try testing.expect(review.getConst(6) == null);
    try testing.expectEqualDeep(bbr.review.draft.Parent{ .comment = 906 }, review.getConst(7).?.parent.?);
    try testing.expectEqualDeep(bbr.review.draft.Parent{ .comment = 900 }, review.getConst(2).?.parent.?);
    try testing.expect(review.getConst(2).?.state == .draft);
    try testing.expectEqualDeep(bbr.review.draft.Parent{ .draft = 2 }, review.getConst(3).?.parent.?);
    try testing.expectEqualDeep(bbr.review.draft.Parent{ .draft = 4 }, review.getConst(5).?.parent.?);
    const other_drafts = try store.load(arena.allocator(), other);
    try testing.expectEqualDeep(bbr.review.draft.Parent{ .draft = 1 }, other_drafts[1].parent.?);
    for ([_]RemoteReviewIdentity{ other_repository, other_workspace }) |unrelated| {
        const unrelated_review = try store.loadReview(arena.allocator(), unrelated);
        try testing.expect(unrelated_review.getConst(1) != null);
        try testing.expectEqualDeep(bbr.review.draft.Parent{ .draft = 1 }, unrelated_review.getConst(2).?.parent.?);
    }
    try testing.expect((try store.activeSubmission(arena.allocator())) == null);
}

test "SQLite clean completion never hands a posted Draft's TempId to the next Draft" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(7);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "posted" });
    const operation_id = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});
    try store.checkpointSubmission(operation_id, key, 1, .{ .posted = 900 }, null);

    try store.completeSubmission(operation_id, key, .clean);

    try testing.expectEqual(@as(TempId, 2), try store.reserveTempId(key));
}

test "SQLite gives a Reply to a Draft that another process posted the posted CommentId" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/posted-parent.db", .{&tmp.sub_path}, 0);
    const key = testReviewKey(7);
    {
        var completing = try SqliteStore.open(path);
        defer completing.deinit();
        const store = completing.store();
        try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "posted" });
        const operation_id = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});
        try store.checkpointSubmission(operation_id, key, 1, .{ .posted = 900 }, null);
        try store.completeSubmission(operation_id, key, .clean);
    }
    var stale = try SqliteStore.open(path);
    defer stale.deinit();
    const store = stale.store();

    const stored = try store.putResolvingParent(key, .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "reply" });
    try testing.expectEqualDeep(Parent{ .comment = 900 }, stored.?);
    const drafts = try store.load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 1), drafts.len);
    try testing.expectEqualDeep(Parent{ .comment = 900 }, drafts[0].parent.?);
    try testing.expectError(error.DraftParentMissing, store.put(testReviewKey(8), .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "other Review" }));
}

test "SQLite refuses a Reply to a Draft that another process deleted" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(7);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "deleted" });
    try store.deleteDraftSubtree(key, .{ .root_temp_id = 1, .expected_parent = null, .cascade = &.{1} });

    try testing.expectError(error.DraftParentMissing, store.put(key, .{ .local_id = 2, .kind = .comment, .parent = .{ .draft = 1 }, .body = "reply" }));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 0), (try store.load(arena.allocator(), key)).len);
}

test "a rejected SQLite Submission checkpoint rolls back its completed outcome" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(7);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "first" });
    const operation_id = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});

    try testing.expectError(error.InvalidSubmissionCheckpoint, store.checkpointSubmission(operation_id, key, 1, .{ .posted = 900 }, 99));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const run = (try store.activeSubmission(arena.allocator())).?;
    try testing.expectEqual(@as(?TempId, 1), run.current_temp_id);
    const drafts = try store.load(arena.allocator(), key);
    try testing.expect(drafts[0].state == .submitting);
}

test "SQLite locks Bitbucket Draft mutation during an active Submission" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(7);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "remote" });
    try store.put(key, .{ .local_id = 2, .kind = .comment, .target = .local, .body = "local" });
    _ = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});

    try store.put(key, .{ .local_id = 2, .kind = .comment, .target = .local, .body = "changed local" });
}

test "SQLite keeps an unresolved outcome immutable after partial completion" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(7);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "unknown" });
    const operation_id = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});
    try store.checkpointSubmission(operation_id, key, 1, .outcome_unknown, null);
    try store.completeSubmission(operation_id, key, .partial);

    try testing.expectError(error.DraftLocked, store.put(key, .{ .local_id = 1, .kind = .comment, .body = "changed" }));
    try store.resolveUnknown(key, 1, .{ .posted = 812 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(CommentId, 812), (try store.load(arena.allocator(), key))[0].state.posted);
}

test "SQLite rejects clean completion while a Bitbucket Draft failed" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(7);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "failed" });
    const operation_id = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});
    try store.checkpointSubmission(operation_id, key, 1, .{ .failed = error.Forbidden }, null);

    try testing.expectError(error.SubmissionNotClean, store.completeSubmission(operation_id, key, .clean));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try store.activeSubmission(arena.allocator())) != null);
}

test "SQLite aborted completion restores the current Draft and closes partial" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const key = testReviewKey(7);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "retry", .state = .{ .failed = error.ServerError } });
    const operation_id = try store.beginSubmission(key, "source-commit", &.{.{ .temp_id = 1, .parent = null }});

    try store.completeSubmission(operation_id, key, .{ .aborted = .{ .failed = error.ServerError } });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try store.activeSubmission(arena.allocator())) == null);
    const drafts = try store.load(arena.allocator(), key);
    try testing.expectEqual(ApiError.ServerError, drafts[0].state.failed);
}

test "SQLite reports an already-active Submission consistently" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const first = testReviewKey(7);
    const second = testReviewKey(8);
    try store.put(first, .{ .local_id = 1, .kind = .comment, .body = "first" });
    try store.put(second, .{ .local_id = 1, .kind = .comment, .body = "second" });
    _ = try store.beginSubmission(first, "first-commit", &.{.{ .temp_id = 1, .parent = null }});

    try testing.expectError(error.SubmissionAlreadyActive, store.beginSubmission(second, "second-commit", &.{.{ .temp_id = 1, .parent = null }}));
}

test "SQLite repository aliases are durable and reject conflicting identities" {
    var s = try SqliteStore.open(":memory:");
    defer s.deinit();
    const store = s.store();
    const remote = "remote:example.test/team/repo";
    const common = "common:/work/repo/.git";
    const id = try store.resolveRepository(&.{remote});
    try testing.expectEqual(id, try store.resolveRepository(&.{ remote, common }));
    try testing.expectEqual(id, try store.resolveRepository(&.{common}));
    _ = try store.resolveRepository(&.{"remote:example.test/other/repo"});
    try testing.expectError(error.RepositoryIdentityConflict, store.resolveRepository(&.{ remote, "remote:example.test/other/repo" }));
}

test "SQLite serializes TempId reservations across connections" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/ids.db", .{&tmp.sub_path}, 0);
    var first = try SqliteStore.open(path);
    defer first.deinit();
    var second = try SqliteStore.open(path);
    defer second.deinit();
    const key = testReviewKey(91);

    try testing.expectEqual(@as(TempId, 1), try first.store().reserveTempId(key));
    try testing.expectEqual(@as(TempId, 2), try second.store().reserveTempId(key));
    try testing.expectEqual(@as(TempId, 3), try first.store().reserveTempId(key));
}

test "SQLite reopens the exact frozen participant graph and ignores later Drafts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/frozen.db", .{&tmp.sub_path}, 0);
    const key = testReviewKey(42);

    {
        var sqlite = try SqliteStore.open(path);
        defer sqlite.deinit();
        const store = sqlite.store();
        try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "root" });
        try store.put(key, .{ .local_id = 2, .kind = .comment, .body = "reply", .parent = .{ .draft = 1 } });
        _ = try store.beginSubmission(key, "source", &.{ .{ .temp_id = 1, .parent = null }, .{ .temp_id = 2, .parent = .{ .draft = 1 } } });
        try store.put(key, .{ .local_id = 3, .kind = .comment, .body = "later" });
    }

    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    const run = (try reopened.store().activeSubmission(arena.allocator())).?;
    try testing.expectEqual(@as(usize, 2), run.items.len);
    try testing.expectEqual(@as(TempId, 1), run.items[0].temp_id);
    try testing.expectEqual(@as(TempId, 2), run.items[1].temp_id);
    try testing.expect(run.items[1].parent.? == .draft and run.items[1].parent.?.draft == 1);
}

test "SQLite abandonment terminalizes the run and retains outcome evidence" {
    var sqlite = try SqliteStore.open(":memory:");
    defer sqlite.deinit();
    const store = sqlite.store();
    const key = testReviewKey(9);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "ambiguous" });
    const operation_id = try store.beginSubmission(key, "source", &.{.{ .temp_id = 1, .parent = null }});

    try store.abandonSubmission(operation_id, key);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try store.activeSubmission(arena.allocator())) == null);
    try testing.expect((try store.load(arena.allocator(), key))[0].state == .outcome_unknown);
}

test "SQLite reopens a pending retry wait with complete checkpoint evidence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/retry.db", .{&tmp.sub_path}, 0);
    const key = testReviewKey(77);
    var operation_id: OperationId = 0;
    const checkpoint: bbr.review.SubmissionRetryCheckpoint = .{
        .phase = .publication_check,
        .attempt = 2,
        .reason = .publication_check_server_error,
        .local_delay_ms = 2_000,
        .server_delay_ms = 7_000,
        .effective_delay_ms = 7_000,
        .pending_wait = true,
    };
    {
        var sqlite = try SqliteStore.open(path);
        defer sqlite.deinit();
        const store = sqlite.store();
        try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "retry" });
        operation_id = try store.beginSubmission(key, "source", &.{.{ .temp_id = 1, .parent = null }});
        try store.checkpointSubmissionRetry(operation_id, key, 1, checkpoint);
    }

    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    const run = (try reopened.store().activeSubmission(arena.allocator())).?;
    try testing.expectEqual(operation_id, run.operation_id);
    try testing.expectEqualDeep(checkpoint, run.retry.?);
}

test "SQLite carries final server guidance into a fresh Submission budget" {
    var sqlite = try SqliteStore.open(":memory:");
    defer sqlite.deinit();
    const store = sqlite.store();
    const key = testReviewKey(78);
    try store.put(key, .{ .local_id = 1, .kind = .comment, .body = "retry" });
    const operation_id = try store.beginSubmission(key, "source", &.{.{ .temp_id = 1, .parent = null }});
    try store.checkpointSubmissionRetry(operation_id, key, 1, .{
        .phase = .post,
        .attempt = 3,
        .reason = .server_error,
        .local_delay_ms = 0,
        .server_delay_ms = 6_000,
        .effective_delay_ms = 6_000,
        .pending_wait = false,
    });
    try store.checkpointSubmission(operation_id, key, 1, .{ .failed = error.ServerError }, null);
    try store.completeSubmission(operation_id, key, .partial);
    _ = try store.beginSubmission(key, "source", &.{.{ .temp_id = 1, .parent = null }});
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const retry = (try store.activeSubmission(arena.allocator())).?.retry.?;
    try testing.expectEqual(@as(u8, 0), retry.attempt);
    try testing.expectEqual(@as(?u64, 6_000), retry.server_delay_ms);
    try testing.expect(retry.pending_wait);
}

/// The SQL for `from` turns a `from` database into a `from - 1` database.
/// These entries cover only the legacy steps.
const downgrades = [_]struct { from: i64, sql: [*:0]const u8 }{
    .{ .from = 8, .sql = "DROP TABLE submission_run_items;" },
    .{ .from = 9, .sql =
    \\DROP TABLE submission_retry_carryovers;
    \\ALTER TABLE submission_run_items DROP COLUMN retry_reason;
    \\ALTER TABLE submission_run_items DROP COLUMN retry_after_ms;
    \\ALTER TABLE submission_runs DROP COLUMN retry_phase;
    \\ALTER TABLE submission_runs DROP COLUMN retry_attempt;
    \\ALTER TABLE submission_runs DROP COLUMN retry_reason;
    \\ALTER TABLE submission_runs DROP COLUMN retry_local_ms;
    \\ALTER TABLE submission_runs DROP COLUMN retry_server_ms;
    \\ALTER TABLE submission_runs DROP COLUMN retry_effective_ms;
    \\ALTER TABLE submission_runs DROP COLUMN retry_pending_wait;
    },
    .{ .from = 10, .sql = "DROP TABLE posted_drafts;" },
    .{ .from = 11, .sql = "DROP TABLE file_read_receipts;" },
};

comptime {
    for (downgrades[1..], downgrades[0 .. downgrades.len - 1]) |d, prev| {
        if (d.from != prev.from + 1) @compileError(std.fmt.comptimePrint(
            "`downgrades` in src/persist/sqlite_store.zig skips version {d}",
            .{prev.from + 1},
        ));
    }
    const last = downgrades[downgrades.len - 1].from;
    if (last != SqliteStore.legacy_version) @compileError(std.fmt.comptimePrint(
        "add the inverse of migration {d} to `downgrades` in src/persist/sqlite_store.zig",
        .{last + 1},
    ));
}

/// Turns a migrated store into a `version` store for migration tests.
/// Undoes legacy steps and deletes their names from `schema_steps`.
/// A test that fakes a version 7 or later store uses this, not its own SQL.
/// It keeps the tables of steps after `legacy_version`. So a test that fakes a
/// store from before named steps uses `preTicketStore` instead.
fn downgradeTo(sqlite: *SqliteStore, comptime version: i64) !void {
    const oldest = downgrades[0].from - 1;
    if (version < oldest) @compileError(std.fmt.comptimePrint(
        "add the inverse of migration {d} to `downgrades` in src/persist/sqlite_store.zig",
        .{oldest},
    ));
    const current = try sqlite.userVersion();
    if (current != SqliteStore.legacy_version) {
        std.debug.print(
            "migrate ended at version {d}, not legacy_version {d}\n",
            .{ current, SqliteStore.legacy_version },
        );
        return error.SchemaVersionStale;
    }
    var from: i64 = SqliteStore.legacy_version;
    while (from > version) : (from -= 1) {
        try sqlite.exec(downgrades[@intCast(from - downgrades[0].from)].sql);
        var name_buf: [160]u8 = undefined;
        try sqlite.exec(try std.fmt.bufPrintZ(&name_buf, "DELETE FROM schema_steps WHERE name='{s}';", .{SqliteStore.migrations[@intCast(from - 1)].name}));
        var buf: [40]u8 = undefined;
        try sqlite.exec(try std.fmt.bufPrintZ(&buf, "PRAGMA user_version = {d};", .{from - 1}));
    }
}

test "v8 migration preserves every authored Draft field and lifecycle state" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/v7.db", .{&tmp.sub_path}, 0);
    const key = testReviewKey(51);

    {
        var sqlite = try SqliteStore.open(path);
        defer sqlite.deinit();
        try sqlite.store().put(key, .{
            .local_id = 4,
            .kind = .suggestion,
            .scope = .{ .@"inline" = .{ .path = "src/main.zig", .to = 9, .start_to = 8, .commit = "source" } },
            .snapshot = .{ .text = "before\nselected\nafter", .selection_start = 1, .selection_len = 1 },
            .body = "```suggestion\nreplacement\n```",
            .state = .{ .failed = error.ServerError },
        });
        try sqlite.store().put(key, .{
            .local_id = 5,
            .kind = .comment,
            .parent = .{ .draft = 4 },
            .body = "reply",
            .state = .outcome_unknown,
        });
        try downgradeTo(&sqlite, 7);
    }

    var upgraded = try SqliteStore.open(path);
    defer upgraded.deinit();
    const drafts = try upgraded.store().load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 2), drafts.len);
    try testing.expectEqual(@as(TempId, 4), drafts[0].local_id);
    try testing.expect(drafts[0].kind == .suggestion);
    try testing.expectEqualStrings("src/main.zig", drafts[0].scope.?.@"inline".path);
    try testing.expectEqual(@as(?u32, 8), drafts[0].scope.?.@"inline".start_to);
    try testing.expectEqualStrings("source", drafts[0].scope.?.@"inline".commit.?);
    try testing.expectEqualStrings("before\nselected\nafter", drafts[0].snapshot.?.text);
    try testing.expectEqualStrings("```suggestion\nreplacement\n```", drafts[0].body);
    try testing.expectEqual(ApiError.ServerError, drafts[0].state.failed);
    try testing.expect(drafts[1].parent.? == .draft and drafts[1].parent.?.draft == 4);
    try testing.expect(drafts[1].state == .outcome_unknown);
}

test "M22 read SqliteStore keeps the FileReadStore contract" {
    var sqlite = try SqliteStore.open(":memory:");
    defer sqlite.deinit();
    try bbr.review.file_read.expectStoreContract(sqlite.fileReadStore());
}

test "M22 read SqliteStore drops a receipt whose fingerprint is not 32 bytes" {
    var sqlite = try SqliteStore.open(":memory:");
    defer sqlite.deinit();
    const review: ReviewIdentity = .{ .remote = .{ .workspace = "workspace", .repository = "repo", .pull_request_id = 7 } };
    try sqlite.fileReadStore().put(review, "src/a.zig", .{ .bytes = @splat(3) });
    try sqlite.exec(
        \\INSERT INTO file_read_receipts VALUES (0, 'workspace', 'repo', 7, 0, '', '', 'src/short.zig', x'0102');
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const loaded = try sqlite.fileReadStore().load(arena.allocator(), review);
    try testing.expectEqual(@as(usize, 1), loaded.len);
    try testing.expectEqualStrings("src/a.zig", loaded[0].path);
}

test "M22 read a version 10 database migrates to version 11, keeps its Drafts, and reopens once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/v10.db", .{&tmp.sub_path}, 0);
    const key = testReviewKey(61);
    const review: ReviewIdentity = .{ .remote = key };

    {
        var sqlite = try SqliteStore.open(path);
        defer sqlite.deinit();
        try sqlite.store().put(key, .{ .local_id = 1, .kind = .comment, .body = "kept across v11" });
        try downgradeTo(&sqlite, 10);
    }
    {
        var upgraded = try SqliteStore.open(path);
        defer upgraded.deinit();
        try testing.expectEqual(@as(i64, 11), try upgraded.userVersion());
        const drafts = try upgraded.store().load(arena.allocator(), key);
        try testing.expectEqual(@as(usize, 1), drafts.len);
        try testing.expectEqualStrings("kept across v11", drafts[0].body);
        try upgraded.fileReadStore().put(review, "src/a.zig", .{ .bytes = @splat(9) });

        var stmt: ?*c.sqlite3_stmt = null;
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(upgraded.db, "PRAGMA foreign_key_list(file_read_receipts);", -1, &stmt, null));
        defer _ = c.sqlite3_finalize(stmt);
        try testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(stmt));
    }
    // A second migration would fail on the existing table.
    var reopened = try SqliteStore.open(path);
    defer reopened.deinit();
    try testing.expectEqual(@as(i64, 11), try reopened.userVersion());
    const receipts = try reopened.fileReadStore().load(arena.allocator(), review);
    try testing.expectEqual(@as(usize, 1), receipts.len);
    try testing.expectEqual(@as(usize, 1), (try reopened.store().load(arena.allocator(), key)).len);
}

test "M22 read a version 10 store that an old M22 build migrated reaches version 11 and keeps its Drafts and receipts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/old-m22.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    // Old M22 builds set version 10 with file_read_receipts and without posted_drafts.
    try preTicketStore(path, 10, true);

    var upgraded = try SqliteStore.open(path);
    defer upgraded.deinit();
    try testing.expectEqual(@as(i64, 11), try upgraded.userVersion());
    try testing.expectEqual(@as(i64, 1), try upgraded.queryInt("SELECT count(*) FROM drafts WHERE body='legacy Draft';", null));
    try testing.expectEqual(@as(i64, 1), try upgraded.queryInt("SELECT count(*) FROM file_read_receipts WHERE path='kept.zig';", null));
    try upgraded.exec("INSERT INTO posted_drafts VALUES ('w', 'r', 1, 1, 7);");
}

test "M22 read SqliteStore.open sets a busy timeout so a write waits for another bbr process" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/busy.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    var sqlite = try SqliteStore.open(path);
    defer sqlite.deinit();

    var stmt: ?*c.sqlite3_stmt = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(sqlite.db, "PRAGMA busy_timeout;", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    try testing.expectEqual(@as(i64, SqliteStore.busy_timeout_ms), c.sqlite3_column_int64(stmt, 0));
}

fn openUnmigrated(path: [:0]const u8) !SqliteStore {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) {
        _ = c.sqlite3_close(db);
        return error.Open;
    }
    return .{ .db = db.? };
}

test "M22 read a migration step that another process already applied is skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrintSentinel(arena.allocator(), ".zig-cache/tmp/{s}/race.db", .{&tmp.sub_path}, 0);
    {
        var sqlite = try SqliteStore.open(path);
        defer sqlite.deinit();
        try downgradeTo(&sqlite, 10);
    }
    var stale = try openUnmigrated(path);
    defer stale.deinit();
    var rival = try openUnmigrated(path);
    defer rival.deinit();

    try rival.migrateStep(10, SqliteStore.migrations[10]);
    try stale.migrateStep(10, SqliteStore.migrations[10]);

    try testing.expectEqual(@as(i64, 11), try stale.userVersion());
    const review: ReviewIdentity = .{ .remote = testReviewKey(81) };
    try stale.fileReadStore().put(review, "src/a.zig", .{ .bytes = @splat(8) });
    try testing.expectEqual(@as(usize, 1), (try stale.fileReadStore().load(arena.allocator(), review)).len);
}

fn expectMigrationNames(sqlite: *SqliteStore, steps: []const SqliteStore.Step) !void {
    try testing.expectEqual(@as(i64, @intCast(steps.len)), try sqlite.queryInt("SELECT count(*) FROM schema_steps;", null));
    try testing.expectEqual(@as(i64, @intCast(steps.len)), try sqlite.queryInt("SELECT count(DISTINCT name) FROM schema_steps;", null));
    for (steps) |step| {
        var buf: [160]u8 = undefined;
        try testing.expectEqual(@as(i64, 1), try sqlite.queryInt(try std.fmt.bufPrintZ(
            &buf,
            "SELECT count(*) FROM schema_steps WHERE name='{s}';",
            .{step.name},
        ), null));
    }
}

fn preTicketStore(path: [:0]const u8, version: usize, old_m22: bool) !void {
    var db: ?*c.sqlite3 = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(path, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null));
    var sqlite: SqliteStore = .{ .db = db.? };
    defer sqlite.deinit();
    for (SqliteStore.migrations[0..if (old_m22) 9 else version], 0..) |step, index| {
        try sqlite.exec(step.sql);
        if (index == 0) try sqlite.exec(
            \\INSERT INTO drafts(pr_id, local_id, kind, target, parent_kind, body, state_kind)
            \\VALUES (1, 1, 0, 0, 0, 'legacy Draft', 0);
        );
    }
    if (old_m22) {
        try sqlite.exec(SqliteStore.migrations[10].sql);
    }
    if (version == 11 or old_m22) try sqlite.exec(
        \\INSERT INTO file_read_receipts VALUES (0, '', '', 1, 0, '', '', 'kept.zig', zeroblob(32));
    );
    var buf: [40]u8 = undefined;
    try sqlite.exec(try std.fmt.bufPrintZ(&buf, "PRAGMA user_version = {d};", .{version}));
}

test "M22 read named steps from two branches both run and keep earlier Drafts" {
    var sqlite = try SqliteStore.open(":memory:");
    defer sqlite.deinit();
    const key = testReviewKey(91);
    try sqlite.store().put(key, .{ .local_id = 1, .kind = .comment, .body = "before the branches" });
    const branch_a = [_]SqliteStore.Step{.{ .name = "branch_a", .sql = "CREATE TABLE branch_a (x INTEGER);" }};
    const branch_b = [_]SqliteStore.Step{.{ .name = "branch_b", .sql = "CREATE TABLE branch_b (x INTEGER);" }};
    try sqlite.migrateSteps(&(SqliteStore.migrations ++ branch_a));
    try sqlite.migrateSteps(&(SqliteStore.migrations ++ branch_b ++ branch_a));
    try sqlite.exec("INSERT INTO branch_a VALUES (1); INSERT INTO branch_b VALUES (2);");
    try testing.expectEqual(@as(i64, 1), try sqlite.queryInt("SELECT x FROM branch_a;", null));
    try testing.expectEqual(@as(i64, 2), try sqlite.queryInt("SELECT x FROM branch_b;", null));
    try expectMigrationNames(&sqlite, &(SqliteStore.migrations ++ branch_b ++ branch_a));
    try testing.expectEqual(@as(i64, 2), try sqlite.queryInt("SELECT count(*) FROM schema_steps WHERE name IN ('branch_a', 'branch_b');", null));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drafts = try sqlite.store().load(arena.allocator(), key);
    try testing.expectEqual(@as(usize, 1), drafts.len);
    try testing.expectEqualStrings("before the branches", drafts[0].body);
}

test "M22 read pre-ticket versions and the old M22 shape record every name and keep their rows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..13) |fixture| {
        const old_m22 = fixture == 12;
        const version = if (old_m22) 10 else fixture;
        const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/legacy-{d}.db", .{ &tmp.sub_path, fixture }, 0);
        defer testing.allocator.free(path);
        try preTicketStore(path, version, old_m22);
        var sqlite = try SqliteStore.open(path);
        defer sqlite.deinit();
        try expectMigrationNames(&sqlite, &SqliteStore.migrations);
        try testing.expectEqual(@as(i64, 11), try sqlite.userVersion());
        try testing.expectEqual(@as(i64, if (version > 0) 1 else 0), try sqlite.queryInt("SELECT count(*) FROM drafts WHERE body='legacy Draft';", null));
        try testing.expectEqual(@as(i64, if (version == 11 or old_m22) 1 else 0), try sqlite.queryInt("SELECT count(*) FROM file_read_receipts WHERE path='kept.zig' AND fingerprint=zeroblob(32);", null));
        try testing.expectEqual(@as(i64, 1), try sqlite.queryInt("SELECT integrity_check='ok' FROM pragma_integrity_check;", null));
    }
}

test "M22 read two connections reconcile a pre-ticket store and skip every applied step" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/legacy-race.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    try preTicketStore(path, 7, false);
    var stale = try openUnmigrated(path);
    defer stale.deinit();
    var rival = try openUnmigrated(path);
    defer rival.deinit();
    for (SqliteStore.migrations, 0..) |step, index| try rival.migrateStep(index, step);
    for (SqliteStore.migrations, 0..) |step, index| try stale.migrateStep(index, step);
    try expectMigrationNames(&stale, &SqliteStore.migrations);
    try testing.expectEqual(@as(i64, 1), try stale.queryInt("SELECT count(*) FROM drafts WHERE body='legacy Draft';", null));
}

test "M22 read reconcile finds legacy steps applied after schema_steps was created" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/old-build.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    try preTicketStore(path, 0, false);
    {
        var sqlite = try openUnmigrated(path);
        defer sqlite.deinit();
        try sqlite.exec("CREATE TABLE schema_steps (name TEXT PRIMARY KEY) WITHOUT ROWID;");
    }
    try preTicketStore(path, 10, false);
    var sqlite = try SqliteStore.open(path);
    defer sqlite.deinit();
    try expectMigrationNames(&sqlite, &SqliteStore.migrations);
    try testing.expectEqual(@as(i64, 1), try sqlite.queryInt("SELECT count(*) FROM drafts WHERE body='legacy Draft';", null));
}

test "M22 read a named step after the legacy steps leaves user_version at 11" {
    var sqlite = try SqliteStore.open(":memory:");
    defer sqlite.deinit();
    try sqlite.migrateSteps(&(SqliteStore.migrations ++ [_]SqliteStore.Step{
        .{ .name = "after_legacy", .sql = "CREATE TABLE after_legacy (x INTEGER);" },
    }));
    try testing.expectEqual(@as(i64, 11), try sqlite.userVersion());
    try testing.expectEqual(@as(i64, 1), try sqlite.queryInt("SELECT count(*) FROM schema_steps WHERE name='after_legacy';", null));
}

test "M22 read a store with every name below the legacy version finishes the version" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/stopped.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    {
        var stopped = try SqliteStore.open(path);
        defer stopped.deinit();
        try stopped.exec("PRAGMA user_version = 10;");
    }
    var sqlite = try SqliteStore.open(path);
    defer sqlite.deinit();
    try testing.expectEqual(@as(i64, SqliteStore.legacy_version), try sqlite.userVersion());
    try expectMigrationNames(&sqlite, &SqliteStore.migrations);
}

test "M22 read a store with every name opens without a write lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/fast.db", .{&tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    var owner = try SqliteStore.open(path);
    defer owner.deinit();
    try owner.exec("BEGIN IMMEDIATE;");
    var reader = try SqliteStore.open(path);
    defer reader.deinit();
    try expectMigrationNames(&reader, &SqliteStore.migrations);
    try owner.exec("ROLLBACK;");
}

test "M22 read steps reject invalid names lists and migration-owned SQL at comptime" {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var empty = SqliteStore.migrations;
        empty[10].name = "";
        if (SqliteStore.stepError(&empty) == null) @compileError("accepted an empty step name");
        var repeated = SqliteStore.migrations;
        repeated[10].name = repeated[0].name;
        if (SqliteStore.stepError(&repeated) == null) @compileError("accepted a repeated step name");
        var invalid = SqliteStore.migrations;
        invalid[10].name = "not-a-name";
        if (SqliteStore.stepError(&invalid) == null) @compileError("accepted an invalid step name");
        if (SqliteStore.stepError(SqliteStore.migrations[0..10]) == null) @compileError("accepted too few legacy steps");
        var old_version = SqliteStore.migrations;
        old_version[10].sql = "PRAGMA user_version = 4;";
        if (SqliteStore.stepError(&old_version) == null) @compileError("accepted the old version write");
        var old_commit = SqliteStore.migrations;
        old_commit[10].sql = "COMMIT;";
        if (SqliteStore.stepError(&old_commit) == null) @compileError("accepted the old transaction end");
        var mixed_case = SqliteStore.migrations;
        for (.{ "pragma UsEr_VeRsIoN = 4;", "cOmMiT;" }) |sql| {
            mixed_case[10].sql = sql;
            if (SqliteStore.stepError(&mixed_case) == null) @compileError("accepted mixed-case migration-owned SQL");
        }
        var word_boundaries = SqliteStore.migrations;
        word_boundaries[10].sql = "CREATE TABLE begin_steps (commit_id INTEGER, user_version_hint INTEGER);";
        if (SqliteStore.stepError(&word_boundaries) != null) @compileError("rejected identifiers with reserved word prefixes");
        var quoted = SqliteStore.migrations;
        for (.{
            "CREATE TRIGGER added AFTER INSERT ON drafts BEGIN SELECT 1; END;",
            "SELECT 'commit', 'it''s user_version';",
            "SELECT \"commit\", \"a\"\"user_version\" FROM drafts;",
            "-- commit user_version\nSELECT 1;",
            "/* COMMIT user_version */ SELECT 1;",
        }) |sql| {
            quoted[10].sql = sql;
            if (SqliteStore.stepError(&quoted) != null) @compileError("rejected a trigger, literal, quoted identifier, or comment");
        }
        for (.{
            "SELECT 'safe'; COMMIT;",
            "SELECT \"safe\"; PRAGMA user_version = 4;",
            "-- safe\nCOMMIT;",
            "/* safe */ PRAGMA user_version = 4;",
        }) |sql| {
            quoted[10].sql = sql;
            if (SqliteStore.stepError(&quoted) == null) @compileError("ignored migration-owned SQL after a quote or comment");
        }
        if (SqliteStore.stepError(&SqliteStore.migrations) != null) @compileError("rejected migrations");
    }
}
