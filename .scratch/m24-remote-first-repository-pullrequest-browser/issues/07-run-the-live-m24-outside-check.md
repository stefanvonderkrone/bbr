# 07: Run the live M24 outside check

Status: resolved
Blocked by: 06
Spec: [M24 spec](../SPEC.md)

## What to build

A human proves M24 on the real Workspace.
This check needs a Bitbucket Credential and real Repositories, so an agent cannot run it.

## Steps

Shape check:

1. Run `bbr check-browser` with no argument.
2. Run `bbr check-browser <repo-slug>` on a Repository with an approved PullRequest and a PullRequest with changes requested.
3. Compare the printed counts with the Bitbucket web UI.

Startup:

1. On a branch with one open PullRequest, run `bbr`. Make sure that its review Session opens.
2. On a branch with no open PullRequest, run `bbr`. Make sure that the Browser opens with the Repository expanded and focused.
3. In a directory outside Git, run `bbr`. Make sure that the plain Browser opens with no note.
4. Run `bbr detect` in each of the three places, and record each outcome line.
5. Press `q` during the Detecting Frame. Make sure that bbr exits.

Browser:

1. Delete `$XDG_STATE_HOME/bbr/browser-cache.json`.
   Measure the time from `bbr` outside Git to the first Browser frame with rows.
2. Quit and run `bbr` again. Measure the time to the first frame with cached rows.
3. Route bbr through an HTTPS proxy that logs requests.
   Expand every Repository one by one, and count the requests.
4. Make sure that no response is a `429`.
5. Open a PullRequest with Enter, press `b`, and make sure that the expansion, Selection, and scroll are the same.
6. Press `s` twice, and make sure that the cursor stays on the same row.

## Acceptance criteria

- [ ] `bbr check-browser` shows participant counts that match the web UI, or the gap is recorded.
- [ ] Each startup place opens the outcome that the spec requires.
- [ ] Each `bbr detect` line matches the TUI outcome.
- [ ] The cold and cached times to the first Browser frame are recorded.
- [ ] The request count for a full expansion is recorded, and no `429` occurs.
- [ ] The return with `b` and both Sort changes keep the Browser state.
- [ ] The results, the Workspace, and the bbr commit are recorded under `## Completion` in this ticket.

## Comments

### Agent handoff for the human

The agents finished tickets 01 to 06 on branch `m24-remote-first-repository-pullrequest-browser`.
The hermetic suite passes with 1440 tests.
No agent called the live Bitbucket API on purpose.
Ticket 06 notes one accidental run of plain `bbr` with piped output.
That run made no Summary Cache file.

Prepare the build:

```sh
cd /Volumes/Work/t3-code/m24-remote-first-repository-pullrequest-browser
zig build
export BBR=$PWD/zig-out/bin/bbr
git rev-parse --short HEAD
```

Record the commit from the last command under `## Completion`.
Use your normal Credential, for example a saved profile or `--profile <name>`.

Shape check:

```sh
$BBR check-browser
$BBR check-browser <repo-slug>
echo "exit: $?"
```

- Each command prints the Repository count, the PullRequest count, and the participant fields that it saw.
- A non-zero exit means that a required field is missing. Record the missing field.
- If the output says that the participant fields are unproven, no PullRequest had a participant. Use a Repository with reviewed PullRequests.
- Compare the approval and changes-requested counts with the Bitbucket web UI.
- Record the result in `src/bitbucket/IMPLEMENTATION.md`. It now marks the participant shape as unproven.

Startup, in three places:

```sh
cd <WorkingCopy on a branch with one open PullRequest> && $BBR detect && $BBR
cd <WorkingCopy on a branch with no open PullRequest> && $BBR detect && $BBR
cd /tmp && $BBR detect && $BBR
```

- `bbr detect` writes to stderr. Expect `resolved: open <repo> #<id>`, then `resolved: browser <repo> expanded`, then `resolved: browser`.
- The TUI must open the same outcome. The first place shows "Detecting PR for <branch>…" for a short time.
- Press `q` in the Detecting Frame. bbr must exit at once.

Browser timing:

