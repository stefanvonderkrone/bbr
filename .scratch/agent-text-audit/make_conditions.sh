#!/usr/bin/env bash
# Build one history-free Git repository for each task, condition, and replicate.
# Usage: make_conditions.sh REPO OUT
set -euo pipefail
repo=$1
out=$2
mkdir -p "$out/templates"

declare -A base=([T1]=0f1cc446^ [T2]=8c6ce87d^)

minimal_agents() {
  cat <<'EOF'
# Agent guidance

## Verify

- `zig build test` runs the unit tests, the line checks in `tools/`, and the CLI tests. Check its exit code.
- `zig fmt --check src build.zig tests` checks the format.
EOF
}

strip_common() {
  rm -rf .scratch
}

strip_b() {
  rm -rf .agents .claude skills skills-lock.json ZIG.md .opencodereview
  rm -f docs/agents/issue-tracker.md docs/agents/triage-labels.md docs/agents/tools.md
  rm -f docs/m*-*.md docs/diagnostic-logging.md docs/code-review.md
  python3 - <<'EOF'
import re
from pathlib import Path
p = Path("AGENTS.md")
lines = p.read_text().splitlines(keepends=True)
drop = ("issue-tracker.md", "triage-labels.md", "tools.md")
out = [l for l in lines if not any(d in l for d in drop)]
text = "".join(out)
text = re.sub(r"## Work and tracker\n+(?=## )", "", text)
p.write_text(text)
EOF
}

strip_c() {
  strip_b
  rm -rf docs/agents docs/rules docs/adr docs/code-navigation.md CODING_STANDARDS.md GLOSSARY-MAP.md
  find src -name GLOSSARY.md -delete
  find src -name IMPLEMENTATION.md -delete
  minimal_agents > AGENTS.md
  # The doc symbol check needs the rule docs that C removes.
  sed -i '' '/doc_symbols/d' build.zig
}

for task in T1 T2; do
  for cond in A B C; do
    t="$out/templates/$task-$cond"
    rm -rf "$t"
    mkdir -p "$t"
    git -C "$repo" archive "${base[$task]}" | tar -x -C "$t"
    (
      cd "$t"
      strip_common
      case $cond in
        B) strip_b ;;
        C) strip_c ;;
      esac
      git init -q -b main
      git add -A
      git -c user.name=ablation -c user.email=ablation@example.invalid commit -qm "base"
    )
  done
done

for task in T1 T2; do
  for cond in A B C; do
    for rep in 1 2 3; do
      d="$out/runs/$task-$cond-$rep"
      rm -rf "$d"
      mkdir -p "$out/runs"
      /bin/cp -cR "$out/templates/$task-$cond" "$d"
    done
  done
done
