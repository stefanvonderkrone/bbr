# 03: Confirm that the diff redirect keeps the Credential

Status: ready-for-human
Blocked by: none

## Problem

[Ticket 01](01-port-the-http-credential-fixes-to-main.md) made `StdHttpClient` follow each redirect itself. A redirect to another scheme, host, or port now gets no Credential.
The Atlassian spec documents a `302` from the PullRequest diff path to a `/diff/{spec}` path. We infer that this path is on the API origin, so the redirect keeps the Credential.
No agent may run bbr against Bitbucket, so a human must confirm this.

## Acceptance criteria

- [ ] With a build of the branch `credential-proxy-fallback` or later, open one PullRequest in bbr and see its diff load with no 401.
- [ ] With no proxy variable set, `bbr api` reads one PullRequest with no `InsecureProxy` error.
