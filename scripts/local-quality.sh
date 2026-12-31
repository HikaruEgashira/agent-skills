#!/usr/bin/env bash
# The checks behind .github/local-runs/quality. Run from anywhere in the checkout.
# The dreaming suites use temporary directories only and take several minutes.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

mapfile -t scripts < <(git ls-files '*.sh')
for script in "${scripts[@]}"; do
  bash -n "$script"
done
shellcheck --severity=warning "${scripts[@]}"

mapfile -t manifests < <(git ls-files '*.json')
jq empty "${manifests[@]}"

mapfile -t suites < <(git ls-files 'agentops/scripts/tests/*-test.sh')
for suite in "${suites[@]}"; do
  echo "== $suite"
  bash "$suite"
done
echo "local quality passed: ${#scripts[@]} scripts, ${#manifests[@]} JSON files, ${#suites[@]} suites"