```sh
rm -f "${XDG_STATE_HOME:-$HOME/.local/state}/bbr/browser-cache.json"
cd /tmp && time $BBR   # quit with q when the first rows show
cd /tmp && time $BBR   # cached rows must show before the network completes
ls -l "${XDG_STATE_HOME:-$HOME/.local/state}/bbr/browser-cache.json"
```

- `time` measures the full run. Quit with `q` as soon as rows show, and note the time to the first rows by eye or with a screen recording.
- The file mode must be `-rw-------`.
- The file must hold no token, no description, and no URL.

Request count:

```sh
HTTPS_PROXY=http://127.0.0.1:8080 $BBR   # for example with mitmproxy: mitmdump -p 8080
```

- bbr reads `HTTPS_PROXY` through `initDefaultProxies`. A proxy with TLS interception needs its CA in the system trust store.
- Expand every Repository one by one with `l` or Enter. Count the requests in the proxy log.
- No response may be a `429`. At most two PullRequest list requests may be in flight at one time.

Return and Sort:

- Press Enter on a PullRequest entry. Its review Session opens.
- Press `b`. The expansion, the Selection, and the scroll must be the same as before.
- Press `s` two times. The cursor must stay on the same entry after each press.

When all checks pass, add `## Completion` with the results, the Workspace, and the commit.
Then set this ticket and the SPEC to `Status: resolved`.

### Partial result on 2026-11-04

The operator ran the check at commit `151352c` on the Credential Workspace.
The Workspace has more than 300 Repositories.
The check stays open, because step B4 failed and the request count is postponed.

- Shape check: pass. `bbr check-browser <repo-slug>` exits 0. Its approval and changes-requested totals match the web UI.
- The open-PullRequest count matches the web UI filters Open and Draft together. The API state `OPEN` includes Drafts, and the Browser shows no Draft marker.
- Startup B1 to B3: pass. Each `bbr detect` line matches the TUI outcome.
- Startup B4: fail. `q` in the Detecting Frame sometimes waits with "shutting down…". [Ticket 10](10-quit-in-the-detecting-frame-waits-for-the-detect-request.md) records it.
- Browser timing: cached rows show at once. `time` gives about 3 s for each run, with the shutdown and the reaction time included.
- The Summary Cache file has mode `-rw-------` and holds no URL, no description, and no Credential.
- A fast `q` after the first rows left no Summary Cache file. [Ticket 11](11-a-fast-quit-drops-the-summary-cache-save.md) records it.
- Request count: postponed. It needs a logging proxy.
- Return with `b` and both Sort changes: pass.
- The operator asked for a Browser rework. M25 owns it in [M25 ticket 01](../../m25-browser-navigation-finding-recents-settings/issues/01-rework-the-browser-into-repository-and-pullrequest-views.md).

## Completion

The agent and the operator ran the check again on 2026-12-15 on the Credential Workspace.
The build was commit `c870b0e9`, and the startup steps ran again on commit `e8b1b6e3`.

- Shape check: pass. `bbr check-browser` exits 0. It saw 534 Repositories and the participant fields with approvals and changes requested. The 2026-11-04 run already matched the totals with the web UI.
- Startup B1 and B2: the first try failed with `remote: <NotBitbucket>`, because the WorkingCopy remote uses the host `ssh.bitbucket.org`. Commit `e8b1b6e3` accepts that host. After the fix, both places open the outcome that the spec requires.
- Startup B3: pass. `bbr detect` outside Git prints `resolved: browser`, and the plain Browser opens.
- Startup B4: `q` in the Detecting Frame shows "shutting down…" and exits after a short delay. [Ticket 10](10-quit-in-the-detecting-frame-waits-for-the-detect-request.md) records it as a follow-up.
- Browser timing: the first rows show after about 2.05 s with no Summary Cache, and after about 0.13 s with the Summary Cache.
- Summary Cache: mode `-rw-------`, no URL, no description, and no Credential. Three runs with `q` at once after the first rows each saved the file, so [ticket 11](11-a-fast-quit-drops-the-summary-cache-save.md) did not reproduce.
- Request count: the operator skipped it again. No `429` showed in any run.
- Return with `b` and both Sort changes: pass.
- New finding: at 80 columns, many PullRequest rows show only the id. [M25 ticket 02](../../m25-browser-navigation-finding-recents-settings/issues/02-keep-the-pullrequest-row-readable-at-80-columns.md) records it.
