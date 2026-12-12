# Show control bytes as escapes in every text output of bbr api

Status: resolved
Blocked by: none

## Problem

Many text outputs of `bbr api` print text from Bitbucket without a change. A Task, a Comment body, or a PullRequest title can contain a control byte, such as ESC. The terminal then runs it as a control sequence. For example, `\x1b[2J` clears the screen. So a reviewer can hide text from the agent or the human who reads the output.

Ticket 06 fixed this for the text output of `list-tasks`. `joinLines` in `src/api/output.zig` shows each C0 control byte and DEL as `\xNN`. It shows each C1 control as `\u00NN`. `src/api` has no shared filter for the other text outputs.

On 2026-12-09 a search for `printLine` in `src/api` found these paths. Triage must search again, because a new verb can add a path. These paths print raw text from Bitbucket to stdout:

- `get-task`: `runGet` in `src/api/tasks.zig` prints the Task content below `content:`.
- `update-task`: `runUpdate` in `src/api/tasks.zig` prints the Task content after the header.
- `list-comments`: `printCommentBlock` in `src/api/comments.zig` prints the author and each body line.
- `get-comment`: `runGet` in `src/api/comments.zig` prints the author, the path, and the body.
- `get-pull-request-snapshot`: `printBody` and `printTaskBlock` in `src/api/snapshots.zig` print each Task line. The snapshot also prints Comments through `printCommentBlock`. The `--since` report prints the author of each deleted Comment.
- `list-pull-requests`, `list-workspace-pull-requests`, and `list-commit-pull-requests`: `printSummaries` and `runListWorkspace` in `src/api/pullrequests.zig` print the title and the branch names.
- `get-pull-request`, `create-pull-request`, `update-pull-request`, and `decline-pull-request`: `printPullRequest` in `src/api/pullrequests.zig` prints the title, the description, the author, the branches, and the Reviewer names.
- `get-branch`: `printBranch` in `src/api/branches.zig` prints the name, the URL, the commit message, the author, and the merge strategies.
- `list-branches`: `src/api/branches.zig` prints each branch name.
- `list-repositories` and `get-repository`: `src/api/repositories.zig` prints the slug, the full name, and the name.
- `get-workspace`: `runGet` in `src/api/workspaces.zig` prints the slug and the name.
- `list-workspaces`: `runList` in `src/api/workspaces.zig` prints each slug.
- `check-blob`: `src/api/files.zig` prints the checked path.
- `list-commits`: `run` in `src/api/commits.zig` prints the first line of the author and the message.
- `get-user`, `list-workspace-members`, `search-workspace-members`, and `list-default-reviewers` print display names and nicknames.

One path prints a Bitbucket message to stderr:

- `writeError` in `src/api/cli.zig` prints the error message of a rejected request.

## Proposal

- Add one shared filter to `src/api/output.zig`. It shows each C0 control byte and DEL as `\xNN`, and each C1 control as `\u00NN`, as `joinLines` does.
- A block output keeps its line breaks. So the filter must keep LF in a block and escape it in a one-line field. Decide how a TAB in a block shows.
- Use the filter in each path of the list above. `joinLines` then uses it too.
- Keep the `--json` output unchanged. JSON already escapes control bytes.
- Keep the raw bytes of `get-blob`, `get-diff`, and `get-compare-diff` unchanged. Their output is the file content.

## Open questions

- `joinLines` assumes valid UTF-8, because `std.json` rejects invalid UTF-8. Does each path in the list read its text through `std.json`? A path that reads raw bytes needs a check for a lone byte from 0x80 to 0x9F.
- Should a type such as a `TerminalText` wrapper make a raw write fail to compile? Then a new verb cannot skip the filter.

## Acceptance criteria

The 2026-12-12 decision in Triage changed the first criterion. Each test now checks that the ESC and its sequence go. The Problem and Proposal sections describe the first design, with escapes.


- [x] One test for each path in the list checks that an ESC in the value shows as `\x1b`.
- [x] Each test fails before the change.
- [x] A test checks that `--json` keeps the raw value.
- [x] `zig build test` passes.

## Triage

The operator decided on 2026-12-11:

- A TAB stays as it is, in a block and in a one-line field. It cannot drive the terminal.
- A block, such as a Comment body or a PullRequest description, keeps LF and escapes a lone CR as `\x0d`. A CR before an LF stays.
- A one-line field, such as a title, a branch name, or a path, escapes both LF and CR.
- Bidi controls (U+202A to U+202E and U+2066 to U+2069) show as `\u202e` and so on.
- One shared formatter in `src/api/output.zig` serves every path. No wrapper type and no lint rule.

Triage answered the open questions:

- Every path in the list reads its text through `std.json`, so the text is valid UTF-8.
- `writeError` already maps C0 and DEL to a space in `ErrorDetail.record` in `src/bitbucket/client.zig`. Only C1 controls and bidi controls pass through. It uses the same formatter.

Each acceptance test also covers a lone CR in a block and a bidi control in a one-line field.

On 2026-12-12 the operator replaced the escape rules. The text output is now aligned with hunk. It follows `sanitizeTerminalText` in `packages/hunk/src/lib/terminalText.ts` of modem-dev/hunk:

- The formatter deletes control bytes. It does not show them as `\xNN` or `\u00NN`.
- First it deletes whole escape sequences, in the order of hunk. These are 7-bit CSI, OSC, DCS, SOS, PM, and APC sequences, then the C1 string sequences (0x90, 0x98, 0x9D, 0x9E, 0x9F), then C1 CSI (0x9B).
- Then it deletes each other C0 control byte, DEL, and C1 control.
- An unterminated sequence loses only its control code, as in hunk. For example, `ESC ] title` becomes `] title`.
- A TAB stays, in a block and in a one-line field.
- A block keeps LF. A one-line field deletes LF.
- CR goes everywhere, so CRLF becomes LF.
- `list-tasks` uses the same rules.
- `--json` stays raw.
- A byte outside valid UTF-8 goes.
- The one difference from hunk: the formatter also deletes bidi controls (U+202A to U+202E and U+2066 to U+2069). The operator chose to cover them on 2026-12-11. Hunk does not handle them.

Ticket 08 covers the invisible marks that stay.

## Completion

`src/api/output.zig` has one shared formatter. `out.line`, `out.block`, and `out.joinLines` format text for `{f}`. They share one iterator, `Text`. It runs the passes of hunk's `sanitizeTerminalText` in the same order. Then it drops the remaining controls by shape. The rules are in the 2026-12-12 decision in Triage. `out.joinLines` joins the nonempty lines of a block with one space.

Every human text output of `bbr api` prints text from Bitbucket or from a saved snapshot through this formatter. This covers every path in the Problem list. It also covers these paths, which the search found:

- `whoami`, `get-verdict`, and `set-verdict` print the account UUID and the Reviewer Verdict.
- The Reviewer Verdict failure in `src/api/pullrequests.zig` prints the Bitbucket message to stderr.
- The warning for a `--reviewer` that is the PullRequest Author prints the Author.
- The `get-pull-request-snapshot` text prints the Repository, the state, the source commit, and the Reviewer UUIDs. The `--since` report prints them too.
- `writeError` prints the Branch and the Workspaces of an AdjacentPullRequest error.

The rule is simple. Each `{s}` value from Bitbucket, from a saved snapshot, or from a Bitbucket error message goes through `out.line` or `out.block`. A literal, `@tagName`, `@errorName`, or a number does not.

`list-tasks` changes in two ways. A control byte goes instead of showing as `\xNN`. A lone CR goes too, so `a\rb` shows as `ab`, not `a b`.

`--json` does not change. `get-blob`, `get-diff`, and `get-compare-diff` do not change.

Tests:

- `src/api/output.zig` checks each rule for both shapes, and the joined lines.
- `src/api/cli.zig` has one test for each verb in the Problem list, except `create-pull-request`, `update-pull-request`, and `decline-pull-request`. They share `printPullRequest` with `get-pull-request`, which has a test. The tests are named `VERB text output deletes control sequences`. The file also has `writeError text output deletes Bitbucket control sequences` and `get-pull-request JSON output keeps raw control characters`.
- `src/api/snapshots.zig` has `get-pull-request-snapshot text output deletes control sequences` and a test for the `--since` report.
- Each verb test puts `ESC [ 2 J` in each field. A block also gets a lone CR and an LF. A one-line field also gets U+202E and an LF.
- The `writeError` test puts a C1 CSI and U+202E in the message. `ErrorDetail.record` turns an ESC into a space before the formatter sees it.
- No test covers the extra paths: `whoami`, `get-verdict`, `set-verdict`, the Reviewer Verdict failure, the Author warning, and the context of `writeError`.

