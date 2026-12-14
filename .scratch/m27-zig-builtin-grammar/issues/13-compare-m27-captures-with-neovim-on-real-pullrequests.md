# 13: Compare M27 Captures with Neovim on real PullRequests

Status: resolved
Blocked by: 12
Spec: [M27 spec](../SPEC.md)

## What to build

A human compares the M27 highlighting in bbr with Neovim on real PullRequests.
Neovim uses the same Grammars and the same queries, so large differences show adaptation errors.
This check needs a Bitbucket Credential, real Repositories, and a human eye, so an agent cannot run it.

## Steps

1. Install Neovim with nvim-treesitter at the commit that the manifest records.
   Install the parsers for every new BuiltInGrammar.
2. Pick real PullRequests or LocalReviews that change Files in these Grammars: Zig, C, C++, C#, PHP, Python, Rust, Swift, Kotlin, Java, Groovy, TOML, Dockerfile, Make, Ruby, HTML, XML, Markdown, and SQL.
   Add an Odin File from any public Repository if no Review has one.
3. Open each Review in bbr with a fixed-color Theme, such as Catppuccin Mocha.
4. Open the same File at the same commit in Neovim with `:Inspect` available.
5. For each File, compare the color role of comments, strings, keywords, functions, types, and constants.
6. In a Markdown File, check headings, inline code, links, and one fenced code block.
   Also check an inline HTML tag that opens in one paragraph and closes in the next paragraph.
   bbr parses the inline HTML of each paragraph as a separate tree. Neovim combines them in one tree.
   Record whether the difference changes a role that a reviewer needs.
7. In an HTML File, check `<script>` and `<style>` content.
8. In a PHP File, check the PHP code and the HTML around it.
9. Open a `.h` File and confirm that the C++ BuiltInGrammar highlights it.
10. Install a UserGrammar for one new extension, and confirm that it takes precedence.
11. Record each difference with the File, the Line, the bbr role, and the Neovim highlight group.

## Acceptance criteria

- [x] Every new BuiltInGrammar was checked on at least one real File.
- [x] Markdown, HTML, and PHP Injection show the expected injected highlighting.
- [x] Each difference is either explained by the Capture classification table or filed as a new ticket.
- [x] No Neovim-only predicate removal changes a role that a reviewer needs.
- [x] The Reviews, the bbr commit, the Theme, and the results are recorded under `## Completion` in this ticket.

## Comments

### Instructions for the human

The agent run stopped at this ticket.
Tickets 01 to 12 are resolved on the branch `m27-zig-builtin-grammar`.
Do the steps below, then record the results under `## Completion`.

#### 1. Build bbr

```sh
cd <your bbr checkout>
BBR="$PWD/zig-out/bin/bbr"
zig build -Doptimize=ReleaseSafe
./zig-out/bin/bbr --version
```

Record the commit that `git rev-parse HEAD` prints.

#### 2. Set a fixed-color Theme

Add this line to `$XDG_CONFIG_HOME/bbr/config.toml`, or to `~/.config/bbr/config.toml`:

```toml
theme = "catppuccin-mocha"
```

Use the same Theme in Neovim, for example the `catppuccin/nvim` plugin with the `mocha` flavor.

#### 3. Install Neovim with the pinned nvim-treesitter

The nvim-treesitter `main` branch needs Neovim 0.11 or later and the `tree-sitter` CLI on `PATH`.
Use a separate Neovim profile, so your normal setup does not change:

```sh
export NVIM_APPNAME=bbr-m27
D="$HOME/.local/share/$NVIM_APPNAME/site/pack/m27/start"
mkdir -p "$D"
git clone https://github.com/nvim-treesitter/nvim-treesitter "$D/nvim-treesitter"
git -C "$D/nvim-treesitter" checkout a2f694478be07f89c2d03cc17858a8745a400c4b
mkdir -p "$HOME/.config/$NVIM_APPNAME"
cat > "$HOME/.config/$NVIM_APPNAME/init.lua" <<'LUA'
vim.api.nvim_create_autocmd('FileType', {
  callback = function() pcall(vim.treesitter.start) end,
})
LUA
nvim --headless -c 'lua require("nvim-treesitter").install({"zig","c","cpp","c_sharp","php","php_only","python","rust","odin","swift","kotlin","java","groovy","toml","dockerfile","make","ruby","html","xml","markdown","markdown_inline","sql","javascript","css","json","yaml"}):wait(1800000)' -c q
```

