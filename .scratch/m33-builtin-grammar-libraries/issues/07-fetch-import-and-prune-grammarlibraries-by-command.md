# 07: Fetch, import, and prune GrammarLibraries by command

Status: ready-for-agent
Blocked by: 06
Spec: [M33 SPEC](../SPEC.md)

## What to build

A reviewer prepares a machine in advance, fills an offline machine from a folder, or removes GrammarLibraries that the current bbr no longer pins.
A packager fills the store in advance with the same commands.

- `bbr grammar fetch <name>...` and `bbr grammar fetch --all` download through the downloader of ticket 06. They ignore `grammar_download = "never"`, and they retry a damaged file.
- `bbr grammar fetch --from <folder> [<name>... | --all]` imports files from a local folder through the same `.partial-` file and rename. A file in the folder may have its asset name or its built name. Each file must match its pin.
- `bbr grammar prune` deletes the files in the current target folder that the executable does not pin, and stale `.partial-` files. It never touches the folder of another target or the UserGrammar store `bbr/grammars/`.
- In a `linked` build, each verb prints that the build links every parser and exits with code 0.
- Update `skills/bbr/VERBS.md` with the new verbs.

## Check

- `zig build test` passes. Check the exit code.
- CLI integration tests in `tests/grammar_cli_integration.zig`, or a new file next to it, with a fake transport or a local folder:
  - `fetch --from` with one changed byte in one file exits with a non-zero code, names that Grammar, and stores the other files.
  - `fetch --from` accepts both the asset name and the built name.
  - `prune` deletes an unpinned file and a stale `.partial-` file, and keeps every pinned file and every file under `bbr/grammars/`.
  - `status` after `fetch --all` prints `ready` for each BuiltInGrammar.
- `python3 tools/check_agent_docs.py` passes.
