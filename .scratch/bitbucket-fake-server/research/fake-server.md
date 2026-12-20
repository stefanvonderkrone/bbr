# A fake Bitbucket Cloud API server for bbr

Research date: 1 December 2026. Repository: `bbr`, branch `m32-reviewbody-image-rendering-investigation`.

The line numbers and file paths come from the branch before the merge of `main` on 16 December 2026. That merge deleted `docs/rules/`, the glossaries, and the `IMPLEMENTATION.md` files that this note cites. The live run rule now lives in `AGENTS.md` and `opencode.jsonc`.

Each claim has a tag. **Verified** means that I read the cited file or page. **Inferred** means that I reasoned from the cited sources and did not run or test the claim.
This document uses `<workspace>`, `<repo>`, `<id>`, and `<comment-id>` as placeholders. It names no real Workspace, Repository, PullRequest, or Comment.

## Summary

- bbr talks to Bitbucket only through the `HttpClient` interface (`src/http/client.zig:39-51`). `StdHttpClient` is the only real transport (`src/http/std_client.zig:1-3`). Git calls are local only. (Verified)
- The API base URL is a compile-time constant, `base_url = "https://api.bitbucket.org/2.0"` (`src/bitbucket/client.zig:22`). No environment variable or config value changes it. (Verified by grep. No source file reads such a variable.)
- Unit tests already avoid the network with `FakeHttpClient` (`src/http/fake_client.zig`). It returns canned responses by call order or by URL substring. It has no state, so a POST does not change a later GET. It cannot serve the real binary. (Verified)
- CLI tests (`zig build test-cli`) avoid the network with a proxy trick. They set `https_proxy` to an invalid `socks5://` URL or to a closed loopback port, so the request fails before it leaves the machine (`tests/api_auth_cli_test.py:25-26`, `tests/record_once_cli_test.py:29-35`). So no CLI test checks a successful response. (Verified)
- Recommendation: a small stateful fake server in Python stdlib (`http.server`) that serves synthetic data, plus a runtime base URL override that bbr accepts only for a loopback `http://` URL. A wrapper starts the fake server and runs bbr with a fake Credential and isolated XDG homes. The agent deny rules then allow only the wrapper. Details are in [Recommendation](#recommendation).

## 1. What bbr calls

### Transport, headers, and auth

- Every request goes through `Client.send` (`src/bitbucket/client.zig:167-180`), which calls `HttpClient.send` and classifies the status (`classify`, `src/bitbucket/client.zig:2528-2541`). Status classes: 2xx success, 400 `BadRequest`, 401 `Unauthorized`, 403 `Forbidden`, 404 `NotFound`, 409 `Conflict`, 429 `RateLimited`, 5xx `ServerError`, other `UnexpectedStatus`. (Verified)
- Auth is HTTP Basic: `Basic base64(username:token)` (`src/bitbucket/credential.zig:33-43`). The Credential comes from `BITBUCKET_USERNAME`, `BITBUCKET_TOKEN`, and `BITBUCKET_WORKSPACE` (`src/bitbucket/credential.zig:25-31`) or from an `auth.toml` Profile (`src/bitbucket/GLOSSARY.md:71`). (Verified)
- JSON requests send `authorization`, `accept: application/json`, and `content-type: application/json` when a body exists (`src/bitbucket/client.zig:320-337`). The diff request sends `accept: text/plain` (`src/bitbucket/client.zig:396-406`). The file request sends `accept: text/plain`, or `application/json` for `?format=meta` (`src/bitbucket/client.zig:476-499`). (Verified)
- `StdHttpClient` follows up to 3 redirects for a request without a body and none for a request with a body (`src/http/std_client.zig:68-72`). It asks for identity encoding only (`src/http/std_client.zig:74-75`). It reads `Retry-After` only on 429 and 5xx (`src/http/std_client.zig:99-103`, `182-260`). It skips the body on 1xx, 204, and 304 (`src/http/std_client.zig:110-115`). (Verified)
- An error body is parsed as `{"error": {"message": ..., "detail": {"required": [...], "granted": [...]}}}` to report missing token scopes, with the token redacted (`src/bitbucket/client.zig:101-154`, `1747-1790`). (Verified)
- `StdHttpClient.initDefaultProxies` reads `http_proxy`, `https_proxy`, `all_proxy`, and `no_proxy`. It rejects a non-HTTP proxy scheme and a non-empty bypass list next to a proxy (`src/http/std_client.zig:30-39`, `154-180`). `https_proxy` applies only to `https` URLs and `http_proxy` only to `http` URLs (`src/http/std_client.zig:296-323`). (Verified)

### Endpoints

All paths are under `https://api.bitbucket.org/2.0`. `{ws}` is the Credential's Workspace. (All rows verified at the cited lines of `src/bitbucket/client.zig`.)

| Method | Path | Client function | Line |
| --- | --- | --- | --- |
| GET | `/repositories/{ws}/{repo}/pullrequests/{id}` | `getPullRequest` | 184-201 |
| POST | `/repositories/{ws}/{repo}/pullrequests` | `createPullRequest` | 214-223 |
| PUT | `/repositories/{ws}/{repo}/pullrequests/{id}` | `updatePullRequest` | 225-236 |
| POST | `/repositories/{ws}/{repo}/pullrequests/{id}/decline` | `declinePullRequest` | 238-247 |
| GET | `/repositories/{ws}/{repo}/commit/{commit}/pullrequests?fields=...` | `listCommitPullRequests` | 249-259 |
| GET | `/repositories/{ws}/{repo}/refs/branches` (paged) | `listBranches` | 262-267 |
| GET | `/repositories/{ws}/{repo}/refs/branches/{name}` | `getBranch` | 269-280 |
| POST | `/repositories/{ws}/{repo}/refs/branches` | `createBranch` | 282-295 |
| GET | `/repositories/{ws}/{repo}/default-reviewers` and `/effective-default-reviewers` (paged) | `listDefaultReviewers` | 297-305 |
| GET | `/repositories/{ws}/{repo}/pullrequests?state=...` or `?q=...` with `fields` (paged) | `listPullRequests`, `listPullRequestsPage` | 344-376 |
| GET | `/repositories/{ws}/{repo}/pullrequests/{id}/diff` (raw text) | `getDiff` | 383-410 |
| GET | `/repositories/{ws}/{repo}/src/{commit}/{path}` (raw bytes) and `?format=meta` (JSON) | `getFileBlob`, `checkFileBlob`, `getFileMeta` | 418-500, 1687-1732 |
| POST | `/repositories/{ws}/{repo}/pullrequests/{id}/comments` | `createComment`, `createCommentAttempt` | 509-600 |
| GET | `/users/{user_id}` | `getUser` | 602-631 |
| GET | `/user` | `getAuthenticatedAccountUuid` | 633-652 |
| GET | `/repositories/{ws}?pagelen=1` (Workspace probe) | `checkWorkspace` | 654-672 |
| POST and DELETE | `/repositories/{ws}/{repo}/pullrequests/{id}/approve` and `/request-changes` | `changeReviewerVerdict` (reads the PullRequest before and after) | 674-765 |
| PUT | `/repositories/{ws}/{repo}/pullrequests/{id}/comments/{cid}` | `updateComment` | 767-799 |
| DELETE | `/repositories/{ws}/{repo}/pullrequests/{id}/comments/{cid}` | `deleteComment` | 801-828 |
| GET | `/repositories/{ws}/{repo}/pullrequests/{id}/comments` (paged) | `getCommentsRaw`, `getComments`, `getCommentsPage` | 830-950 |
| GET | `/repositories/{ws}/{repo}/pullrequests/{id}/comments/{cid}` | `getCommentRaw`, `getComment` | 862-891, 1403-1432 |
| GET | `/user/workspaces` (paged) | `listWorkspaces` | 955-961 |
| GET | `/workspaces/{ws}/members` (paged, also in parallel) | `listWorkspaceMembers`, `listWorkspaceMembersConcurrent` | 964-992 |
| GET | `/workspaces/{ws}/pullrequests/{user}` or per-Repository PullRequest lists (parallel) | `listWorkspacePullRequests` | 1082-1121 |
| GET | `/workspaces/{ws}` | `getWorkspace` | 1124-1153 |
| GET | `/repositories/{ws}?fields=...` (paged) | `listRepositories` | 1155-1193 |
| GET | `/repositories/{ws}/{repo}` | `getRepository` | 1195-1224 |
| GET | `/repositories/{ws}/{repo}/pullrequests/{id}/commits` (paged) | `listPrCommits` | 1227-1242 |
| GET | `/repositories/{ws}/{repo}/commits/{revision}` and `/commits?include=...&exclude=...` (paged) | `listRepoCommits`, `listRepoCommitRange` | 1244-1280 |
| GET | `/repositories/{ws}/{repo}/diff/{from}..{to}` and `/patch/{from}..{to}` (raw text) | `getCompareDiff` | 1370-1401 |
| POST and DELETE | `/repositories/{ws}/{repo}/pullrequests/{id}/comments/{cid}/resolve` | `resolveComment`, `reopenComment` | 1434-1487 |
| GET | `/repositories/{ws}/{repo}/pullrequests/{id}/tasks` (paged) | `listTasks` | 1489-1506 |
| GET, PUT, DELETE | `/repositories/{ws}/{repo}/pullrequests/{id}/tasks/{tid}` | `getTask`, `updateTask`, `deleteTask`, `setTaskState` | 1508-1538, 1585-1675 |
| POST | `/repositories/{ws}/{repo}/pullrequests/{id}/tasks` | `createTask` | 1540-1583 |

`auth login` and `auth status` call `GET /user` and then the Workspace probe (`src/main.zig:1107-1131`, `1275-1294`). (Verified)

### Paging

- `pagelen`: each list sends the largest page that its endpoint accepts unless the caller asks for a size. The maximums are 50 for PullRequest lists and 100 for the others (`max_pagelen`, `src/bitbucket/client.zig:2594-2614`). `src/bitbucket/IMPLEMENTATION.md` ("Page size") records that Bitbucket returns HTTP 400 "Invalid pagelen" above the maximum on most endpoints. (Verified)
- `fields`: PullRequest, Repository, and commit-PullRequest lists send a `fields` value that `partialFields` derives from the decoded page type (`src/bitbucket/client.zig:1792-1807`, `2616`). Without `fields`, the commit-PullRequest endpoint returns a short object that does not decode (`src/bitbucket/IMPLEMENTATION.md`, "Partial responses"). A fake must return the selected fields at least. It can return more, because decoding ignores unknown fields (`src/bitbucket/client.zig:63-69`). (Verified)
- `next`: `listPages` follows `next` one page at a time (`src/bitbucket/client.zig:1282-1360`). It fails with `MalformedResponse` when a `next` link repeats a page (`FollowedPages.follow`, `1902-1908`). (Verified)
- Numbered pages: `listPagesConcurrent` reads page 1. When the page has `size` and a numbered `next` link, it requests the other pages as `page=N` in parallel (`src/bitbucket/client.zig:998-1080`). `numberedNext` accepts a `next` link only when it starts with the same path as the first URL and has `page=N+1` (`src/bitbucket/client.zig:2187-2199`). So a fake must build `next` links from its own base URL, or bbr falls back to sequential paging. (Verified)
- Opaque cursors: the commit list uses an opaque `ctx` parameter and the plain Default Reviewer list an opaque `page` value (`src/bitbucket/IMPLEMENTATION.md`, "Numbered pages"). (Verified)
- `q` and `state`: Bitbucket ignores `state` when `q` is present, so `pullRequestListUrl` puts the states into `q` (`src/bitbucket/client.zig:2630-2667`, `src/bitbucket/IMPLEMENTATION.md`, "PullRequest states and q"). A fake that filters must parse a small subset of the Bitbucket query language: `state="..."` with `OR`, and `AND` with `source.branch.name`, `author.uuid`, `reviewers.uuid`, plus a caller query in parentheses. (Verified for the URL shape. The parse subset is inferred.)
- `sort` is passed through (`pageUrlWithBase`, `src/bitbucket/client.zig:1811-1835`). (Verified)

### Other response details that a fake must copy

- Outdated Comments: bbr derives Outdated status from `links.code.href`, which has the form `.../diff/{ws}/{repo}:{src}..{dst}?path=...`. It compares the commit pair with the PullRequest head commits by prefix (`src/bitbucket/client.zig:2994-3031`). The parse does not depend on the host. (Verified)
- Account mentions use `@{account_id}`, and the Session resolves each one through `GET /users/{id}` (`src/bitbucket/IMPLEMENTATION.md`, "Account mentions"). (Verified)
- The real diff endpoint answers with HTTP 302 to `/diff/{spec}` in Atlassian's spec (see section 3c). bbr follows the redirect for a GET. A fake can answer 200 directly, or send a 302 to cover the redirect path. (Spec verified. bbr's behavior on a real 302 is inferred from `src/http/std_client.zig:71`.)

