#!/usr/bin/env bash
# Run every replicate as its own opencode process, a wave of 6 at a time.
# Usage: run_all.sh OUT PROMPTS
set -uo pipefail
out=$1
prompts=$2
model='openai/gpt-6.1-sol#medium'
mkdir -p "$out/transcripts"

run_one() {
  local id=$1 task=${1%%-*}
  local start=$(date +%s)
  (cd "$out/runs/$id" && timeout 5400 opencode run --format json --auto --archived \
    -m "$model" --title "ablation $id" "$(cat "$prompts/$task.txt")" \
    > "$out/transcripts/$id.jsonl" 2> "$out/transcripts/$id.stderr")
  echo "$id exit=$? seconds=$(( $(date +%s) - start ))" >> "$out/transcripts/status.txt"
}

for rep in 1 2 3; do
  for task in T1 T2; do
    for cond in A B C; do
      run_one "$task-$cond-$rep" &
    done
  done
  wait
done
