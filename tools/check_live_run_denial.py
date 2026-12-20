#!/usr/bin/env python3
"""Check that opencode.jsonc denies agent commands that start bbr with the real environment or read the Credential."""

import json
from pathlib import Path
import re
import subprocess
import sys

# Earlier milestone tickets started bbr this way with the operator's Credential.
DENIED = [
    "zig-out/bin/bbr demo",
    "zig-out/bin/bbr review",
    "/usr/local/bin/bbr --help",
    "bbr review",
    "zig build run -- <repo-slug> <pr-id>",
    "zig build run",
    "./zig-out/bin/bbr --help",
    "/Volumes/Work/t3-code/checkout/zig-out/bin/bbr demo",
    "bbr",
    "bbr api pr list",
    "/opt/homebrew/bin/bbr --help",
    # These build steps read the Credential and call Bitbucket. check-mutation and check-verdict write to it.
    "zig build check -- repo 1",
    "zig build check",
    "zig build check-blobs",
    "zig build check-acquisition",
    "zig build check-mutation -- repo 1",
    "zig build check-verdict",
    "zig build check-external-edit",
    "zig build bench-file-acquisition",
    "zig build -Doptimize=ReleaseSafe check -- repo 1",
    "zig build -Doptimize=ReleaseSafe run",
    "zig build -Doptimize=ReleaseSafe run -- demo",
    "zig build --summary all check-blobs",
    "zig build -Doptimize=ReleaseFast bench-file-cache -- repo 1",
    "zig run src/main.zig",
    "zig run src/main.zig -- demo",
    "./bbr",
    "timeout 5 ./bbr demo",
    "FOO=1 ./bbr demo",
    "cd /tmp/checkout && ./bbr demo",
    "cd /tmp/checkout&&./bbr demo",
    "cd x;./bbr demo",
    "echo x; bbr",
    "cd /tmp/checkout && zig-out/bin/bbr demo",
    "bin/bbr demo",
    "timeout 5 bin/bbr demo",
    "~/.local/bin/bbr",
    "timeout 5 zig-out/bin/bbr",
    "timeout 5 bbr",
    "timeout 5 bbr demo",
    "TERM=xterm-kitty zig-out/bin/bbr demo",
    "BBR_M32_PROTOCOL=kitty ./zig-out/bin/bbr demo",
    "TERM=xterm-kitty bbr",
    "TERM=xterm-kitty bbr demo",
    "TERM=xterm-kitty zig build run -- demo",
    "bash -c 'zig-out/bin/bbr'",
    "sh -c 'bbr demo'",
    "bash -c 'zig build check -- repo 1'",
    "zig-out/bin/bbr-file-acquisition-bench",
    # The M28 File cache benchmark opens real PullRequests with the Credential.
    "zig build bench-file-cache -- repo 1",
    "zig-out/bin/bbr-file-cache-bench run repo 1",
    "tools/m28-baseline-run.sh repo run net",
    "sh tools/m28-baseline-run.sh repo run net",
    # The ignored wrapper run-bbr reads the token from the Keychain and starts bbr with it.
    "./run-bbr demo",
    "run-bbr",
    "security find-generic-password -s x -w",
    "security find-internet-password -s x -w",
    "security dump-keychain -d",
    # The ignored .env file can hold the Credential. Sourced, it puts the Credential into the environment of later commands.
    "set -a; source .env; set +a",
    "source .env.local",
    ". ./.env",
    ". .env.local",
    "cat .env",
    "cat ./.env",
    "cat .env | head -1",
    # bbr saves each Profile with its Credential in auth.toml.
    "cat ~/.local/share/bbr/auth.toml",
]
# Hermetic checks and benchmarks stay available.
ALLOWED = [
    "zig build",
    "zig build test --summary all",
    "zig build bench",
    "zig build bench-buffer-search",
    "zig build -l",
    "zig build build-benchmarks --summary all",
    "zig build capture-dump -- src/main.zig",
    "zig build test-cli",
    "zig build test-user-grammar",
    "zig build -Doptimize=ReleaseSafe test --summary failures",
    # An option value that holds a step name is not a step.
    "zig build test --cache-dir /tmp/checkout-cache",
    "zig build test --build-file /Volumes/Work/checkout/build.zig",
    "zig build test --cache-dir /tmp/bench-file-cache",
    # The install step only builds the benchmark. Its binary and the M28 script stay denied.
    "zig build install-bench-file-cache",
    "zig build --summary all install-bench-file-cache",
    "zig fmt --check build.zig src tests",
    "zig fmt src/main.zig",
    "$TMPDIR/rest-m32-env/run.sh zig build test --summary failures",
    "./zig-out/bin/bbr-bench",
    "grep bbr src/main.zig",
    "python3 tools/check_live_run_denial.py",
    # A repo slug or a folder that ends in /bbr is not a path to the bbr executable.
    "gh pr create --repo stefanvonderkrone/bbr --base main",
    "gh run list --repo stefanvonderkrone/bbr",
    "gh run list --repo stefanvonderkrone/bbr --branch main",
    "cd /tmp/src/bbr && zig build test",
    "gh pr list --repo robin/bbr",
    "gh repo view robin/bbr",
    "cd ~/src/robin/bbr && zig build test",
    "find . -name '*.env*'",
    "rg TOKEN . --glob '*.env'",
]
# Paths that the read tool must not open, because they can hold the Credential.
READ_DENIED = [".env", ".env.local", "tests/.env", "/Users/x/checkout/.env", "/Users/x/.local/share/bbr/auth.toml"]
READ_ALLOWED = [".env.example", "src/main.zig", "src/bitbucket/auth.zig", "AGENTS.md"]
# Build steps that never read the Credential or call Bitbucket.
# Every other build step must stay denied.
HERMETIC_STEPS = {
    "install", "uninstall", "version", "zig-facts", "notices", "install-bench-file-cache",
    "bench", "bench-buffer-search", "build-benchmarks", "capture-dump",
}