The commit is the one that `vendors/tree-sitter/manifest.zig.zon` records in `.nvim_treesitter.commit`.
Each parser revision then equals the bbr manifest `.commit` of that Grammar.

#### 4. Pick the Files

Use real PullRequests if you have them.
Open one with `bbr` and its normal Credential.
Otherwise, make a LocalReview from public files.
Run these commands in the shell of step 1, because they use `$BBR`.

```sh
cd "$(mktemp -d)" || exit
git init -q
git commit -q --allow-empty -m base
# Copy one real File for each Grammar into this directory.
# Use real code from public repositories, not a toy sample.
git add -A && git commit -q -m files
"$BBR" local HEAD~1 HEAD
```

Include at least these Files:
`.zig`, `build.zig.zon`, `.c`, `.h`, `.cpp`, `.cs`, `.php` (with HTML around the PHP code), `.py`, a Python script with only a shebang, `.rs`, `.odin`, `.swift`, `.kt`, `.java`, `.groovy`, `Jenkinsfile`, `.toml`, `Dockerfile`, `Makefile`, `.rb`, `Gemfile`, `.html` (with `<script>` and `<style>`), `.xml`, `.svg`, `.md` (with a fenced `zig` block and inline code), and `.sql`.

#### 5. Compare each File

1. Open the File in bbr, and select the new version.
2. Open the same File in Neovim with `NVIM_APPNAME=bbr-m27 nvim <file>`.
3. In Neovim, put the cursor on a token and run `:Inspect`.
   It names the Capture, such as `@keyword.function`.
4. Compare the color of comments, strings, keywords, functions, types, and constants.
5. Use the table "Capture classification" in `.scratch/m27-zig-builtin-grammar/SPEC.md` to map a Capture name to a bbr role.
   A Capture that maps to no role shows in the default foreground in bbr.
   Markdown emphasis, `@none`, and `@diff` stay in the default foreground by design.

#### 6. Check these cases

- Markdown: headings, inline code, links, and a fenced code block.
- HTML: `<script>` content has JavaScript colors, and `<style>` content has CSS colors.
- PHP: the PHP code has PHP colors, and the HTML around it has HTML colors.
- A `.h` File uses the C++ BuiltInGrammar. bbr does not show the Grammar name.
  So use C++-only code in the header, such as a `class` or a `namespace`, and check that it has keyword colors.
- A UserGrammar keeps precedence. Install a UserGrammar for one new extension, for example `.toml`.
  Run `bbr grammar check <bundle>` first. Its output must name the TOML BuiltInGrammar as affected.
  Then install it with `bbr grammar install <bundle>`, and open a `.toml` File.
  The colors must come from the UserGrammar.
  Remove it after with `bbr grammar remove <name>`.

#### 7. What to look for

- A token with a color in Neovim and no color in bbr can show a removed Neovim-only form.
  Search the adapted query in `vendors/tree-sitter/<tag>/queries/highlights.scm` for a `; bbr: removed` comment near that pattern.
- A wrong color can show a wrong row in the Capture classification table.
- An injected region with no color can show an Injection that the adaptation removed.
  Search `vendors/tree-sitter/<host>/queries/injections.scm` for `; bbr: removed pattern`.
- The HTML `style` attribute value `color: red` shows `color` with the CSS tag color.
  tree-sitter-css parses it as a selector. Neovim must show the same.

#### 8. Record the results

Add `## Completion` to this ticket with these items:

- The Reviews or LocalReviews, the bbr commit, and the Theme.
- For each File: the Grammar, and "same" or a list of differences.
- For each difference: the File, the Line, the bbr role, and the Neovim highlight group.
- For each difference: the reason from the Capture classification table, or a link to a new ticket.

Then tick the acceptance criteria that the results prove, and set `Status: resolved`.
After that, set the SPEC `Status: resolved` with the integrated evidence.

### Review finding M27-6

The review of 2026-10-31 found that a combined Injection groups its ranges per parent layer.
Neovim groups them per child language tree.
So each Markdown `(inline)` node gets its own HTML layer in bbr.
The SPEC says "one layer for each host layer and Grammar", so the code follows the SPEC.
Step 6 now asks for this check. Ticket 14 records the decision.

## Completion

On 2026-12-10, the operator approved an automated run by the agent.
The agent compared the roles by machine, not by eye.
The scripts and the raw results are in [neovim-compare](../neovim-compare/).