### Non-REST calls

- Git: `ShellGitClient` runs only local commands such as `rev-parse`, `remote get-url`, `symbolic-ref`, and `diff` (`src/git/client.zig:181-252`). No source file runs `git fetch`, `clone`, `pull`, or `push`. (Verified by grep.)
- The PullRequest URL parse accepts only the `bitbucket.org` and `api.bitbucket.org` hosts (`src/bitbucket/url.zig:71`), and the Git remote parse only `bitbucket.org` (`src/git/remote.zig:91`). Both parse strings and send no request. A fake session can still pass a `https://bitbucket.org/<workspace>/<repo>/pull-requests/<id>` URL, because only the base URL decides where requests go. (Verified for the host checks. The consequence is inferred.)

## 2. What exists already

- `HttpClient` interface (`src/http/client.zig:39-51`). ADR-0003 makes it a swappable interface with a fake for every implementation (`docs/adr/0003-swappable-seams-std-http-sqlite-treesitter.md:12-21`). (Verified)
- `FakeHttpClient` (`src/http/fake_client.zig:31-180`): a fixed status and body, or a scripted list of `Canned` responses matched by call index or by a URL substring (`request_key`). It records the last 32 URLs and methods, can inject a transport error and phase, can hold a response until a test releases it, and fails after `max_calls`. It is in the core module, so benchmarks compile it too (`src/root.zig:11`). It has no state: a POST to `/comments` does not add a Comment to the next list. (Verified)
- Loopback server in Zig tests: `src/http/std_client.zig:385-470` opens a `127.0.0.1:0` listener with `std.Io.net` and serves raw HTTP to `StdHttpClient`. This shows that `zig build test` can run a loopback server without extra tools. (Verified)
- Fixtures: `src/bitbucket/testdata/` holds two JSON files, one PullRequest and one Comment list, that `client.zig` tests load. Test strings in `src/bitbucket/client.zig`, `src/bitbucket/url.zig`, and `src/git/remote.zig` use names that look like real Workspaces and Repositories. Do not copy these files or names into a fake server's data set. Write new synthetic data. (Verified that the files and names exist. That they are real is inferred.)
- CLI tests: `zig build test-cli` runs each `tests/*_cli_test.py` with the built binary, a cleared environment, `PATH`, and `BBR_TEST_CLI=1` (`build.zig:286-287`, `495-530`, `tests/cli_env.py:7-11`). The tests that reach the HTTP layer stop it with an invalid or refused proxy (see Summary). `zig build test` depends on `test-cli` (`build.zig:461`), and CI runs `zig build test` (`.github/workflows/ci.yml:80`). So CI runs the CLI tests. (Verified)
- `src/api/cli.zig` tests drive the real verb handlers with `FakeHttpClient` (`src/api/cli.zig:547`, `652`, `1083-1565`, `docs/rules/cli.md:33-37`). (Verified)
- Benchmarks: `zig build bench` and `bench-buffer-search` use synthetic data. `bench-file-acquisition remote <repo> <id>` builds a `StdHttpClient` and calls the live API (`src/benchmark/file_acquisition.zig:65-96`, `build.zig:116-129`). (Verified)
- Live checks: `zig build check`, `check-blobs`, `check-acquisition`, `check-mutation`, and `check-verdict` run the binary against the live API (`build.zig:147-185`). The last three need `BBR_ALLOW_LIVE_ACQUISITION_GATE=1` or `BBR_ALLOW_LIVE_MUTATION=1` (`src/main.zig:599-601`, `660-662`, `699-701`). (Verified)
- Offline paths: `bbr demo` runs the TUI on a built-in diff and Comment set with no network (`src/main.zig:1411-1440`). LocalReview runs on local Git only (ADR-0004). These cover TUI paint and navigation but not the Bitbucket adapter. (Verified)
- Base URL: not configurable. `base_url` is a `const` (`src/bitbucket/client.zig:22`), and 32 other uses in the non-test code of `client.zig` concatenate it at compile time or format it in. `Client.init(http, cred)` is the only constructor (`src/bitbucket/client.zig:157-159`). `StdHttpClient` and `Client` are built at 11 sites in `src/main.zig` (lines 271, 525, 540, 554, 636, 668, 707, 781, 887, 1110, 1275), at `src/api/cli.zig:345`, and at `src/benchmark/file_acquisition.zig:78`. (Verified)
- Agent deny rules: `opencode.jsonc` on this branch denies `bbr` and a path to a `bbr` binary that is `bin/bbr`, ends in `/bin/bbr`, or is `./bbr`. A binary outside a `bin` folder stays open through any other path, such as `../bbr`. The rules also cover a `VAR=value` prefix, a `timeout` prefix, and `sh -c` text that names `bbr`. The rules also deny `zig build run`, the `zig build` check steps, `bench-file-acquisition`, `zig run`, `run-bbr`, `security find-*`, and `security dump-keychain`. They also deny a sourced or printed `.env` file and a printed `auth.toml`. The `read` deny rules cover `.env`, `.env.*`, and `auth.toml`. `tools/check_live_run_denial.py` fails when an entry in its `DENIED` or `READ_DENIED` list is not denied. It also fails when an entry in its `ALLOWED` or `READ_ALLOWED` list is denied. The CI step `Check the live bbr run denial` runs it (`.github/workflows/ci.yml:30`). `docs/rules/build-and-checks.md` ("No live bbr run by an agent") states the rule. `main` does not have these rules or the check yet. (Verified)