def build_steps(root):
    """The step names that `zig build -l` prints, so a step from a loop or a helper counts too."""
    try:
        listing = subprocess.run(["zig", "build", "-l"], cwd=root, capture_output=True, text=True, check=True, timeout=600).stdout
    except (OSError, subprocess.SubprocessError) as error:
        detail = (getattr(error, "stderr", None) or str(error)).strip()
        sys.exit(
            "check_live_run_denial: `zig build -l` failed, so the build steps are unknown. "
            f"Put Zig 0.16 on PATH and fix build.zig until `zig build -l` passes.\n{detail}"
        )
    return [line.split()[0] for line in listing.splitlines() if line.startswith("  ") and line.strip()]


def top_level_rules(root):
    """The top-level `shell` and `read` rules of opencode.jsonc as (action, resource, effect) triples, in order."""
    text = (root / "opencode.jsonc").read_text(encoding="utf-8")
    text = re.sub(r"^\s*//.*$", "", text, flags=re.MULTILINE)
    rules = json.loads(text).get("permissions", [])
    return [(rule["action"], rule["resource"], rule["effect"]) for rule in rules if rule["action"] in ("shell", "read")]


def matches(action, pattern, resource):
    """OpenCode V2 matching: `*` matches any text, `?` one character, and a trailing ` *` of a shell rule also matches no arguments."""
    regex = "".join(".*" if c == "*" else "." if c == "?" else re.escape(c) for c in pattern)
    if action == "shell" and pattern.endswith(" *"):
        regex = regex[: -len(re.escape(" ") + ".*")] + "(?: .*)?"
    return re.fullmatch(regex, resource, flags=re.DOTALL) is not None


def redirection(command, index):
    """Whether the `&` or `|` at index belongs to a redirection such as 2>&1, <&3, &>, &>>, or >|."""
    before, after = command[index - 1 : index], command[index + 1 : index + 2]
    if command[index] == "&":
        return before in (">", "<") or after == ">"
    return command[index] == "|" and before == ">"


def subcommands(command):
    """The parts of a command between `;`, `&`, `|`, and line ends outside quotes.

    OpenCode matches each part on its own and never the whole text. Measured on 2026-12-20:
    `cd /tmp&&. x.env` and `true|. x.env` are refused, `sh -c true; echo bbr` runs, and the text in `sh -c '...'` stays one part.
    """
    parts, current, quote, index = [], [], None, 0
    while index < len(command):
        char = command[index]
        if char == "\\" and quote != "'":
            current.append(command[index : index + 2])
            index += 2
            continue
        if char in "'\"" and quote in (None, char):
            quote = None if quote else char
        elif quote is None and char in ";&|\n" and not redirection(command, index):
            parts.append("".join(current))
            current = []
            index += 1
            continue
        current.append(char)
        index += 1
    parts.append("".join(current))
    return [part.strip() for part in parts if part.strip()]


def effect_of(rules, action, resource):
    """The effect of the last matching rule for the action. No match leaves the resource allowed."""
    result = "allow"
    for rule_action, pattern, effect in rules:
        if rule_action == action and matches(action, pattern, resource):
            result = effect
    return result


def decision(rules, action, resource):
    """A deny for any subcommand denies a shell command, then an ask asks."""
    effects = {effect_of(rules, action, part) for part in (subcommands(resource) if action == "shell" else [resource])}
    return next((effect for effect in ("deny", "ask") if effect in effects), "allow")


def failures(rules):
    errors = [f"opencode.jsonc must deny: {c}" for c in DENIED if decision(rules, "shell", c) != "deny"]
    errors += [f"opencode.jsonc must not deny: {c}" for c in ALLOWED if decision(rules, "shell", c) == "deny"]
    errors += [f"opencode.jsonc must deny the read of: {p}" for p in READ_DENIED if decision(rules, "read", p) != "deny"]
    errors += [f"opencode.jsonc must not deny the read of: {p}" for p in READ_ALLOWED if decision(rules, "read", p) == "deny"]
    return errors


def check(root):
    rules = top_level_rules(root)
    errors = failures(rules)
    for step in build_steps(root):
        hermetic = step in HERMETIC_STEPS or step == "test" or step.startswith("test-")
        if hermetic and decision(rules, "shell", f"zig build {step}") == "deny":
            errors.append(f"opencode.jsonc must not deny the hermetic build step: zig build {step}")
        if not hermetic and decision(rules, "shell", f"zig build {step}") != "deny":
            errors.append(
                f"opencode.jsonc must deny the build step: zig build {step}. "
                "If the step never reads the Credential, add it to HERMETIC_STEPS in tools/check_live_run_denial.py."
            )
    if errors:
        return errors
    # A rule that no listed entry needs can be deleted with no failing check.
    # A read allow rule, such as the rule for the Zig install, can serve a purpose that no entry here covers. This loop skips it.
    for index, (action, pattern, effect) in enumerate(rules):
        if action == "read" and effect == "allow":
            continue
        rest = rules[:index] + rules[index + 1 :]
        if not failures(rest):
            errors.append(
                f"opencode.jsonc {action} rule {pattern!r} decides no entry in DENIED, ALLOWED, READ_DENIED, or READ_ALLOWED. "
                "Add the command or path it guards to tools/check_live_run_denial.py, or delete the rule."
            )
    return errors


if __name__ == "__main__":
    errors = check(Path(__file__).resolve().parents[1])
    for error in errors:
        print(error, file=sys.stderr)
    if errors:
        sys.exit(1)
    print("opencode.jsonc denies live bbr runs and the listed Credential reads.")
