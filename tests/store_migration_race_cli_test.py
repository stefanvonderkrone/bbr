"""Run with zig build test-cli. No network access.

Several bbr processes that start at the same time on one pending-review store
all open it (ticket 06). The store reaches the schema version and the step names
of one bbr alone, also from the old M22 shape without `schema_steps` (ticket 08).
"""

import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile

from cli_env import cli_env


binary = str(Path(sys.argv[1]).resolve())
processes = 4
rounds = 10

# The schema that an old M22 build left at user_version 10: no `schema_steps` and no `posted_drafts`.
# It is frozen, so a step that a later build appends still runs on this fixture.
OLD_M22_SCHEMA = """
CREATE TABLE drafts (
  pr_id INTEGER NOT NULL, local_id INTEGER NOT NULL,
  kind INTEGER NOT NULL, target INTEGER NOT NULL,
  parent_kind INTEGER NOT NULL, parent_id INTEGER,
  anchor_path TEXT, anchor_from INTEGER, anchor_to INTEGER,
  anchor_commit TEXT, body TEXT NOT NULL,
  state_kind INTEGER NOT NULL, state_id INTEGER, state_err TEXT,
  anchor_start_from INTEGER, anchor_start_to INTEGER,
  workspace TEXT NOT NULL, repository TEXT NOT NULL, snapshot_text TEXT, snapshot_selection_start INTEGER, snapshot_selection_len INTEGER, scope_kind INTEGER, file_source_commit TEXT,
  PRIMARY KEY (workspace, repository, pr_id, local_id)
) WITHOUT ROWID;
CREATE TABLE submission_runs (
  operation_id INTEGER PRIMARY KEY AUTOINCREMENT,
  workspace TEXT NOT NULL, repository TEXT NOT NULL,
  pr_id INTEGER NOT NULL, source_commit TEXT NOT NULL,
  current_temp_id INTEGER, state INTEGER NOT NULL DEFAULT 0
, retry_phase INTEGER, retry_attempt INTEGER, retry_reason INTEGER, retry_local_ms INTEGER, retry_server_ms INTEGER, retry_effective_ms INTEGER, retry_pending_wait INTEGER);
CREATE UNIQUE INDEX one_active_submission
  ON submission_runs(state) WHERE state=0;
CREATE TABLE review_repositories (
  repository_id INTEGER PRIMARY KEY AUTOINCREMENT
);
CREATE TABLE review_repository_aliases (
  alias TEXT PRIMARY KEY,
  repository_id INTEGER NOT NULL REFERENCES review_repositories(repository_id)
);
CREATE TABLE draft_temp_ids (
  workspace TEXT NOT NULL, repository TEXT NOT NULL, pr_id INTEGER NOT NULL,
  next_id INTEGER NOT NULL,
  PRIMARY KEY (workspace, repository, pr_id)
) WITHOUT ROWID;
CREATE TABLE submission_run_items (
  operation_id INTEGER NOT NULL REFERENCES submission_runs(operation_id) ON DELETE CASCADE,
  ordinal INTEGER NOT NULL, temp_id INTEGER NOT NULL,
  parent_kind INTEGER NOT NULL, parent_id INTEGER, retry_reason INTEGER, retry_after_ms INTEGER,
  PRIMARY KEY (operation_id, ordinal),
  UNIQUE (operation_id, temp_id)
) WITHOUT ROWID;
CREATE TABLE submission_retry_carryovers (
 workspace TEXT NOT NULL, repository TEXT NOT NULL, pr_id INTEGER NOT NULL,
 temp_id INTEGER NOT NULL, retry_reason INTEGER NOT NULL, retry_after_ms INTEGER NOT NULL,
 PRIMARY KEY (workspace, repository, pr_id, temp_id)
) WITHOUT ROWID;
CREATE TABLE file_read_receipts (
  review_kind   INTEGER NOT NULL,
  workspace     TEXT NOT NULL,
  repository    TEXT NOT NULL,
  pr_id         INTEGER NOT NULL,
  repository_id INTEGER NOT NULL,
  base_ref      TEXT NOT NULL,
  source_ref    TEXT NOT NULL,
  path          TEXT NOT NULL,
  fingerprint   BLOB NOT NULL,
  PRIMARY KEY (review_kind, workspace, repository, pr_id,
               repository_id, base_ref, source_ref, path)
) WITHOUT ROWID;
PRAGMA user_version = 10;
"""

# bbr reaches the terminal only after it opened the store. Without a controlling terminal it stops there.
OPENED = b"error: NoDevice"


def version(database):
    with sqlite3.connect(database) as connection:
        return connection.execute("PRAGMA user_version").fetchone()[0]


def names(database):
    with sqlite3.connect(database) as connection:
        return [row[0] for row in connection.execute("SELECT name FROM schema_steps ORDER BY name")]


live = []
with tempfile.TemporaryDirectory(prefix="bbr-store-race-cli-") as directory:
    try:
        root = Path(directory)
        home = root / "home"
        home.mkdir()
        env = cli_env(HOME=str(home), XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"))
        repository = root / "repository"
        repository.mkdir()
        git = ["git", "-c", "user.name=bbr", "-c", "user.email=bbr@example.invalid", "-c", "commit.gpgsign=false"]
        for command in (["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "base"]):
            subprocess.run([*git, *command], cwd=repository, env=env, check=True, capture_output=True)

        def start(state):
            # A new session has no controlling terminal, so no worker takes over the caller's terminal.
            process = subprocess.Popen(
                [binary, "local", "main", "main"], env=dict(env, XDG_STATE_HOME=str(state)), cwd=repository,
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True,
            )
            live.append(process)
            return process

        def opened(process):
            _, stderr = process.communicate(timeout=10)
            live.remove(process)
            return process.returncode == 1 and OPENED in stderr and b"could not open" not in stderr, stderr

        ok, stderr = opened(start(root / "alone"))
        assert ok, stderr
        reference = root / "alone/bbr/pending.db"
        expected = version(reference)
        expected_names = names(reference)
        assert expected > 0, expected
        assert expected_names, "bbr recorded no reference migration names"

        failures = []
        for shape in ("new", "old-m22"):
            for index in range(rounds):
                state = root / f"{shape}-{index}"
                database = state / "bbr/pending.db"
                if shape == "old-m22":
                    database.parent.mkdir(parents=True)
                    with sqlite3.connect(database) as connection:
                        connection.executescript(OLD_M22_SCHEMA)
                started = [start(state) for _ in range(processes)]
                for process in started:
                    ok, stderr = opened(process)
                    if not ok:
                        failures.append((shape, index, process.returncode, stderr.decode(errors="replace").strip()))
                reached = version(database)
                assert reached == expected, f"{shape} round {index} ended at version {reached}, not {expected}: {failures}"
                assert names(database) == expected_names, f"{shape} round {index} has wrong migration names"
        assert not failures, f"{len(failures)} of {2 * rounds * processes} opens failed: {failures[0]}"
    finally:
        # Each worker leads its own session, so its group also holds a hung git child.
        for process in live:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()

print(f"Store migration race CLI checks passed. {processes} bbr processes opened each of {rounds} new and {rounds} old M22 stores.")
