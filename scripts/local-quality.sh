#!/usr/bin/env bash
# Run the quality checks that CI does not run, then (with `record`) write
# .github/local-runs/quality bound to the staged tree.
#
# Run:  bash scripts/local-quality.sh          # checks only
#       bash scripts/local-quality.sh record   # checks + rewrite the record
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
RECORD=.github/local-runs/quality

mapfile -t files < <(git ls-files '*.sh')

echo "== bash -n"
for f in "${files[@]}"; do bash -n "$f"; done

echo "== shellcheck -S warning"
shellcheck -S warning "${files[@]}"

echo "== dream-worker-test.sh"
bash agentops/scripts/tests/dream-worker-test.sh

if [ "${1:-}" = "record" ]; then
  # Bind to the staged tree without the record itself, so staging the record
  # does not change the hash it carries.
  tmp_index=$(mktemp)
  trap 'rm -f "$tmp_index"' EXIT
  cp "$(git rev-parse --git-path index)" "$tmp_index"
  GIT_INDEX_FILE="$tmp_index" git rm -q --cached --ignore-unmatch "$RECORD"
  tree=$(GIT_INDEX_FILE="$tmp_index" git write-tree)
  printf 'quality-v1 %s\n' "$tree" >"$RECORD"
  git add "$RECORD"
  echo "recorded: $(cat "$RECORD")"
fi
