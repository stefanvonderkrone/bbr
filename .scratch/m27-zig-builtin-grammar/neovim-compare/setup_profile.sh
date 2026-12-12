#!/bin/sh
# Usage: setup_profile.sh <bbr checkout>
# Makes the Neovim profile bbr-m27: nvim-treesitter at the manifest commit, and every vendored parser.
set -eu
repo=$(cd "$1" && pwd)
commit=$(sed -n '/nvim_treesitter = /,/}/s/.*\.commit = "\([0-9a-f]*\)".*/\1/p' "$repo/vendors/tree-sitter/manifest.zig.zon")
site="$HOME/.local/share/bbr-m27/site"
mkdir -p "$site/pack/m27/start" "$site/parser"
[ -d "$site/pack/m27/start/nvim-treesitter" ] || git clone -q https://github.com/nvim-treesitter/nvim-treesitter "$site/pack/m27/start/nvim-treesitter"
git -C "$site/pack/m27/start/nvim-treesitter" checkout -q "$commit"
cd "$repo"
python3 - "$site/parser" <<'PY'
import subprocess, sys
from pathlib import Path
sys.path.insert(0, "tools")
from check_vendored_grammars import load_manifest
for tag, entry in load_manifest(Path("."))["grammars"].items():
    sources = ["vendors/tree-sitter/" + s for s in entry["sources"]]
    includes = sorted({"-I" + str(Path(s).parent) for s in sources})
    subprocess.run(["cc", "-shared", "-fPIC", "-O1", "-std=c11", *includes, *sources, "-o", f"{sys.argv[1]}/{tag}.so"], check=True)
PY
