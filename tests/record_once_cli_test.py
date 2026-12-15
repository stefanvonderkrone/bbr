"""Run with zig build test-cli. No network access.

Each CLI failure shows the user a message that names it, and the diagnostic file
holds exactly one record of it (docs/adr/0014).
"""

from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile

from cli_env import cli_env


binary = str(Path(sys.argv[1]).resolve())
credentials = {"BITBUCKET_USERNAME": "record-once-user", "BITBUCKET_TOKEN": "record-once-token", "BITBUCKET_WORKSPACE": "record-once-workspace"}
detect_env = dict(credentials, GIT_CONFIG_NOSYSTEM="1", LC_ALL="de_DE.UTF-8")

# (arguments, extra environment, stderr text, operation, cause) of the one record.
# A failure whose leaf has more evidence names it in `evidence`, a part of the record.
cases = (
    (["api", "whoami", "--json"], {}, b"bbr api whoami: MissingCredential (MissingUsername)\nRun `bbr auth login`", "api", "MissingUsername"),
    (["api", "frobnicate"], {}, b"bbr api: bad options (UnknownFlag)\n", "api", "UnknownFlag"),
    (["completion", "record-once-shell"], {}, b"bbr completion: unknown shell (bash|zsh|fish)\n", "completion", "UnknownFlag"),
    (["grammar", "record-once-command"], {}, b"bbr grammar: InvalidGrammarCommand\n", "grammar", "InvalidGrammarCommand"),
    (["grammar", "check", "/record-once-missing-bundle"], {}, b"bbr grammar: FileNotFound\n", "grammar", "FileNotFound"),
    (["grammar", "check", "record-once-bad.tar.gz"], {}, b"bbr grammar: InvalidArchive (BadGzipHeader)\n", "grammar", "BadGzipHeader"),
    (["auth", "status"], {}, b"bbr: no credential for profile; run `bbr auth login` (MissingUsername)\n", "auth", "MissingUsername"),
    (["api", "whoami"], dict(credentials, https_proxy="socks5://record-once.invalid"), b"bbr api whoami: InvalidProxyConfiguration\n", "api", "InvalidProxyConfiguration"),
    (["auth", "status"], dict(credentials, https_proxy="socks5://record-once.invalid"), b"bbr: status failed: transport (InvalidProxyConfiguration)\n", "auth", "InvalidProxyConfiguration"),
)
# Bad usage and a closed live-check switch fail the command before any request.
# Each command validates its arguments before it reads the Credential, so these cases have none.
usage = b"usage:\n  bbr "
acquisition_gate = {"BBR_ALLOW_LIVE_ACQUISITION_GATE": "1"}
mutation_gate = {"BBR_ALLOW_LIVE_MUTATION": "1"}
usage_cases = (
    (["record-once", "record-once-id"], {}, usage, "arguments", "InvalidCharacter"),
    (["check", "record-once", "record-once-id"], {}, usage, "arguments", "InvalidCharacter"),
    (["raw-comments", "record-once"], {}, usage, "arguments", "MissingRequired"),
    (["raw-comment", "record-once", "7", "record-once-id"], {}, usage, "arguments", "InvalidCharacter"),
    (["check-acquisition", "record-once", "7", "record-once-id"], acquisition_gate, usage, "arguments", "InvalidCharacter"),
    (["check-mutation", "record-once", "7", "record-once-extra"], mutation_gate, usage, "arguments", "UnexpectedArgument"),
    (["check-verdict", "record-once"], mutation_gate, usage, "arguments", "MissingRequired"),
    (["check-blobs", "record-once", "record-once-id"], {}, usage, "arguments", "InvalidCharacter"),
)
# An argument after the known ones is bad usage.
extra = "record-once-extra"
usage_cases += tuple(
    (args + [extra], gate, usage, "arguments", "UnexpectedArgument")
    for args, gate in (
        (["record-once", "7"], {}),
        (["https://bitbucket.org/record-once/record-once/pull-requests/7"], {}),
        (["check", "record-once", "7"], {}),
        (["raw-comments", "record-once", "7"], {}),
        (["raw-comment", "record-once", "7", "8"], {}),
        (["detect", "record-once"], {}),
        (["check-verdict", "record-once", "7"], mutation_gate),
    )
)
# A missing Credential fails the command after its arguments are valid.
missing_credential = b"bbr: missing credential: MissingUsername\nRun `bbr auth login`"
credential_cases = (
    (["record-once", "7"], {}, missing_credential, "auth", "MissingUsername"),
    (["check", "record-once", "7"], {}, missing_credential, "auth", "MissingUsername"),
    (["detect"], {}, missing_credential, "auth", "MissingUsername"),
    (["check-blobs", "record-once", "7"], {}, missing_credential, "auth", "MissingUsername"),
)
gate_cases = (
    (["check-acquisition", "record-once", "7"], {}, b"bbr: refusing live acquisition gate without BBR_ALLOW_LIVE_ACQUISITION_GATE=1\n", "arguments", "LiveGateClosed"),
    (["check-mutation", "record-once", "7"], {}, b"bbr: refusing destructive check without BBR_ALLOW_LIVE_MUTATION=1\n", "arguments", "LiveGateClosed"),
    (["check-verdict", "record-once", "7"], {}, b"bbr: refusing destructive check without BBR_ALLOW_LIVE_MUTATION=1\n", "arguments", "LiveGateClosed"),
)
# A proxy on a closed local port refuses the connection, so the transport fails without network access.
with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    refused_proxy = dict(credentials, https_proxy=f"http://127.0.0.1:{probe.getsockname()[1]}")
# check-blobs validates every fixture group before its first request. A request would add a ConnectionRefused record.
blob_args = ["check-blobs", "record-once", "7"]
usage_cases += (
    (blob_args + ["record-once-class", "old", "record-once-path", "-"], refused_proxy, usage, "arguments", "UnknownBlobFixtureClass"),
    (blob_args + ["text", "record-once-side", "record-once-path", "-"], refused_proxy, usage, "arguments", "InvalidBlobFixtureSide"),
    (blob_args + ["text", "old", "record-once-path", "a,,b"], refused_proxy, usage, "arguments", "InvalidBlobFixtureAttributes"),
    (blob_args + ["text", "old", "record-once-path"], refused_proxy, usage, "arguments", "MissingRequired"),
    (blob_args + ["text", "old", "record-once-path", "-", "text", "new", "record-once-path", "-"], refused_proxy, usage, "arguments", "DuplicateBlobFixtureClass"),
)
cases += usage_cases + gate_cases + credential_cases
cases += (
    (["api", "whoami"], refused_proxy, b"bbr api whoami: ConnectionRefused\n", "api", "ConnectionRefused"),
    (
        ["api", "set-verdict", "--repository=record-once", "--pull-request-id=1", "--verdict=approved", "--expected-source-commit=abc123"],
        refused_proxy, b"bbr api set-verdict: ConnectionRefused\n", "api", "ConnectionRefused",
    ),
    (["auth", "status"], refused_proxy, b"bbr: status failed: transport (ConnectionRefused)\n", "auth", "ConnectionRefused"),
)
# These run with an invalid auth file in the data home.
invalid_auth_cases = (
    (["completion", "--list-profiles"], {}, b"bbr completion: InvalidAuthFile\n", "completion", "InvalidAuthFile"),
    (["api", "whoami"], {}, b"bbr api whoami: InvalidAuthFile\n", "api", "InvalidAuthFile"),
    (["record-once", "7"], {}, b"/bbr/auth.toml:1:1: invalid auth file\n", "auth", "InvalidAuthFile"),
    (["check-blobs", "record-once", "7"], {}, b"/bbr/auth.toml:1:1: invalid auth file\n", "auth", "InvalidAuthFile"),
)


