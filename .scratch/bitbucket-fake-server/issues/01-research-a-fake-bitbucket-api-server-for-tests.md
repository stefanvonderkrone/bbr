# 01: Research a fake Bitbucket API server for tests

Status: needs-triage
Type: research
Blocked by: none

## Problem

Agents and tests must not reach the real Bitbucket with the real Credential.
The `shell` deny rules in `opencode.jsonc` block only the command forms that `tools/check_live_run_denial.py` lists.
A new form, such as a new wrapper or a new prefix, can still start bbr with the real environment.
Today some checks need the live API, for example the `check` build steps and `bench-file-acquisition`.
So only the operator can run them, from his own terminal.
The agent rules do not apply to the operator's own terminal.

## Question

Can a local fake server that copies the Bitbucket REST endpoints that bbr uses replace live access?
Answer the question for each use:

1. Manual checks of the TUI by an agent.
2. CLI tests under `zig build test-cli`.
3. The live check steps and the benchmarks that call Bitbucket.

For each use, say what the fake server must do, what bbr must change, and what live behavior the fake server cannot prove.

## What is known today

- `src/http/fake_client.zig` is an in-memory `HttpClient`. It returns canned responses and records the last request. Unit tests and benchmarks use it. It opens no socket.
- `src/http/std_client.zig` has tests that start a loopback server on `127.0.0.1` for redirects and a stalled response.
- The CLI tests in `tests/*_cli_test.py` run under `zig build test-cli`. `zig build test` depends on `test-cli`, and CI runs `zig build test`. So CI runs the CLI tests. `build.zig` clears the caller's environment, and `tests/cli_env.py` exits without `BBR_TEST_CLI=1`. These tests reach no network. No test starts a fake HTTP server for bbr.
- `bbr demo` shows synthetic data with no network, but it still reads the real config. So the deny rules block it for agents.
- `src/bitbucket/client.zig` builds every URL from the constant `base_url`, `https://api.bitbucket.org/2.0`. bbr has no setting for another base URL.
- The pull-request URL parse in `src/bitbucket/url.zig` accepts only the hosts `bitbucket.org` and `api.bitbucket.org`.
- `src/http/std_client.zig` reads the `http_proxy` and `https_proxy` variables. A proxy that gets a plain `http://` request sees the Credential header (inferred). For an `https://` request, the proxy sees only a CONNECT tunnel (inferred). Without a trusted certificate, a proxy cannot send bbr to a fake server (inferred).
- The Credential comes from the Profile in `$XDG_DATA_HOME/bbr/auth.toml` (`src/bitbucket/auth.zig`). The variables `BITBUCKET_USERNAME`, `BITBUCKET_TOKEN`, and `BITBUCKET_WORKSPACE` override each field (`src/bitbucket/credential.zig`). A fake server needs a fake Credential only.

The REST paths in `src/bitbucket/client.zig`, under `base_url`:

| Area | Paths |
| --- | --- |
| Authenticated Account | `GET /user`, `GET /user/workspaces`, `GET /users/{id}` |
| Workspace | `GET /repositories/{workspace}?pagelen=1`, `GET /workspaces/{workspace}/members`, the workspace PullRequest list |
| PullRequest | `GET`, `POST`, and `PUT` on `/repositories/{workspace}/{repo}/pullrequests` and `/pullrequests/{id}`, `POST .../decline`, `GET /commit/{commit}/pullrequests` |
| Diff and files | `GET .../pullrequests/{id}/diff`, `GET .../src/{commit}/{path}` with and without metadata |
| Comments | list, get, create, update, and delete under `.../pullrequests/{id}/comments` |
| Reviewer Verdict | approve and request changes under `.../pullrequests/{id}`, and their removal |
| Branches | `GET` and `POST` on `.../refs/branches`, `GET .../refs/branches/{name}` |
| Default Reviewers | `GET .../default-reviewers`, `GET .../effective-default-reviewers` |

The research must confirm this table against the code, because the table is a summary.
It must also cover the `next` links of paged responses, rate limits with `Retry-After`, and error bodies.

## Answer

The findings are in [research/fake-server.md](../research/fake-server.md).
The research recommends a small stateful fake server in Python stdlib with synthetic data only.
It also requires a base URL override in bbr.
bbr must accept the override only for a loopback `http://` URL and a Credential from the `BITBUCKET_*` variables.
The first slice is a read-only TUI startup against the fake server.
Triage decides the slices.

## Points to answer

- How bbr selects the fake server. Options are a base URL setting that only tests can set, a build option, or a loopback host rule. The choice must not let a Comment or a `next` link send the Credential to another host.
- Whether the fake server is Python under `tests/`, Zig under `src/`, or a fixture recorder. Name the cost of each.
- How the fake server gets its data: hand-written fixtures, or `src/bitbucket/testdata`.
- Which live checks still need the real Bitbucket after the change, and why.

## Comments