### Setup

- bbr: commit `88e0f3aa`, built with `-Doptimize=ReleaseSafe`.
  The work tree also held the new `bbr-capture-dump` tool. The bbr binary does not contain it.
- Theme: `catppuccin-mocha` in a temporary `XDG_CONFIG_HOME`.
- Neovim: 0.12.3 with the profile `NVIM_APPNAME=bbr-m27`. The normal Neovim setup did not change.
- nvim-treesitter: commit `a2f694478be07f89c2d03cc17858a8745a400c4b`, the manifest `.nvim_treesitter.commit`.
- Parsers: `setup_profile.sh` compiles every vendored parser into the profile.
  So Neovim and bbr parse with the same parser source.
  Neovim-only Injection languages, such as `comment` and `regex`, have no parser in the profile.
- LocalReview: one commit that adds the 26 Files to an empty base commit.
  `sources.tsv` names the repository, the path, and the commit of each File.
  The Files are public code and are not in this repository.

### Method

1. `zig build capture-dump -- <files>` prints the bbr role of each Span.
   It uses `TreeSitterHighlighter` and the GrammarMatch of bbr.
2. `nvim_dump.lua` prints the winning Neovim Capture of each byte.
   It copies the order of `vim/treesitter/highlighter.lua`: priority, then tree order, then insertion order.
   It uses the Grammar that bbr selected for the File, so `db.h` uses C++ in both.
3. `zig build capture-dump -- --roles` maps each Neovim Capture name to a role with `Capture.init`.
   That is the code of the table "Capture classification" in the SPEC.
4. `compare.py` compares the two roles at each byte that is not whitespace.

### Results

| Grammar | File | Source | Result |
| --- | --- | --- | --- |
| Zig | `Key.zig` | rockorager/libvaxis | same |
| Zig | `build.zig.zon` | rockorager/libvaxis | same |
| C | `adlist.c` | redis/redis | 42 bytes, class A |
| C++ | `db.h` | google/leveldb | 29 bytes, class A. The `.h` File selects C++. |
| C++ | `catch_approx.cpp` | catchorg/Catch2 | 2 bytes, class A |
| C# | `LinkedList.cs` | dotnet/runtime | same |
| PHP | `about.php` | WordPress/WordPress | same, with the HTML and CSS Injections |
| Python | `textwrap.py` | python/cpython | 4 bytes, class A |
| Python | `youtube-dl`, shebang only | ytdl-org/youtube-dl | same |
| Rust | `main.rs` | BurntSushi/ripgrep | 258 bytes, class B |
| Odin | `builder.odin` | odin-lang/Odin | same |
| Swift | `ParsableCommand.swift` | apple/swift-argument-parser | 48 bytes, class A |
| Kotlin | `Delay.kt` | Kotlin/kotlinx.coroutines | same |
| Java | `Strings.java` | google/guava | same |
| Groovy | `ListenerListASTTransformation.groovy` | apache/groovy | 54 bytes, class A |
| Groovy | `Jenkinsfile` | jenkinsci/jenkins | same |
| TOML | `Cargo.toml` | rust-lang/cargo | same |
| Dockerfile | `Dockerfile` | docker-library/golang | 2686 bytes, class B |
| Make | `Makefile` | redis/redis | 5910 bytes class B, 15 bytes class C |
| Ruby | `methods.rb` | rails/rails | same |
| Ruby | `Gemfile` | rails/rails | same |
| HTML | `codevember-3.html` | mattdesl/codevember | same in `<script>`. 1 byte class A, 28 bytes class D in `<style>`. |
| XML | `pom.xml` | google/guava | same |
| XML | `alarm.svg` | twbs/icons | same |
| Markdown | `README.md` | rockorager/libvaxis | same in headings, inline code, links, and the fenced `zig` blocks. 8 bytes class D in a fenced `console` block. |
| SQL | `vector.sql` | pgvector/pgvector | 108 bytes, class A |

`diff.tsv` lists each difference with the File, the Line, the bbr role, and the Neovim Capture.

### Differences

- Class A: nested Captures.
  At equal priority, Neovim lets the Capture on a nested node win.
  bbr lets the later pattern win, also when its node is the parent.
  Examples: an annotation argument in Groovy shows the function role, and an f-string interpolation in Python shows the string role.
  The Capture classification table does not explain it, and it changes roles that a reviewer needs.
  Filed as [ticket 17](17-decide-precedence-of-nested-captures.md).
