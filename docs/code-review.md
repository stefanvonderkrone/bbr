# Code review with Open Code Review

Open Code Review (`ocr`) selects the files of a change and the review rules for each file.
bbr uses it in delegation mode: the coding agent reviews the change, so `ocr` needs no model provider and no API key.

## Run a review

Ask the `ocr-review` agent to review workspace changes, a commit, or a branch.
The agent follows the `open-code-review-delegate` skill in `.agents/skills/`.
The permissions of the agent in `opencode.jsonc` deny every action by default.
They allow the read, glob, and grep tools, the skill, and the output files of the shell tool.
In the shell, they allow `ocr --version`, `ocr delegate`, and `rg`.
They also allow a list of `git --no-pager` commands that read the repository.
They deny `rg --pre` and `rg --hostname-bin`, because these options run a command.
They do not allow `sed`, because a `sed` script can write a file or run a command. The read tool reads a line range.
They do not allow `git grep`, because its `-O` option runs a command.
A deny rule for `-O` is not enough, because git accepts abbreviations of `--open-files-in-pager`.
Also, `-O` can follow other short options in one argument, such as `-iO<command>`.
The git commands can still run the textconv, filter, and external diff commands of the git config of the user.
A git command that reads the index, such as `git status` or `git diff`, can refresh the index file.
It can also run the `core.fsmonitor` command of the git config.
The `rg -z` option runs fixed decompression programs, not a command that the agent names.
OpenCode splits a compound command into subcommands.
It checks each subcommand against the rules.
A deny rule matches the command text.
Shell quotes in an option name can hide the option from the rule.
For example, `rg --p""re=<command>` and `git log --out""put=<file>` can pass the deny rules.
This is true only if OpenCode does not remove the quotes before it matches the rules.
The read tool cannot open `.env` files, but other tools can still show their content.
The grep tool can match lines in them, because a grep rule matches the pattern, not the path.
The `rg *` rule matches the command, not the path, so `rg` can also match lines in them.
`rg` and `git diff --no-index` can also read files outside the repository.
The allowed git commands, such as `git show` and `git cat-file`, can print a tracked `.env` file.

## Install the CLI

The review needs the `ocr` CLI, version 1.14.0, on `PATH`.
Install the release binary for the host from the [v1.14.0 release](https://github.com/alibaba/open-code-review/releases/tag/v1.14.0), and check it against `sha256sum.txt`.
Do not install the npm package, because it updates itself ([Open Code Review installation](https://github.com/alibaba/open-code-review/blob/v1.14.0/pages/src/content/docs/en/installation.md)).
The troubleshooting section of the skill tells the agent to install the npm package. The prompt of the agent overrides that advice, and its shell permissions block `npm`.
The prompt also overrides two steps of the skill. In commit mode the agent adds `--diff-merges=first-parent` to `git show`, as `ocr` does. The prompt tells the agent not to write a diff to a file. The permissions also deny `--output` and output redirection.

## Review rules

`.opencodereview/rule.json` holds the review rules, and `ocr delegate rule <path>` shows the rule for a file.
Do not edit `rule.json` directly. Edit `.opencodereview/build_rules.py` and run `python3 .opencodereview/build_rules.py`.
