# bbr — Bitbucket Reviewer

A Zig terminal UI for reviewing **Bitbucket Cloud** pull requests: browse the diff with proper
coloring and syntax highlighting, read comment threads, and compose comments, replies, and
suggestions that stay **pending locally** until you submit them as a batch.

> Status: **M19 (operational hardening and product gates) complete** — `bbr` reviews Bitbucket PullRequests or
> committed local Git refs through the same diff, authoring, highlighting, and rendering pipeline.
> Local drafts persist in SQLite, share across linked worktrees/clones with the same repository
> identity, and remain local-only. The implementation is exercised hermetically by `zig build test`.

## Documentation map

| Document | What it is |
|---|---|
| [`docs/design.html`](docs/design.html) | The design document — architecture, seams, diff/rendering, pending review, concurrency, memory, milestones. **Start here.** |
| [`docs/adr/`](docs/adr/) | Architecture Decision Records for the hard-to-reverse choices. |
| [`FEATURES.md`](FEATURES.md) | Feature set by area, tagged with delivering milestone. |
| [`TODO.md`](TODO.md) | Near-term actionable work, per milestone. |

## Key decisions at a glance

- **Target:** Bitbucket Cloud (`api.bitbucket.org/2.0`), workspace `check24`; HTTP Basic with an
  Atlassian API token saved via `bbr auth login` (environment override available).
- **Stack:** Zig 0.16.0, libvaxis (TUI), zf (fuzzy find), SQLite/libSQL (pending reviews),
  tree-sitter (highlighting, post-MVP).
- **Pending review is client-side** — Bitbucket Cloud has no native draft concept
  ([ADR-0002](docs/adr/0002-client-side-pending-review-batch.md)).
- **Bitbucket's diff is the authoritative line model** so comment anchors are correct by
  construction ([ADR-0001](docs/adr/0001-bitbucket-diff-is-authoritative-line-model.md)).
- **External deps sit behind swappable seams** (`HttpClient`, `GitClient`, `PendingReviewStore`,
  `Highlighter`) — which is also what makes the domain testable
  ([ADR-0003](docs/adr/0003-swappable-seams-std-http-sqlite-treesitter.md)).
- **Two review modes over one pipeline** — remote (Bitbucket PR) and local (branch vs base ref,
  offline, comments in SQLite), unified by a `DiffSource`
  ([ADR-0004](docs/adr/0004-local-offline-review-via-diffsource-and-git-shell-out.md)).
- **Comments have an anchor lifecycle** — current / moved / outdated; outdated comments are
  always retained and resolved Threads can be revealed as a whole
  ([ADR-0005](docs/adr/0005-comment-anchor-lifecycle.md)).

## Milestones

Small vertical slices (sizes are relative effort, not dates):

`M0` walking skeleton → `M1` diff model & parser (pure, tested) → `M2` unified viewer →
`M3` comments (read) → `M4` PR discovery & switching → `M5` diff polish →
`M6` pending review: authoring → `M7` responsiveness (non-blocking loads) →
`M8` file view scope (single-file) → `M9` true whole-file view →
`M10` pending review submission → `M10b` multi-line anchors/reconciliation →
`M11` keymap & motions → `M12` themes & config →
`M13` syntax highlighting → `M14` local / offline review →
`M15` presentation/navigation polish → `M16` review-item mutation/submission hardening →
`M17` diff/blob/highlighting completeness → `M18` local-review expansion →
`M19` operational hardening/product gates → `M20` side-aware version inspection →
`M21` buffer & review search → `M22` durable File read state →
`M23` comment thread presentation fixes → `M24` remote-first Browser →
`M25` Browser navigation/settings → `M26` Credential login/logout.

**MVP line:** M0–M3 (usable read-only), M4 (ergonomic), M6+M10 (write-capable — the headline).
Full breakdown with dependencies in `docs/design.html` §14 and `TODO.md`.

## Building (once code lands)

```sh
zig build                        # build the bbr executable
zig build run -- --version       # print the reproducible source identity
zig build test                   # unit tests — hermetic, no network/disk (seams are faked)
zig build test --seed 0          # local loop: unchanged unit tests come from the cache
zig build check -- <repo> <id>   # live smoke check against real Bitbucket (needs creds)
BBR_ALLOW_PTY_SMOKE=1 zig build check-external-edit
BBR_ALLOW_LIVE_ACQUISITION_GATE=1 zig build check-acquisition -- <repo> <id>...
BBR_ALLOW_LIVE_MUTATION=1 zig build check-mutation -- <repo> <id>
BBR_ALLOW_LIVE_MUTATION=1 zig build check-verdict -- <repo> <id>
zig build run -- local [base-ref] [source-ref]  # committed local review (no creds)
```

`zig build` passes a new random `--seed` to each unit test run, so a plain `zig build test` runs
every unit test again. With a fixed seed, a unit test binary that did not change comes from the
cache. No bbr test reads the seed. CI keeps the random seed. The Python and shell checks come from
the cache until a file in the source tree changes, so a passing check prints nothing on a later run.

`zig build test` is hermetic and CI-safe. The four required native CI jobs receive no Bitbucket
Credential. The `check*` commands are explicit local opt-ins and are never part of `test`.
The remote checks use a stored Profile, `--profile <name>`, `BBR_PROFILE`, or the Credential
environment variables. The `BBR_ALLOW_*` variable of a command is its gate. Without it, the command
refuses to run before it reads a Credential, and exits with status 1. The `check*`, `raw-comment`,
`raw-comments`, and `detect` commands and `bbr <repo> <id>` validate their arguments before they
read a Credential. A bad or missing argument prints the usage text and exits with status 1, also
when no Credential exists. A command with a fixed argument count treats an extra argument as bad
usage. A missing or unreadable Credential then prints the cause and exits with status 1.
`check-blobs` also exits with status 1 without a Credential, and it validates every fixture group
before its first request. Run a destructive check
only on a disposable PullRequest. `check-verdict` refuses a PullRequest that the Authenticated
Account opened. Before running `check-verdict`, record the initial Reviewer Verdict.
The check changes the verdict and tries to restore the initial verdict, also after a failure.
Cleanup is best effort. It can fail, for example, if the SourceCommit moves.
After a failed check, inspect the current Reviewer Verdict.
If cleanup fails, restore the recorded verdict by hand.