def logs(env):
    return set((Path(env["XDG_STATE_HOME"]) / "bbr/diagnostics").glob("*.log"))


with tempfile.TemporaryDirectory(prefix="bbr-record-once-cli-") as directory:
    root = Path(directory)
    home = root / "home"
    home.mkdir()
    env = cli_env(
        HOME=str(home), XDG_CONFIG_HOME=str(root / "config"),
        XDG_STATE_HOME=str(root / "state"), XDG_DATA_HOME=str(root / "data"),
    )
    config = root / "config/bbr/config.toml"
    config.parent.mkdir(parents=True)
    config.write_text("[logging]\nenabled = true\n", encoding="utf-8")
    (root / "record-once-bad.tar.gz").write_bytes(b"\x1f\x8b\x09\x00\x00\x00\x00\x00\x00\x03not-gzip-content")
    def check(args, extra, message, operation, cause, cwd=root, status=1, evidence=""):
        before = logs(env)
        result = subprocess.run(
            [binary, *args], capture_output=True, env=dict(env, **extra), cwd=cwd, timeout=10, stdin=subprocess.DEVNULL,
        )
        records = [line for path in logs(env) - before for line in path.read_text(encoding="utf-8").splitlines()[1:]]
        assert result.returncode == status, (args, result)
        assert len(records) == (0 if cause is None else 1), (args, records, result.stderr)
        assert message in result.stderr, (args, result.stderr)
        assert b"error: Reported" not in result.stderr, (args, result.stderr)
        if cause is not None:
            assert f" operation={operation} " in records[0] and records[0].endswith(f" error={cause}"), (args, records)
            assert evidence in records[0], (args, evidence, records)

    for case in cases:
        check(*case)
    # A request would fail and add its own record. One record with the refusing phase shows that none ran.
    for case in usage_cases:
        check(*case, evidence=" phase=decode ")
    for case in gate_cases:
        check(*case, evidence=" phase=validate ")
    for case in credential_cases:
        check(*case, evidence=" phase=read ")
    for args, extra, _, operation, cause in cases:
        before = logs(env)
        with config.open("rb") as refused_stderr:
            result = subprocess.run(
                [binary, *args], stdout=subprocess.PIPE, stderr=refused_stderr,
                env=dict(env, **extra), cwd=root, timeout=10, stdin=subprocess.DEVNULL,
            )
        records = [line for path in logs(env) - before for line in path.read_text(encoding="utf-8").splitlines()[1:]]
        original = [line for line in records if line.endswith(f" error={cause}")]
        assert result.returncode == 1, (args, result)
        assert len(original) == 1, (args, cause, records)
        if args[0] != "auth":
            assert len(records) == 2, (args, records)
            write_failures = [line for line in records if " phase=write " in line]
            assert len(write_failures) == 1, (args, records)
            assert write_failures[0].endswith(" error=NotOpenForWriting"), (args, records)
        assert f" operation={operation} " in original[0], (args, original)
        if cause == "ConnectionRefused":
            assert " phase=connect " in original[0], (args, original)
    # The transport phase reaches the one record of a refused connection.
    for args in (["api", "whoami"], ["auth", "status"]):
        check(args, refused_proxy, b"ConnectionRefused", "api" if args[0] == "api" else "auth", "ConnectionRefused", evidence=" phase=connect ")
    repository = root / "repository"
    repository.mkdir()
    git = ["git", "-c", "user.name=bbr", "-c", "user.email=bbr@example.invalid", "-c", "commit.gpgsign=false"]
    for command in (["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "base"]):
        subprocess.run([*git, *command], cwd=repository, env=env, check=True, capture_output=True, timeout=10)
    # A failed git command keeps its termination in the record of the error that names it.
    check(
        ["local", "main", "record-once-missing-source"], {}, b"bbr local: cannot resolve SourceRef 'record-once-missing-source': UnknownRef\n",
        "session_load", "UnknownRef", cwd=repository, status=0, evidence=" cause=git termination=exited code=128 error=UnknownRef",
    )
    real_git = shutil.which("git")
    assert real_git is not None
    stub_bin = root / "stub-bin"
    stub_bin.mkdir()
    stub_git = stub_bin / "git"
    stub_git.write_text(
        '#!/bin/sh\n'
        'if [ "$LC_ALL" != C ]; then\n'
        "  printf '%s\\n' 'fatal: kein Git-Repository (oder irgendeines der Elternverzeichnisse): .git' >&2\n"
        '  exit 128\n'
        'fi\n'
        f'exec {shlex.quote(real_git)} "$@"\n',
        encoding="utf-8",
    )
    stub_git.chmod(0o700)
    check(
        ["detect"], dict(detect_env, PATH=f"{stub_bin}:{env['PATH']}"),
        b"branch: <NotAGitRepo>\nremote: <NoRemote>\nresolved: browser\n",
        "startup", None, status=0,
    )
    broken = root / "broken"
    broken.mkdir()
    (broken / ".git").write_text("garbage\n", encoding="utf-8")
    check(
        ["detect"], detect_env, b"branch: <GitFailed>\nremote: <GitFailed>\nresolved: browser\n",
        "startup", "GitFailed", cwd=broken, status=0,
        evidence=" cause=git termination=exited code=128 error=GitFailed",
    )
    (broken / ".git").write_text(f"gitdir: {root}/missing\n", encoding="utf-8")
    check(
        ["detect"], detect_env, b"branch: <GitFailed>\nremote: <GitFailed>\nresolved: browser\n",
        "startup", "GitFailed", cwd=broken, status=0,
        evidence=" cause=git termination=exited code=128 error=GitFailed",
    )
    check(["detect"], detect_env, b"branch: main\nremote: <NoRemote>\nresolved: browser\n", "startup", None, cwd=repository, status=0)
    check(["detect"], detect_env, b"branch: <NotAGitRepo>\nremote: <NoRemote>\nresolved: browser\n", "startup", None, status=0)
    check(
        ["detect", "record-once"], detect_env, b"branch: <NotAGitRepo>\nremote: <NoRemote>\nresolved: browser record-once expanded\n",
        "startup", None, status=0,
    )
    unborn = root / "unborn"
    unborn.mkdir()
    subprocess.run([*git, "init", "-q", "-b", "main"], cwd=unborn, env=env, check=True, capture_output=True, timeout=10)
    check(
        ["detect", "record-once"], detect_env, b"branch: <UnbornBranch>\nremote: <NoRemote>\nresolved: browser record-once expanded\n",
        "startup", None, cwd=unborn, status=0,
    )
    subprocess.run(
        [*git, "remote", "add", "origin", "https://bitbucket.org/record-once-workspace/record-once.git"],
        cwd=unborn, env=env, check=True, capture_output=True, timeout=10,
    )
    check(
        ["detect"], detect_env,
        b"branch: <UnbornBranch>\nremote: record-once-workspace/record-once\nresolved: browser record-once expanded\n",
        "startup", None, cwd=unborn, status=0,
    )
    empty_path = root / "empty-path"
    empty_path.mkdir()
    check(
        ["detect"], dict(detect_env, PATH=str(empty_path)),
        b"branch: <FileNotFound>\nremote: <FileNotFound>\nresolved: browser\n",
        "startup", "FileNotFound", status=0, evidence=" phase=launch ",
    )
    subprocess.run([*git, "checkout", "-q", "--detach"], cwd=repository, env=env, check=True, capture_output=True, timeout=10)
    check(
        ["detect"], detect_env, b"branch: <DetachedHead>\nremote: <NoRemote>\nresolved: browser\n",
        "startup", None, cwd=repository, status=0,
    )
    auth_file = root / "data/bbr/auth.toml"
    auth_file.parent.mkdir(parents=True, exist_ok=True)
    auth_file.write_text("record-once-invalid", encoding="utf-8")
    auth_file.chmod(0o600)
    for case in invalid_auth_cases:
        check(*case)
    # The message names the cause that stopped the Credential read.
    auth_file.unlink()
    auth_file.mkdir()
    check(["record-once", "7"], {}, b"bbr: cannot read the credential: UnsafeAuthTarget\n", "auth", "UnsafeAuthTarget", evidence=" phase=read ")

print("Record-once CLI checks passed. Each failure prints its message and has one diagnostic record.")
