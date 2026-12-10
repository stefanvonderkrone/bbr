"""Run with zig build test-cli. No network access.

A pending-review store failure on the bbr local path shows the user its message,
and the diagnostic file holds exactly one persistence record of it (docs/adr/0014).
The messages are pinned, so a change to their text fails here.
"""

from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

from cli_env import cli_env


binary = str(Path(sys.argv[1]).resolve())


def logs(env):
    return set((Path(env["XDG_STATE_HOME"]) / "bbr/diagnostics").glob("*.log"))


def version(database):
    with sqlite3.connect(database) as connection:
        return connection.execute("PRAGMA user_version").fetchone()[0]


def run(env, cwd):
    before = logs(env)
    # A new session has no controlling terminal, so bbr never takes over the caller's terminal.
    result = subprocess.run(
        [binary, "local", "main", "main"], capture_output=True, env=env, cwd=cwd, timeout=10,
        stdin=subprocess.DEVNULL, start_new_session=True,
    )
    records = [line for path in logs(env) - before for line in path.read_text().splitlines()[1:]]
    return result, [record for record in records if " operation=persistence " in record]


with tempfile.TemporaryDirectory(prefix="bbr-store-message-cli-") as directory:
    root = Path(directory)
    home = root / "home"
    home.mkdir()
    env = cli_env(
        HOME=str(home), XDG_CONFIG_HOME=str(root / "config"),
        XDG_STATE_HOME=str(root / "state"), XDG_DATA_HOME=str(root / "data"),
    )
    config = root / "config/bbr/config.toml"
    config.parent.mkdir(parents=True)
    config.write_text("[logging]\nenabled = true\n")
    repository = root / "repository"
    repository.mkdir()
    git = ["git", "-c", "user.name=bbr", "-c", "user.email=bbr@example.invalid", "-c", "commit.gpgsign=false"]
    for command in (["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "base"]):
        subprocess.run([*git, *command], cwd=repository, env=env, check=True, capture_output=True)
    database = root / "state/bbr/pending.db"
    database.parent.mkdir(parents=True)

    # SQLite cannot open a directory. bbr falls back to an in-memory store and then
    # fails later, without a terminal, so only the store message and record are checked.
    database.mkdir()
    result, records = run(env, repository)
    expected = f"bbr: could not open {database}; drafts and File read state won't persist this session\n".encode()
    assert expected in result.stderr, result.stderr
    assert b"Reported" not in result.stderr, result.stderr
    assert len(records) == 1, records
    assert " phase=open " in records[0] and records[0].endswith(" cause=sqlite result=14 extended=14"), records
    database.rmdir()

    blocked = root / "blocked"
    blocked.write_text("")
    result = subprocess.run(
        [binary, "local", "main", "main"], capture_output=True, cwd=repository, timeout=10,
        stdin=subprocess.DEVNULL, start_new_session=True, env=dict(env, XDG_STATE_HOME=str(blocked / "state")),
    )
    assert b"bbr: could not prepare the state directory (NotDir); drafts and File read state won't persist this session\n" in result.stderr, result.stderr
    homeless = {name: value for name, value in env.items() if name not in ("HOME", "XDG_STATE_HOME")}
    result = subprocess.run(
        [binary, "local", "main", "main"], capture_output=True, cwd=repository, timeout=10,
        stdin=subprocess.DEVNULL, start_new_session=True, env=homeless,
    )
    assert b"bbr: no state home resolves; drafts and File read state won't persist this session\n" in result.stderr, result.stderr

    run(dict(env, XDG_STATE_HOME=str(root / "reference")), repository)
    # A store with every step name and no other table opens, but the
    # repository identity lookup cannot prepare its query.
    reference = root / "reference/bbr/pending.db"
    current = version(reference)
    assert current > 0, "bbr made no reference store"
    with sqlite3.connect(reference) as connection:
        names = connection.execute("SELECT name FROM schema_steps ORDER BY name").fetchall()
    assert names, "bbr recorded no reference migration names"
    with sqlite3.connect(database) as connection:
        connection.execute(f"PRAGMA user_version = {current}")
        connection.execute("CREATE TABLE schema_steps (name TEXT PRIMARY KEY) WITHOUT ROWID")
        connection.executemany("INSERT INTO schema_steps(name) VALUES (?)", names)
    result, records = run(env, repository)
    with sqlite3.connect(database) as connection:
        tables = [row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
    assert tables == ["schema_steps"], f"a migration step ran on a store with every name: {tables}"
    assert result.returncode == 0, result
    assert result.stderr == b"bbr local: cannot resolve repository identity\n", result.stderr
    assert len(records) == 1, records
    assert " phase=prepare " in records[0] and records[0].endswith(" cause=sqlite result=1 extended=1"), records

print("Store message CLI checks passed. Each store failure on bbr local prints its message and has one record.")