## 3. Options

### (a) A small in-repo server with synthetic data

Two variants: Python stdlib `http.server` with `ThreadingHTTPServer`, or Zig `std.http.Server` in a test or a tool executable.

- Fidelity: as high as the data and handlers that we write. It can hold state, so a POSTed Comment shows up in the next list, a Task changes state, and a Reviewer Verdict changes the PullRequest. It can produce numbered and opaque `next` links, `size`, 400 above `pagelen` maximums, `fields` filtering, 401 for a wrong Credential, 429 with `Retry-After`, 5xx, a 302 diff redirect, slow responses, and dropped connections. It exercises the real `StdHttpClient` over plain HTTP, but not TLS. (Inferred)
- Effort: medium. About 35 routes (section 1), but most are CRUD on 6 object kinds: Workspace, Repository, Branch, PullRequest, Comment, Task. Plus users and members. The `q` subset parse is small. (Inferred)
- Python: the existing CLI tests are Python stdlib, and `zig build test` already needs `python3` (`build.zig:217-225`, `addTestScripts`). A `*_cli_test.py` can start the server in a thread on port 0. A manual session runs `python3 tools/fake_bitbucket.py --port 0` and reads the chosen port. (Verified for the existing Python use. The rest is inferred.)
- Zig: no second language for the data model, and a test in `zig build test` can run the server in-process the way `std_client.zig` tests do, so it runs in-process without a subprocess. But a stateful router with JSON in Zig is more code than the same in Python, and every change rebuilds. (Inferred)
- Fit with CI: CI runs `zig build test`, which depends on `test-cli` (`build.zig:461`). So a new `*_cli_test.py` against the fake runs in CI with no new CI step. The naming rule gives the binary only to `*_cli_test.py` (`build.zig:519-529`). (Verified)