- Class B: Injection hosts outside the SPEC scope.
  Neovim injects Bash into Dockerfile `RUN` commands and Make recipes, and Rust and JSON into Rust macros.
  The SPEC section "Injection" leaves these hosts out, but the difference changes roles that a reviewer needs.
  Filed as [ticket 18](18-decide-injection-for-dockerfile-make-and-rust.md).
- Class C: the tree-sitter API.
  The closing `)` of `$(shell ...)` in Make has the operator role in Neovim and no role in bbr.
  The query alternation `["$" "(" ")"] @operator "shell"` cannot match a `)` after `shell`.
  bbr reads matches, so it shows no role. Neovim reads `iter_captures`, which still returns the `)`.
  A closing parenthesis is not a role that a reviewer needs. No ticket.
- Class D: the 8 M13 Grammars keep their upstream queries.
  CSS in `<style>` and Bash in a fenced block use the M13 queries in bbr.
  Neovim uses the nvim-treesitter queries for them.
  The SPEC keeps the M13 roles on purpose. No ticket.

No difference comes from a removed Neovim-only form.
The adapted highlight queries remove only `@spell`, `@nospell`, `@conceal`, conceal and URL metadata, and one `#gsub!`.
None of these sets a color.

### Injection checks

- Markdown: headings, inline code, links, and the fenced `zig` blocks have the same roles as in Neovim.
- No public Markdown File with an inline HTML tag over two paragraphs was found.
  A three-line diagnostic sample, not counted as a real File, showed no role difference.
  bbr and Neovim both leave the tag name of the closing `</span>` without a role.
- HTML: `<script>` has the JavaScript roles, and `<style>` has the CSS roles.
- PHP: the PHP code has the PHP roles, and the HTML around it has the HTML roles.

### UserGrammar precedence

The agent used a temporary `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, and `XDG_CACHE_HOME`.
The bundle `usertoml` holds the vendored TOML parser and the query `(bare_key) @keyword` and `(comment) @string`.

1. `bbr grammar check ./bundle` printed `Affected BuiltInGrammars: TOML`.
2. `bbr grammar install ./bundle --trust-sha256 <digest>` printed `usertoml installed and enabled`.
3. In `Cargo.toml`, `resolver` had the keyword color and `# exclude bench testing` had the string color.
4. `bbr grammar remove usertoml` printed `usertoml removed`.
5. After the removal, `resolver` had the property color and the comment had the comment color.

So the UserGrammar takes precedence over the TOML BuiltInGrammar.
The first install attempt failed with `TreeSitterAbiMismatch`, because the bundle claimed ABI 15 for an ABI 14 parser.
`bbr grammar check` does not load native code, so only the install found the mismatch.

### Screenshots

The agent ran bbr in tmux with 160 by 48 cells and saved each screen with `tmux capture-pane -e`.
`ansi2png.py` turns the 24-bit colors into HTML, and headless Chrome renders it as a PNG.
The four PNG files are outside the repository: `markdown-readme.png`, `html-codevember.png`, `php-about.png`, and `zig-key.png`.
The operator signs off the colors by eye.

### Rerun after tickets 17, 18, and 19

On 2026-12-10, the agent ran the comparison again with Neovim 0.13.0.
Homebrew had replaced Neovim 0.12.3 during the day.
The ordering code in `vim/treesitter/highlighter.lua` is the same in both versions.
`nvim_dump.lua` now ignores the start packages, because catppuccin/nvim adds its own CSS query.

| Class | Before | After |
| --- | --- | --- |
| A, nested Captures | 288 bytes | 0 bytes |
| B, Injection hosts | 8854 bytes | 0 bytes |
| C, the tree-sitter API | 15 bytes | 15 bytes |
| D, M13 upstream queries | 36 bytes | 5191 bytes |

Class D grew, because the new Bash and JSON Injections use the M13 upstream queries.
With the M13 queries in Neovim too, only the 15 bytes of class C stay.
`summary.txt`, `diff.tsv`, `summary-m13-queries.txt`, and `diff-m13-queries.tsv` hold the rerun.


### Sign-off

On 2026-12-11 the operator compared the side-by-side images and signed off ticket 13 at the role level.
The colours still differ from the operator's Neovim in builtins, booleans, fields, keyword arguments, docstrings, Bash, and the Theme.
[Ticket 21](21-match-the-neovim-colours-cell-by-cell.md) tracks these colour differences after M27.