Proof:

- Each write function was changed to write the text raw. Then `zig build test` failed 27 tests. These are the 23 new text tests, the two formatter tests, and the two `list-tasks` text tests. A formatter test also checks that each pass reads the result of the pass before it, as in hunk. The JSON test passed.
- A differential check compared the formatter with hunk's `sanitizeTerminalText` and `sanitizeTerminalLine`. It used 200,000 random strings of escape introducers, terminators, controls, and other text. The bidi controls were deleted from hunk's result first. No case differed. Three changes to the formatter each made cases differ.

Checks:

- `zig build test` passes.
- `zig fmt --check src build.zig tests` passes.
- `python3 tools/check_agent_docs.py` passes.

## Review fixes

The review of PR 77 found two gaps on 2026-12-12:

- `ErrorDetail.record` in `src/bitbucket/client.zig` replaced each C0 byte and DEL with a space. So the formatter did not see an `ESC [ 2 J` in a rejection message, and `[2J` stayed. `record` now keeps the bytes and still redacts the credentials. Only `bbr api` reads the message. `writeError` and the `set-verdict` failure print it through `out.joinLines`, so a line break still shows as a space.
- `printCommentBlock`, the snapshot Task and edit lines, and `list-commits` split the text before they filtered it. So a sequence that crossed a line break printed its payload. `out.printIndented` and `out.firstLine` now filter the whole text first, as hunk does.

- The review of those fixes found that a control sequence inside a credential hid it from the redaction. The formatter then deleted the sequence and printed the credential. The sanitizer moved to `src/terminal_text.zig`, so `record` now filters the message before it redacts. A message of only control bytes now gives no message.
- A second review found that filtering first also leaked. The filter deleted the first bytes of a credential after `ESC [` or U+009B, as in `ESC [ A`. So `bad ESC[test-token` printed `bad est-token`. `record` now redacts the raw message, filters each run between two credentials, and redacts each run again. A credential splits the filter, so a sequence around a credential can leave its introducer visible, as in `a]x [redacted]b`. No credential shows.
- A third review tried to break redaction. A credential that holds a space formed after redaction, when the output joined the lines. `record` now joins the lines of each run before it redacts the run again. A property test in `src/bitbucket/client.zig` puts credentials next to, inside, and around every sequence type and checks that no credential byte reaches the output. It fails with the filter-first order.
- The second review round of PR 77 found two more gaps. Redaction cut the message into runs before the filter, so an OSC around a credential printed its introducer and payload, and one credential could cut another into visible halves, as in `test ESC ] B BEL -token`. Also an open sequence at the end of the message took the first bytes of the missing scope hint. `record` now turns each raw credential into one private-use placeholder, filters the whole message, and redacts each run between placeholders again. It filters the hint on its own.
- Two review findings stay with the follow-up that unifies the `bbr api` and TUI filters: an OSC inside a C1 SOS string, and a C1 SOS string that ends at BEL. Both follow hunk, and neither shows a credential or a control.
- `list-commits` shows the first line after it deletes CR, as the 2026-12-12 decision says. So `Fix bug\rDetails` shows as `Fix bugDetails`. A test pins this.

Each fix has a test that fails with the old code.

`src/main.zig` still prints text from Bitbucket raw to stderr in `bbr check` and `bbr detect`. It is outside `bbr api`, so ticket 09 covers it.

## Guard mutations

On 2026-12-12 the operator asked for three entries in `tools/check_guard_mutations.py`. Each runs the narrow step `zig build test-terminal-text`. That step runs the tests whose names start with `terminal text:`.

- `control-bytes-line-filter`: `writeLine` in `src/terminal_text.zig` writes the text raw, so `out.line` skips the filter.
- `control-bytes-redaction-placeholder`: `ErrorDetail.record` in `src/bitbucket/client.zig` skips the placeholder step, so the filter can delete the first bytes of a credential.
- `control-bytes-indented-block`: `out.printIndented` in `src/api/output.zig` filters each line, not the whole block, so an OSC that crosses LF prints its payload.

`python3 tools/check_guard_mutations.py --only ID --jobs 1` reports `caught` for each entry. The mutations fail with a test failure, not a compile error.