### (b) Record and replay of real responses

- Fidelity: highest on day one for the endpoints that were recorded. It drifts as soon as Bitbucket changes, and it has no state unless someone adds it. (Inferred)
- Risk: a recording contains real Workspace names, Repository names, PullRequest ids, Comment bodies, account ids, UUIDs, emails, commit hashes, and file contents. The repo is public, so every recording needs a scrubber, and one missed field leaks private data. Recording also needs a live run with the real Credential, which is what this work wants to remove. (Inferred)
- Effort: low to record (WireMock has a record mode: https://wiremock.org/docs/record-playback/), high to scrub and keep safe. (The URL is a WireMock doc page that I did not open. The effort is inferred.)
- Use: at most, a human records the shape of one response, deletes the values, and the shape informs the synthetic data in option (a). Never commit a recording. (Inferred)

### (c) Existing tools

- Atlassian publishes an OpenAPI spec for Bitbucket Cloud. The intro page names `https://api.bitbucket.org/swagger.json` as canonical (https://developer.atlassian.com/cloud/bitbucket/rest/intro/, "Open API Specification"). An OpenAPI 3.0.0 version is at https://dac-static.atlassian.com/cloud/bitbucket/swagger.v3.json. I downloaded it: `openapi` 3.0.0, 173 paths, server `https://api.bitbucket.org/2.0`, security schemes `basic`, `oauth2`, `api_key`. All bbr paths that I checked exist in it. It has 0 `example` keys and 49 `examples` keys in 1.39 MB. The PullRequest diff path documents only a 302 response. (Verified)
- The spec has gaps. Atlassian bug BCLOUD-23556 reports endpoints without a request body, among them `POST .../refs/branches`, which bbr calls (https://jira.atlassian.com/browse/BCLOUD-23556). (Verified from the search result text.)
- Prism (`@stoplight/prism-cli`, Node 18.20.1 or later) mocks any OpenAPI 3 document with static or generated responses and can validate requests. Its roadmap lists data persistence as not done, so it has no state (https://github.com/stoplightio/prism, README "Roadmap"). With few examples, its answers are schema-generated, a raw diff becomes a 302 with no body, and `next` links do not point back at the mock. bbr would decode the JSON but show nonsense, and paging and Outdated logic would not get exercised. Prism is good for a contract check of request shapes in `prism proxy` or `--errors` mode. The go-bitbucket project plans exactly that (https://github.com/ktrysmt/go-bitbucket/issues/361). (README verified. The fit for bbr is inferred.)
- WireMock (Java or Docker) has stub mappings, response templates, and stateful "scenarios" (https://wiremock.org/docs/stateful-behaviour/). It can model everything in option (a), but as many JSON mappings, with a JVM or Docker dependency that the repo does not have today. (Docs verified. The fit is inferred.)
- Mockoon has the same trade-offs as WireMock with a Node or desktop runtime. (Inferred. I did not read its docs.)

### (d) An in-process fake behind `HttpClient`

- A new `FixtureHttpClient`, or a stateful extension of `FakeHttpClient`, that main.zig selects instead of `StdHttpClient`, for example with a build option `-Dfake-bitbucket` or an environment variable. (Inferred)
- Fidelity: the same data model as option (a), but it skips `StdHttpClient`: URI parse, redirects, `Retry-After` header parse, the 204 path, connection pool, and real concurrency. (Inferred)
- Effort: similar to option (a) in Zig, plus a selection point at the 13 construction sites. Fake code ships in the release binary unless a build option removes it. (Inferred)
- Fit: works in `zig build test` without sockets. A manual TUI session runs a separate fake build of bbr, so the binary under test is not the release binary. No base URL change is needed. (Inferred)

### How bbr is pointed at the fake (options a, c)

bbr needs a runtime base URL. A small change does it:

1. Make the base URL a `Client` field, with a default of the current constant. Replace the `base_url ++` compile-time concatenations with a runtime format. (Inferred from `src/bitbucket/client.zig:22`, `157-159`, `311`.)
2. Read it once, where the Credential is resolved (`auth.resolve`, used at `src/main.zig:151`, `166`, and `src/benchmark/file_acquisition.zig:71`), from one new environment variable, for example `BBR_BITBUCKET_API_URL`. Every `Client.init` site then gets it with the Credential. (Inferred)
3. Accept the override only for `http://127.0.0.1:<port>/...` or `http://[::1]:<port>/...`. Refuse any other value with a clear error. This keeps a real token from going to a third host, and it keeps the fake from being used over the real network. (Inferred)
4. Refuse the override when the Credential comes from a saved `auth.toml` Profile. Accept it only with the `BITBUCKET_*` variables, so a real stored token never goes to the fake. (Inferred)

The fake server accepts only one fixed fake Credential, for example user `fake-user`, token `fake-token`, Workspace `fake-workspace`, and answers 401 for any other `Authorization` header. (Inferred)

## Recommendation

Use option (a) in Python stdlib, with the base URL override and its loopback-only guard. Keep `FakeHttpClient` for unit tests. Use Prism later, if at all, as a request-shape contract check against the Atlassian spec, not as the fake.

Reasons:

- It is the only option that serves the real release binary for CLI tests, manual TUI sessions, and the file acquisition benchmark, with state and realistic paging. (Inferred)
- Python stdlib adds no dependency, and the CLI tests are already Python. (Verified that they are Python.)
- It needs no live run and no real data, so nothing private can enter the repo. (Inferred)

## First slice

The smallest useful step is read-only TUI startup against the fake. Do not build the mutations in this slice.

1. bbr: add `BBR_BITBUCKET_API_URL` with the loopback-only and env-Credential-only guards, read in `auth.resolve` and passed to `Client`. Add unit tests for the guard: refuse `https://example.test`, refuse a stored Profile, accept `http://127.0.0.1:1234/2.0`.
2. `tools/fake_bitbucket.py`: a `ThreadingHTTPServer` on port 0 that prints its port and holds one synthetic Workspace, one Repository, and one PullRequest with a small diff, two file versions, and three Comments: one inline, one reply, and one Outdated through `links.code.href`. Routes: `GET /2.0/user`, `GET /2.0/repositories/{ws}?pagelen=1`, `GET .../pullrequests` (state filter only, with `size` and a numbered `next` when `pagelen` is small), `GET .../pullrequests/{id}`, `GET .../pullrequests/{id}/diff`, `GET .../src/{commit}/{path}`, `GET .../pullrequests/{id}/comments` (paged), and `GET /2.0/users/{id}`. Return 404 with a Bitbucket error envelope for every other route, and 401 for a wrong Credential.
3. `tests/fake_bitbucket_cli_test.py`: start the fake, run `bbr api whoami --json`, `bbr api get-pull-request`, and a comment list against it, and check the output. Run `bbr auth status` and check that it passes.
4. A wrapper for agents and manual sessions, for example `tools/fake-bbr`: starts the fake, sets the fake `BITBUCKET_*` values, `BBR_BITBUCKET_API_URL`, temporary `XDG_DATA_HOME`, `XDG_STATE_HOME`, and `XDG_CONFIG_HOME`, and `https_proxy=http://127.0.0.1:<closed port>`. The proxy sends every `https` request to a closed port, so a missed code path that still uses the real host fails instead of reaching Bitbucket. Plain `http` loopback requests to the fake go direct, because `http_proxy` is not set. Then it runs `zig-out/bin/bbr "$@"`. (The proxy routing is verified in `src/http/std_client.zig:296-323`. That it stops every real request is inferred.)

Later slices: Comment and Task mutations with state, Reviewer Verdicts, Workspace PullRequest lists with `q`, members and Repositories with parallel pages, error and rate-limit injection, then a switch of `bench-file-acquisition remote` and the `check-*` steps to the fake by default.

## Checks that keep agents on the fake

- Deny rules: keep the `shell` and `read` deny rules in `opencode.jsonc`. The `*run-bbr*` rule and its `DENIED` entry exist now. Only the fake entry point is left. Add an allow rule for `tools/fake-bbr *` after the denies, because the last matching rule wins. Add `tools/fake-bbr demo` to `ALLOWED` in `tools/check_live_run_denial.py`, so its CI step proves the rule. One allowed entry point is easier to match than a glob over environment variables in the command string. (Inferred)
- In bbr: the loopback-only guard and the env-Credential-only guard from the first slice. They hold even when an agent finds a command form that the deny rules miss, as long as the agent has no real Credential in its environment. (Inferred)
- In the wrapper: the closed-port `https_proxy`, fake Credential values, and temporary XDG homes, so no saved Profile is visible. (Inferred)
- In the fake server: answer 401 to any Credential except the fake one, so a real token sent by mistake gets no data. (Inferred)
- In tests: a CLI test that runs the wrapper with a real-looking `https://api.bitbucket.org/2.0` override and expects bbr to refuse it. (Inferred)
- In CI: no change. CI runs `zig build test`, which runs each `*_cli_test.py`, so the fake tests run on each push. (Verified from `build.zig:461` and `.github/workflows/ci.yml:80`.)
- In fixtures: a check in `tools/` that fails when fake data uses a Workspace or Repository name other than the synthetic placeholders. (Inferred)

## Sources

Repository files (all read on the branch `m32-reviewbody-image-rendering-investigation`, 1 December 2026):

- `src/bitbucket/client.zig`, `src/bitbucket/credential.zig`, `src/bitbucket/url.zig`, `src/bitbucket/IMPLEMENTATION.md`, `src/bitbucket/GLOSSARY.md`
- `src/http/client.zig`, `src/http/fake_client.zig`, `src/http/std_client.zig`
- `src/main.zig`, `src/api/cli.zig`, `src/benchmark/file_acquisition.zig`, `src/git/client.zig`, `src/git/remote.zig`, `src/root.zig`
- `build.zig`, `.github/workflows/ci.yml`, `opencode.jsonc`, `tools/check_live_run_denial.py`, `docs/rules/build-and-checks.md`, `tests/cli_env.py`, `tests/api_auth_cli_test.py`, `tests/record_once_cli_test.py`
- `docs/adr/0003-swappable-seams-std-http-sqlite-treesitter.md`, `docs/rules/cli.md`

External:

- Atlassian, The Bitbucket Cloud REST API, intro: https://developer.atlassian.com/cloud/bitbucket/rest/intro/
- Atlassian OpenAPI 3 document: https://dac-static.atlassian.com/cloud/bitbucket/swagger.v3.json (downloaded and inspected)
- Atlassian bug BCLOUD-23556: https://jira.atlassian.com/browse/BCLOUD-23556
- Stoplight Prism README: https://github.com/stoplightio/prism
- WireMock stateful behaviour: https://wiremock.org/docs/stateful-behaviour/
- go-bitbucket issue 361 (Prism contract tests in CI): https://github.com/ktrysmt/go-bitbucket/issues/361
