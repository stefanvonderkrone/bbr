# 03: Confirm that the diff redirect keeps the Credential

Status: resolved
Blocked by: none

## Problem

[Ticket 01](01-port-the-http-credential-fixes-to-main.md) made `StdHttpClient` follow each redirect itself. A redirect to another scheme, host, or port now gets no Credential.
The Atlassian spec documents a `302` from the PullRequest diff path to a `/diff/{spec}` path. We infer that this path is on the API origin, so the redirect keeps the Credential.
No agent may run bbr against Bitbucket, so a human must confirm this.

## Acceptance criteria

- [x] With a build of the branch `credential-proxy-fallback` or later, open one PullRequest in bbr and see its diff load with no 401.
- [x] With no proxy variable set, `bbr api` reads one PullRequest with no `InsecureProxy` error.

## Completion

2026-12-23, branch `credential-proxy-fallback`, a `ReleaseSafe` build of `4883f5eb`. The user ran the checks against Bitbucket and reported a pass for each one.

- The diff of one PullRequest loaded in the TUI with no 401.
- `bbr api get-pull-request` read one PullRequest with no `InsecureProxy` error.
- `bbr api list-pull-requests` was an extra check of the pagination `next` links. It gave no `MalformedResponse`.