Remote-review credentials are managed with `bbr auth login` / `bbr auth status` /
`bbr auth logout` and stored in `$XDG_DATA_HOME/bbr/auth.toml` (fallback
`$HOME/.local/share/bbr/auth.toml` when `XDG_DATA_HOME` is unset, empty, or relative). The `bbr` directory is created and repaired to mode
`0700` (parents untouched); `auth.toml` is replaced atomically with mode `0600`.
`bbr auth login [profile]` prompts for each missing field in Email, Token, Workspace order
(`--email` / `--workspace` skip their prompts; the token prompt hides input and restores echo
on every exit), verifies the credential live against Bitbucket (`GET /user` plus a workspace
probe), then saves the profile and selects it as active. `--stdin` reads only the token as one
silent line and requires `--email` and `--workspace`; piped input without `--stdin` is refused
before the first prompt. Unknown arguments are rejected: the token never rides as a CLI argument.
`bbr auth status [profile]` always validates live and reports the profile, configured email,
workspace, per-field file-versus-environment source, proven account UUID, and separate account
and workspace results without ever printing the token. `bbr auth logout [profile]` removes the
selected Profile and keeps the rest; `--all` deletes only `auth.toml`. Logout is idempotent,
does not revoke the Atlassian API token, and cannot remove environment overrides.
Named profiles hold one credential set each (`[profiles.<name>]`); selection is positional arg,
then `--profile <name>`, then `BBR_PROFILE`, then the Active Profile in `active_profile`, then
`default`. `BITBUCKET_USERNAME`, `BITBUCKET_TOKEN`, `BITBUCKET_WORKSPACE` override the selected
profile per field (empty counts as missing; a complete set resolves without the file). `bbr local`
does not read or require them. Its SourceRef defaults to the current branch; its BaseRef defaults
to the tracking remote's locally recorded default branch and must be supplied when Git has no
such default.

Create the token at your Atlassian account (Security → API tokens) with an expiry date and the
minimum scopes for your work: `read:account` (prove the account), `read:repository:bitbucket`
(repositories, diffs, blobs), `read:pullrequest:bitbucket` (read, comment, tasks),
`write:pullrequest:bitbucket` (approve, decline, mutate), `read:workspace:bitbucket` (workspace
and member search). Rotate by creating a replacement token and running `bbr auth login` again;
tokens cannot be viewed after creation, so replace rather than recover. See
[API tokens](https://support.atlassian.com/bitbucket-cloud/docs/api-tokens/) and
[API token permissions](https://support.atlassian.com/bitbucket-cloud/docs/api-token-permissions/).

### Bitbucket API commands

`bbr api` uses the same saved Profiles and per-field environment overrides as remote review.
`--workspace` overrides both `BITBUCKET_WORKSPACE` and the selected Profile's Workspace.
The API commands do not load the TUI configuration.
Help does not need credentials.

```sh
bbr api --help
bbr api whoami --profile work --json
bbr --profile work api list-pull-requests --workspace check24 --repository sample
```

Find a Workspace Member's UUID before assigning a reviewer:

```sh
bbr api list-workspace-members --json
bbr api search-workspace-members --name 'Ada Lovelace' --json
bbr api search-workspace-members --name 'Lovelce Ada' --limit 5 --json
bbr api search-workspace-members --name 'Ada Lovelace' --concurrency 4 --json
bbr api search-workspace-members --name 'Ada Lovelace' --name='Grace Hopper' --limit 5 --json
```

Member search reads every page in the selected Workspace before it ranks the results.
Repeat `--name` to search several names from one member list acquisition.
It defaults to 100 members per page and eight concurrent page requests.
`--concurrency N` accepts a positive integer and caps active requests at the logical CPU count.
The search starts the next page when a request finishes.
Without a total page count, the search can send extra requests beyond the last page.
The extra request count is at most the effective concurrency minus one.
An empty successful page without a next link marks the end. A failed request fails the complete search.
HTTP 429 fails with `RateLimited` without automatic retries.
It supports reversed name parts, omitted middle names, common German spelling forms, and small typos.
Results rank as `exact`, `spelling`, `partial`, and `fuzzy`.
Each match contains only the member's `uuid`, `display_name`, and `nickname`.
JSON returns an array of groups, even for one name.
Each group contains `name` and `matches`.
Groups preserve input order and duplicate name values.
Search's `--limit` caps returned matches per name, while list's `--limit` caps fetched members.
Human output starts each group with `name: TEXT`.
Each member line contains the UUID, display name, and nickname. The group ends with the number shown.
A name with no matches returns an empty group with exit status zero.
All names must pass validation before any member request. A failed search produces no partial groups.
Both commands require the `read:workspace:bitbucket` API token scope.
Workspace membership does not prove Repository access.

The `bbr` skill uses a single result directly when the name or nickname has only minor differences.
It asks you to select a member for multiple results or to confirm a single result with larger differences.
Use the selected UUID in `--reviewer UUID` or `--uuid UUID`.

#### Install the bbr skill

The `skills` CLI installs the skill from the `main` branch on GitHub. It needs Node.js.

```sh
# Install for every project
npx skills add stefanvonderkrone/bbr --skill bbr -g
# Install for the project in the current directory
npx skills add stefanvonderkrone/bbr --skill bbr
# Update a global install. Use -p in place of -g for a project install.
npx skills update bbr -g
```

Consider restarting your agent.

#### Branches and PullRequests

Create a Branch and a Draft PullRequest, then mark the PullRequest ready:

```sh
bbr api create-branch --repository sample --name feature/example --target main
bbr api list-branches --repository sample --sort name --limit 10
bbr api get-branch --repository sample --name feature/example
bbr api create-pull-request --repository sample --title 'Example change' --source-branch feature/example --draft true
bbr api update-pull-request --repository sample --pull-request-id 42 --draft false
```

PullRequest creation requires a title and a source branch. It defaults to ready and uses the Repository's main branch as the destination. Use `--destination-branch` to select another destination. For a fork source, add `--source-repository WORKSPACE/SLUG`.

Create and update support descriptions, reviewers, draft state, and source-branch closure. `--description-file PATH` reads up to 1 MiB. Repeated `--reviewer UUID` options replace the reviewer list. `--clear-reviewers` sends an empty list. Omitted fields stay unchanged on update, including reviewers. An empty description clears the description.

The Bitbucket web UI adds the Default Reviewers of the Repository to a new PullRequest, but the API adds none. `--default-reviewers` on create or update sends the Default Reviewers and the `--reviewer` values, without the PullRequest Author. `--effective` uses the Effective Default Reviewers, which also include the Default Reviewers of the Project. On update, `--default-reviewers` replaces the reviewer list. `list-default-reviewers` shows the Default Reviewers:

```sh
bbr api list-default-reviewers --repository sample --effective
bbr api create-pull-request --repository sample --title 'Example change' --source-branch feature/example --default-reviewers --effective
```

Approve or decline a PullRequest, or find PullRequests for a commit:

```sh
bbr api set-verdict --repository sample --pull-request-id 42 --verdict approved --expected-source-commit abc123
bbr api decline-pull-request --repository sample --pull-request-id 42
bbr api list-commit-pull-requests --repository sample --commit abc123 --json
```

Approval sets the Authenticated Account's Reviewer Verdict. Decline closes the PullRequest without merging. Commit lookup includes closed PullRequests and follows pages by default. Use `--page`, `--pagelen`, `--no-follow`, and `--limit` to control the results.

Commit lookup needs Bitbucket's Pull Request Commit Links app. Bitbucket installs it when someone selects `Go to pull request` on a commit's details page. Pending indexing produces an error and a hint instead of an empty result.

### Shell completions

`bbr completion` prints a completion script for `bbr` commands, `bbr api` verbs,
and per-verb flags. `--profile` values complete from saved Profiles. No
credentials are needed to print a script.

```sh
eval "$(bbr completion bash)"                                   # try it once
bbr completion bash > ~/.local/share/bash-completion/completions/bbr
bbr completion zsh > "${fpath[1]}/_bbr"                        # then `compinit`
bbr completion fish > ~/.config/fish/completions/bbr.fish
```

## Start a review

```sh
bbr                          # open the current branch's PullRequest, else the Browser
bbr <repo-slug>              # detect the current branch's PullRequest in <repo-slug>, else the Browser
bbr <repo-slug> <pr-id>      # open one PullRequest
bbr <pr-url>                 # open a pasted Bitbucket PullRequest URL
bbr detect [<repo-slug>]     # print the Startup Detection outcome, with no TUI
bbr check-browser [<repo-slug>]  # live check of the Browser list fields
```

Plain `bbr` starts the TUI at once and runs Startup Detection.
When the current branch is known, the TUI shows "Detecting PR for <branch>…".
In this frame, only `q` is available, and it quits.
Startup Detection lists the open PullRequests whose source Branch is the current branch.
These are the AdjacentPullRequests of the branch.

- Exactly one AdjacentPullRequest opens its review Session.
- Two or more AdjacentPullRequests open the Browser with the Repository expanded and the highest PullRequestId focused.
- No AdjacentPullRequest, or a detached HEAD, opens the Browser with the Repository expanded and focused.
- No Git repository, no Bitbucket Remote, a Remote in another Workspace, or a failed request opens the plain Browser with no note.

`bbr <repo-slug>` runs the same Startup Detection, but the Repository comes from the argument.
When it finds no single AdjacentPullRequest, the Browser opens with that Repository expanded.
The URL path and the `<repo-slug> <pr-id>` path open their PullRequest directly.

`bbr detect` prints the `branch:` and `remote:` lines and one `resolved:` line to stderr.
The `resolved:` line is `open <repo> #<id>`, `browser <repo> expanded, focus #<id>`, `browser <repo> expanded`, or `browser`.
A failed PullRequest list request also prints a `reason:` line.
`bbr detect` exits `0` for every outcome and never reads or writes the Summary Cache.

`bbr check-browser` lists the Repository Summaries and the PullRequest Summaries of one Repository from the live Workspace.
It prints the counts and the participant fields that it saw.
It exits `1` when a required field is missing.
It only reads, so it needs no opt-in variable.

### The Browser

The Browser is a tree of the Repositories of the Workspace.
Under each expanded Repository, it lists the open PullRequests of that Repository.
A Repository row shows its name, its slug, its update date, and its open-PullRequest count.
The count is `?` until bbr loads the PullRequests of that Repository.
A PullRequest row shows `#<id>`, the title, the author, the update date, `<source> → <destination>`, the approval count, and the changes-requested count.
bbr loads the PullRequests of a Repository only when you expand it.
At most two PullRequest list requests run at one time.

| Key | Action |
|---|---|
| `b` in a review Session | Open the Browser. The first time, it expands the Session's Repository and focuses its PullRequest. |
| `b` or Escape in the Browser | Go back to the review Session. The Browser keeps its state. |
| Enter | Expand or collapse a Repository, or open the review Session of a PullRequest. |
| `l` or Right Arrow | Expand a Repository. |
| `h` or Left Arrow | Collapse a Repository, or move from a PullRequest to its Repository. |
| `j`, `k`, `gg`, `G`, `ctrl-d`, `ctrl-u` | Move the cursor. |
| `s` | Sort by update time, newest first, or by name. The cursor stays on its row. |
| `R` | Reload the Repository list and the PullRequests of every expanded Repository. |
| `q` | Quit. |

A click selects a row, and a click on the selected row opens it.
Each Action name in `[keymap]` can rebind or unbind its key: `open_browser`, `close_browser`, `open_browser_entry`, and `cycle_browser_sort`.

The Browser shows the Summary Cache at once and refreshes it in the background.
The Summary Cache is `$XDG_STATE_HOME/bbr/browser-cache.json`, with mode `0600`.
It holds the Repository Summaries and PullRequest Summaries of one Workspace.
It holds no Credential, no PullRequest description, and no Comment.
bbr writes it only after the first successful Repository list of a process.
After that, bbr writes it after each successful Repository list and PullRequest list.
bbr ignores a broken file or a file for another Workspace, and the next write replaces it.

## Configuration

The TUI reads `$XDG_CONFIG_HOME/bbr/config.toml`, falling back to
`$HOME/.config/bbr/config.toml` when `XDG_CONFIG_HOME` is unset, empty, or relative. A missing file uses defaults; an existing invalid file reports
all detected diagnostics and stops before entering the alternate screen.

Pending reviews persist in `$XDG_STATE_HOME/bbr/pending.db`, and submission locks live in
`$XDG_STATE_HOME/bbr/submission-locks`. The Browser Summary Cache is
`$XDG_STATE_HOME/bbr/browser-cache.json`. When `XDG_STATE_HOME` is unset, empty, or relative, the
state directory is `$HOME/.local/state/bbr`. If you change `XDG_STATE_HOME`, move the existing
`pending.db` to the new directory, because bbr does not look for it in the old one.
File Read Receipts also persist in `pending.db`. They stay on your machine and never go to Bitbucket.

```toml
theme = "system"

[keymap]
page_down = ["ctrl-f", "page-down"]
quit = []
review_comment = ["C", "space r c"]
select_old_version = ["h", "left"]
select_new_version = ["l", "right"]

[highlight]
max_file_bytes = 2097152

[comments]
collapsed_rows = 9

[files.cache]
enabled = true
max_bytes = 268435456

[input.mouse]
enabled = true
vertical_scroll_rows = 3

[external_edit]
max_bytes = 1048576

[images]
allow_external = false

[logging]
enabled = false
```

Diagnostic logging is off by default. Set `[logging] enabled = true` to enable it at startup.
Open the Command Palette with `ctrl-p` and choose `Toggle diagnostic logging` to change the current process.
The Command Palette does not change `config.toml`.

Logs use private files under `$XDG_STATE_HOME/bbr/diagnostics`, with the usual `$HOME/.local/state` fallback.
Each process owns separate files. Disabling logging stops writes but keeps existing files.
Logs have no automatic size limit or cleanup. Remove old diagnostic files when you no longer need them.
Records contain error names, source locations, native codes, and available numeric correlation IDs.
They exclude Credentials, request and response bodies, authored content, Repository names, Ref names, and user paths.
[`src/diagnostic.zig`](src/diagnostic.zig) defines the records.
[`src/diagnostics.zig`](src/diagnostics.zig) writes them.

`system` is the default Theme and uses the terminal foreground, background, and ANSI palette.
Fixed Themes are `dark`, `light`, all four `catppuccin-*` flavors, `gruvbox-light`,
`gruvbox-dark`, `solarized-light`, and `solarized-dark`.

DiffPane source Lines always wrap so every source location remains reachable.

In the DiffPane, `h` or Left Arrow selects the old File version.
`l` or Right Arrow selects the new File version.
Cursor and visual-selection highlights show only source Lines from Selected Version.
Copying a wrapped Line includes its complete source text once.
Changing Selected Version clears visual selection.

`j`, `k`, and vertical arrows skip source rows without a Line for Selected Version.
Real blank Lines remain navigation stops.
File headers, Hunk headers, Folds, and Comments also remain stops.
These keys skip an entire deleted File when new is selected.
They skip an entire added File when old is selected.
Opening a File directly selects old for a deleted File and new for an added File.
The absent version cannot be selected in these Files.
The Sidebar keeps `h` and `l` for collapse and expand.

Keymap entries map each Action name to one or more one-to-eight-chord sequences.
An empty list unbinds that Action. Contextual Actions may deliberately share a chord—Enter, for
example, confirms a Picker, focuses a File, toggles a Directory, or toggles the disclosure under
the DiffPane cursor. Bindings that can be available together are rejected as ambiguous. Modifiers are
`shift`, `alt`, `ctrl`, `super`, `hyper`, and `meta`; `option`, `control`, `cmd`, and `command`
are accepted aliases. Count digits remain reserved at
the start of a sequence, and no complete binding may be a Leader for a longer binding.
Unknown or duplicate settings, invalid values, renamed keys, and ambiguous contextual bindings are
rejected with the source line. Configuration names are exact; superseded Action and setting names
are not retained as compatibility aliases.

The default workflow keys are `F` for the Session-local File finder, `p` for the PullRequest
Picker, `b` for the Browser, `i`/`I`/`C` for inline/File-level/Review-level Comments, `gC` for recovery linking,
`g a`/`g c`/`g n` for Approved/Changes Requested/No Verdict, `ctrl-y`/`ctrl-e` for one-row
scrolling, and `y` for OSC 52 source-text yank.
In the DiffPane, `/` opens Buffer Search, and `n` and `N` move between accepted Search Occurrences.
The `g /` chord runs `clear_buffer_search` and removes the accepted query, its highlights, and its hit Scroll Marks.
The Command Palette also lists "Clear Buffer Search".
After a clear, `n` and `N` do nothing until the next accepted query.
The File finder focuses a changed File in the current Session. The PullRequest Picker opens all
open PullRequests, accepts input while loading, shows a small spinner, and replaces the Session
only after Enter confirms a result; Escape dismisses either Overlay. Unavailable Actions remain
visible but subdued in help and explain why they cannot run—for example, remote-only Actions in a
local review or source-only Actions away from a source row.

The File Tree shows each unread File in bold and each read File at regular weight.
A Directory row is bold while any File below it is unread, also when the Directory is collapsed.
To mark the focused File read, press `m` on a File row in the Sidebar or in the DiffPane.
Press `m` on a read File to make it unread again. The Action name for `[keymap]` is `toggle_file_read`.
A File stays read across `R`, a PullRequest switch, and a restart while its File Review Fingerprint stays the same.
Receipts belong to one PullRequest, or to one BaseRef and SourceRef pair in local review.
So another Branch at the same commit starts with every File unread.
The fingerprint covers the old and new paths, the change kind, and the Hunk Lines.
So a rename makes the File unread, also when its Lines stay the same.
A change in Hunk line numbers alone keeps the File read. A changed File becomes bold again.
A binary File stays read only while its blob ids stay the same.
A binary File without blob ids in its diff header always stays unread.
If bbr cannot save a change, the File keeps its weight and the status shows a message.
If bbr cannot load the read state, every File shows unread and the status shows a warning.

Inside any Composer, `Ctrl-E` hands the exact current body to the first non-empty `GIT_EDITOR`,
`VISUAL`, or `EDITOR`. External Edit returns to the same open Composer without saving or publishing.
`[external_edit].max_bytes` is the local limit for the file returned by that program; it defaults
to 1 MiB and must be greater than zero.

`[images].allow_external` lets bbr load a ReviewBody image from a host other than Bitbucket.
It is off by default, because each load shows your IP address to that host.
Such an image can also be a tracking pixel that tells its owner when you read the Comment.
bbr never sends your Credential to such a host.
This version of bbr shows no images yet, so the setting has no effect yet.

Enter also opens and closes the disclosure at the cursor: resolved Threads, context Folds,
Outdated sections, and over-limit ReviewCards retain independent disclosure state within the
current Session. Comments and Drafts show nine rendered body rows when collapsed by default,
followed by a `[...] (enter to expand)` row. Enter on that row expands the card. A card
collapses only when it would hide at least two rows.
Set `[comments].collapsed_rows = 0` to disable automatic ReviewCard collapse. Root Comments can
target the Review (`C`), the focused File (`I`), or an inline source location (`i`); Replies keep
their root Comment's scope.

The Main Pane, the Pane right of the Sidebar, shows the DiffPane or the Comment Overview.
`g o` (`show_comment_overview`) shows the Comment Overview, and `g d` (`show_diff_pane`) shows
the DiffPane. Each key also moves focus to the Main Pane, and it does nothing when its view
already shows. The DiffPane shows at start and after each Session replacement.

The Comment Overview lists every Comment, Reply, and Draft that the DiffPane shows as a ReviewCard.
It also lists resolved, outdated, moved, unavailable, deleted, and collapsed items, and it never
changes a disclosure. Each row shows the author, the scope of its Thread root, and a one-line
excerpt. A Reply sits one indent step under its parent. The Title shows the matching entries and
the total entries, as in `Comment Overview 12/40`. The Comment Overview has these default keys:

| Key | Action name | Effect |
| --- | --- | --- |
| Enter | `open_overview_entry` | Show the DiffPane with the cursor on the ReviewCard header of the selected entry. |
| `/` | `edit_overview_query` | Edit the fuzzy query over the author, the body, and the path. Enter keeps the query. Escape restores it. |
| `u` | `toggle_overview_unresolved` | Keep only the items of unresolved Threads. A Thread with a Draft root is unresolved. |
| `d` | `toggle_overview_drafts` | Keep only Drafts. |
| `a` | `toggle_overview_mine` | Keep only your items. Every Draft is yours. A Comment is yours when its author is the Authenticated Account. |
| `o` | `toggle_overview_order` | Switch between Review order and newest first. A Draft is newer than every Comment. |

The filters combine with AND. A matching Reply keeps its ancestors visible as dim context entries,
and the Title count does not include them. The Motions, Tab, `F`, `g f`, and the mouse also work in
the Comment Overview. A click selects an entry, and a click on the selected entry opens it.

While the Comment Overview shows, the File Tree starts with an "All Files" root entry. The File Tree
entry under the cursor is the File Tree Filter. A File or a Directory keeps only the items under its
path, and the root entry clears the filter. Enter on a File moves focus to the Comment Overview and
does not jump. A File Finder choice shows the DiffPane and then jumps to the File.

`g o` after Enter or `g d` shows the same query, filters, order, selection, and scroll. `g d` shows
the DiffPane with its cursor and scroll unchanged. A Session replacement resets the Comment Overview.
A Review Search result for a Review-level Comment or Draft opens in the Comment Overview and selects
that item. If a filter hides the item, bbr clears only the filters that hide it and reports this in
the status. Other Review Search results open in the DiffPane.

Mouse navigation is enabled by default as an optional keyboard-equivalent convenience. Left-click
focuses Panes, activates File Tree entries and disclosures, or selects a Picker row; Picker clicks
never confirm. The vertical wheel scrolls three rows by default. Set `[input.mouse].enabled = false`
to restore ordinary terminal mouse handling, or configure `vertical_scroll_rows` to another positive
count. Terminals commonly use Shift or Option as a terminal-dependent bypass for native selection
while mouse reporting is enabled.

The File Tree, the DiffPane, the Comment Overview entries, the Review Search Results list, and the
help show a scroll bar when their rows do not fit. A left press in a scroll bar track off the thumb jumps to that position. A press in the
track also starts a Scroll Drag. While you hold the button, the thumb follows the pointer row, also
outside the track. A drag past a track end stops at the first or the last row. The release, any
other mouse event, and any key end the Scroll Drag. The wheel over a track does nothing. Use the
wheel over the Pane or list content. A press or a drag in the Comment Overview scroll bar moves only
the entries and keeps the selected entry.

The DiffPane shows Scroll Marks in a mark column directly left of its scroll bar. A Scroll Mark
shows where an item sits in the Buffer: `◆` a Buffer Search hit, `✎` a Draft, `●` an unresolved
Thread, `✓` a resolved Thread in a dim style, and `━` a File header. A column cell shows only its
highest priority Scroll Mark, in that order. The scroll bar keeps only the border and the thumb. So
you see the thumb and the mark of the same row side by side. A press on a Scroll Mark acts as a
press on the track cell beside it. The mark of a closed Outdated section is the exception. The wheel over the mark column scrolls the DiffPane.
A closed Outdated section gives one mark on its disclosure row.
The mark uses the highest hidden kind, Draft, then unresolved Thread, then resolved Thread.
Draft Replies count as Drafts.
A press on that mark scrolls to the disclosure row, also on the thumb, and keeps the section
closed.

Syntax highlighting is loaded lazily for every File with a row in the DiffPane, and for one more
File above and one more File below them. The File under the cursor loads first. `max_file_bytes`
limits each old/new file side independently; the 2 MiB default avoids expensive parsing of
generated or minified files. Set it to `0` for no limit. Files above the limit remain readable as
plain text.

### BuiltInGrammars

`bbr` highlights these Grammars with no installation.
The build compiles the parser of each BuiltInGrammar from the pinned sources in
[`vendors/tree-sitter/`](vendors/tree-sitter/README.md).
The section [GrammarLibraries](#grammarlibraries) says how the parsers reach the executable.

A GrammarMatch rule selects the BuiltInGrammar for a File.
`bbr` checks every exact filename first, then every extension, then every shebang interpreter.
The first match wins.
An exact filename compares with the basename of the path.
Filenames and extensions are case-sensitive.
The shebang interpreter is the basename of the first word after `#!`.
For `/usr/bin/env`, it is the first argument that does not start with `-`.
Trailing digits and dots are dropped, so `#!/usr/bin/env python3.12` selects Python.

| BuiltInGrammar | Exact filenames | Extensions | Shebang interpreters |
| --- | --- | --- | --- |
| TSX | none | `.tsx` | none |
| TypeScript | none | `.ts`, `.mts`, `.cts` | none |
| JavaScript | none | `.js`, `.jsx`, `.mjs`, `.cjs` | none |
| CSS | none | `.css` | none |
| Go | none | `.go` | none |
| Bash | `.bashrc`, `Bashfile` | `.sh`, `.bash` | `bash`, `sh` |
| JSON | none | `.json` | none |
| YAML | none | `.yaml`, `.yml` | none |
| Zig | none | `.zig`, `.zon` | none |
| C | none | `.c` | none |
| C++ | none | `.cpp`, `.cc`, `.cxx`, `.hpp`, `.hh`, `.hxx`, `.h` | none |
| Rust | none | `.rs` | none |
| Odin | none | `.odin` | none |
| Java | none | `.java` | none |
| Kotlin | none | `.kt`, `.kts` | none |
| Groovy | `Jenkinsfile` | `.groovy`, `.gradle` | none |
| C# | none | `.cs` | none |
| Python | none | `.py`, `.pyi` | `python` |
| Ruby | `Gemfile`, `Rakefile` | `.rb`, `.gemspec` | `ruby` |
| Swift | none | `.swift` | none |
| SQL | none | `.sql` | none |
| TOML | none | `.toml` | none |
| Dockerfile | `Dockerfile`, `Containerfile` | `.dockerfile` | none |
| Make | `Makefile`, `makefile`, `GNUmakefile` | `.mk` | none |
| HTML | none | `.html`, `.htm` | none |
| XML | none | `.xml`, `.svg` | none |
| Markdown inline | none | none | none |
| Markdown | none | `.md`, `.markdown` | none |
| PHP | none | `.php` | none |

Markdown inline has no GrammarMatch rule.
Only an Injection selects it.

An Injection gives a region of a File to another BuiltInGrammar:

- Markdown gives inline content to Markdown inline, and fenced code to the Grammar of its info string.
- Markdown inline gives inline HTML to HTML.
- HTML gives `<script>` to JavaScript and `<style>` to CSS. The last part of a `<script type>` value selects another Grammar, so `application/json` goes to JSON. A `<script type="importmap">` also goes to JSON.
- PHP gives the text around the PHP code to HTML.
- Dockerfile gives `RUN` commands and heredocs to Bash.
- Make gives recipes and `$(shell ...)` to Bash.
- Rust gives macro arguments and macro definitions to Rust, and `json!`, `html!`, and `xml!` arguments to their Grammars.

An Injection uses only BuiltInGrammars.
A UserGrammar is never the host of an Injection and never an injected Grammar.
So a fenced `js` block in Markdown uses the JavaScript BuiltInGrammar, also when a UserGrammar claims `.js`.

An active UserGrammar takes precedence over a BuiltInGrammar for the same File.
`bbr grammar check` names each BuiltInGrammar that the GrammarMatch rules in the bundle manifest select. A `[grammars.<name>]` table in `config.toml` can replace these rules, and the check does not read it.
A shebang rule can also claim a File that another BuiltInGrammar selects by its extension. The check does not name that BuiltInGrammar.

### GrammarLibraries

On macOS and on Linux with a dynamic glibc, the default build does not link the parsers into the executable.
The build compiles the parser of each BuiltInGrammar as a shared library, a GrammarLibrary.
It compresses each GrammarLibrary with xz and embeds the compressed bytes and a SHA-256 pin in the executable.
So a ReleaseSafe executable for `macos-aarch64` is about 9.9 MB instead of about 57 MB.
`bbr` needs no network for its GrammarLibraries.

The first time a File needs a Grammar, `bbr` unpacks the GrammarLibrary of that Grammar and loads it with `dlopen`.
`bbr` checks the SHA-256 of the file against the pin before each `dlopen`.
Until the GrammarLibrary is ready, the File shows plain text.
When it is ready, `bbr` highlights the File again in place, with no new fetch.

#### The GrammarLibrary store

`bbr` unpacks each GrammarLibrary into its build folder in the GrammarLibrary store
`$XDG_CACHE_HOME/bbr/grammar-libraries/<target>/<build_id>/`.
When `XDG_CACHE_HOME` is unset, empty, or relative, the store is `$HOME/.cache/bbr/grammar-libraries/<target>/`.
`<target>` is `<os>-<arch>` of the build, such as `macos-aarch64` or `linux-x86_64`.
`<build_id>` is the first 16 lowercase hex digits of a SHA-256 over the names and the pins of all GrammarLibraries of the build.
So two builds share a build folder exactly when they embed the same GrammarLibraries.
The folders have mode 0700, and the files have mode 0600.
Each file name is `bbr-grammar-<name>-<sha16>.<dylib|so>`, where `<sha16>` is the first 16 lowercase hex digits of the pin.

The store holds only the Grammars that `bbr` used.
On `macos-aarch64`, one build fills at most about 51 MB of store (50,954,624 bytes), the sum of its 29 GrammarLibraries.
The store is a cache.
You can delete it at any time, and `bbr` unpacks each GrammarLibrary again on its next use.
A file of the wrong size or with other bytes gets a fresh unpack.

Two builds, such as a Debug build and a ReleaseSafe build, can share the store.
Each build uses its own build folder, and each build folder ages as a whole.
When `bbr` loads a GrammarLibrary from its build folder, it sets the modification time of the build folder to now, but only when the folder is older than 1 day.
Right after `bbr` makes its build folder or sets its time, the same loader task deletes each other build folder in `<target>/` that is older than 31 days.
So the cleanup runs about once a day per build, and at most once per process for each store (the store and the temp store).
Two processes of one build that start at the same moment can both clean up. That is harmless, because the second cleanup finds less to delete.
A build that loads a GrammarLibrary from this store at least once in 30 days keeps its build folder.
The folder of an old build goes 30 to 31 days after its last use, at the next daily cleanup of another build.
The cleanup of a store runs only when some build loads from that store.
So the old build folders of a store that no build loads from any more stay until you delete the store.
The cleanup only takes folders whose name is 16 lowercase hex digits, that belong to the user, and that give no access to group and others.
It deletes only regular files in them, and it never follows a symlink.
A load holds a shared `flock` on its build folder from the open of the folder until its `dlopen` or unpack ends.
The load takes the lock without a wait. When a cleanup holds the lock, the load opens the folder again after 10 ms, with at most 20 tries in all, and then goes on to the next place of the lookup order.
So a cleanup process that is stopped while it holds the lock cannot block a load.
After its lock, the load makes sure that the name of its build folder still points to the folder that it opened, and makes a new folder when a cleanup deleted it.
The cleanup takes an exclusive `flock` without a wait, skips a folder whose lock another process holds, and reads the age again under the lock.
Before it removes a folder, the cleanup makes sure that the name still points to the folder that it locked.
So a cleanup never removes a new build folder that took the name of a folder that another cleanup deleted.
A file system without `flock` support never loses an old build folder, because the cleanup cannot lock it.
Each such cleanup writes one cause to the diagnostic log for each folder that it cannot lock.
A process that runs for more than 31 days without a new load can lose its files, but the code that it loaded stays mapped.
An unpack also deletes each `.partial-` file older than 1 hour in its own build folder, from a crash during an unpack.

#### The package folder

`bbr` reads the read-only package folder `<exe dir>/../lib/bbr/grammar-libraries/<target>/` before the store.
`<exe dir>` is the folder of the executable after `bbr` resolves symlinks.
So a Homebrew link in `bin/` finds the package folder of its Cellar prefix.
`bbr` never writes the package folder, and it skips a file there that does not match its pin.

To fill the package folder for a package, build with `-Dinstall-grammar-libraries=true`:

```sh
zig build -Doptimize=ReleaseSafe -Dinstall-grammar-libraries=true
```

The build installs each GrammarLibrary into `<prefix>/lib/bbr/grammar-libraries/<target>/`, the package folder of `<prefix>/bin/bbr`.
`bbr grammar status` shows `package` for each Grammar whose file in the package folder matches its pin.

#### When the store cannot load

The store cannot load a GrammarLibrary when no cache home resolves, when its file system forbids executable files, when one of its folders belongs to another user or is open to other users, or when `dlopen` fails.
`bbr` then tries these steps in this order:

1. On Linux, `bbr` decodes the GrammarLibrary into memory, checks it, and loads it from a memfd. This Memory load writes no file. macOS has no Memory load.
2. On macOS and Linux, `bbr` uses the temp store `<temp root>/bbr-grammar-libraries-<euid>/<target>/<build_id>/`.
   The temp root is `$TMPDIR` when it is set, absolute, and a folder. Else it is `/tmp`.
   The temp store has the same file names, modes, pin check, build folders, and cleanup as the store.
   Only the first process of the user unpacks into it. Later processes of the same user load the file that is there.
3. When every step fails, the Grammar shows plain text, and `bbr` shows one status message.
   The message names each step that ran, the folder of that step, and the reason that it failed.

An example on Linux:

```text
sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64/6d4d6863fb502456 forbids executable files (store_noexec), memory load denied (memory_denied: EACCES), temp store /tmp/bbr-grammar-libraries-1000/linux-x86_64/6d4d6863fb502456 belongs to uid 1001 (temp_store_foreign)
```

`bbr` does not go around a rule of the administrator.
If the temp root is on a `noexec` file system, the temp store fails with `store_noexec`.

#### Temp store folders of other users

`bbr` never uses a temp store folder that another user owns.
It also refuses a temp store folder that is a symlink or that is open to group or others.
It refuses a temp root, or a folder above it, that lets other users rename the temp store.
`bbr` does not read, write, change, or delete a refused folder.
The status message names the folder and the reason, such as its owner.

On Linux, all users share `/tmp`.
So another user can make `/tmp/bbr-grammar-libraries-1000` before the user with uid 1000 does.
To remove such a folder, the owner of the folder or an administrator first checks it and then deletes it:

```sh
ls -ld /tmp/bbr-grammar-libraries-1000
sudo rm -rf /tmp/bbr-grammar-libraries-1000
```

The store in the cache home and the Memory load do not use the temp root.
So a store that can load also avoids the problem.

#### Inspect the GrammarLibraries

`bbr grammar status` prints where each GrammarLibrary comes from and whether it matches its pin.
It reads and checks files. It never makes a folder, never unpacks, and never calls `dlopen`.
The output has tab-separated fields:

- The first line is `store`, the build folder in the store, and one of `usable`, `no cache home`, `forbids executable files`, `belongs to another user or is open to other users`, or `cannot be opened`.
  On Linux, each value except `usable` adds `, tries memory`.
- The second line is `temp store`, the build folder in the temp store, and one of `usable`, `not made`, `forbids executable files`, `belongs to uid <n>`, `symlink`, `open to other users`, or `temp root open to other users`.
- A `linked` build has no store folders. Its first two lines are `store` and `temp store`, each with only the value `linked`.
- Each other line is one BuiltInGrammar: its name, its state, `embedded=<bytes>`, `unpacked=<bytes>`, the path that a load would use, and the licence of its parser.

The states of a BuiltInGrammar are:

| State | Meaning |
| --- | --- |
| `linked` | The executable links the parser. |
| `package` | The package folder holds a file that matches the pin. |
| `unpacked` | The store holds a file that matches the pin. |
| `temp unpacked` | The temp store holds a file that matches the pin. |
| `not unpacked` | No folder holds a file for the pin. The next use unpacks it. |
| `damaged` | The store holds the file name with other bytes. The next load that uses the store replaces it. |
| `temp damaged` | The temp store holds the file name with other bytes. The next load that uses the temp store replaces it. |
| `package damaged` | The package folder holds the file name with other bytes. `bbr` skips it, and the line also shows the state of the store. |

When the package folder, the store, and the temp store all hold a good file, the state names the first of them in this order.
The reason of a failed `dlopen` is in the TUI status message and the diagnostic log, not in `bbr grammar status`.

#### The linked build

`-Dgrammar-delivery=linked` links every parser into the executable, as before M33.
A `linked` build has no store and calls no `dlopen` for a BuiltInGrammar.
`embedded` is the default for macOS and for Linux with a dynamic glibc.
`linked` is the default and the only choice for every other target, such as a static or musl Linux build, because a static executable cannot call `dlopen`.
`-Dgrammar-delivery=embedded` fails the build for such a target.
`bbr grammar status` of a `linked` build shows `linked` for each BuiltInGrammar.

### Manage UserGrammars

> **Warning:** A UserGrammar contains native code. It runs in the `bbr` process with your
> permissions and can access the same memory and files. A SHA-256 digest proves the bundle's
> identity and integrity. It does not prove that the code is safe.

`bbr` installs only a local, prebuilt UserGrammar bundle. It does not download Grammar sources,
compile a Grammar, discover packages, or update a UserGrammar automatically.

Check a folder or `.tar.gz` archive before installation:

```sh
bbr grammar check ./tree-sitter-example-bundle
```

The output includes the UserGrammar identity, its GrammarMatch rules, affected BuiltInGrammars,
and the canonical SHA-256 digest. Install the exact bundle interactively, or pass the reported
digest in automation:

```sh
bbr grammar install ./tree-sitter-example-bundle
bbr grammar install ./tree-sitter-example-bundle --trust-sha256 <digest>
```

Installation enables the bundle's default GrammarMatch rules. These commands manage the rest of
the lifecycle:

```sh
bbr grammar list
bbr grammar check <name>
bbr grammar update <name> ./replacement-bundle --trust-sha256 <digest>
bbr grammar disable <name>
bbr grammar enable <name>
bbr grammar remove <name>
```

`disable` keeps the installed files. `enable` checks all active GrammarMatch rules again. `remove`
refuses a UserGrammar that still has a `[grammars.<name>]` table in `config.toml`. A failed install
or update keeps the prior installation and registry. A running `bbr` process does not reload CLI
changes.

To replace all default GrammarMatch rules for one UserGrammar, add at least one field:

```toml
[grammars.example]
filenames = ["Examplefile"]
compound_suffixes = [".example.test"]
extensions = [".example"]
shebangs = ["#!/usr/bin/env example"]
```

An active missing, changed, or invalid UserGrammar stops a new `bbr` process. An invalid disabled
UserGrammar appears as `invalid` in `bbr grammar list` and does not stop startup. If a UserGrammar
fails during Highlighting, `bbr` uses a matching BuiltInGrammar or plain text.

Full file content has no size limit. The Files in the DiffPane and the one File above and below
them are always retained. Other file content uses a whole-File least-recently-used cache: it is
enabled by default with a 256 MiB budget across the current review. Evicted Files are fetched again
when they come back into view. The retained Files are outside the budget and may exceed it. Set
`max_bytes = 0` for unlimited caching, or `enabled = false` to retain only the Files in and next to
the DiffPane. This cache limit controls retained content; `[highlight].max_file_bytes` separately
limits Highlighting work and never makes oversized content unreadable.

File content and Highlighting stay in memory and are never written to SQLite, the state directory,
or the data directory.

## Reference

High-quality Zig codebase used as a reference for structure and idioms:
[`ghostty`](https://github.com/ghostty-org/ghostty).
