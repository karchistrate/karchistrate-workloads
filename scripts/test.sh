#!/usr/bin/env bash
# Run the shell tests: examples/*/tests/*_test.sh and scripts/tests/*_test.sh. No cluster needed.
set -euo pipefail
cd "$(dirname "$0")/.."

for tool in curl helm jq yq python3; do
  command -v "$tool" >/dev/null || { echo "Error: $tool is required." >&2; exit 1; }
done

mapfile -t tests < <(git ls-files --cached --others --exclude-standard 'examples/*/tests/*_test.sh' 'scripts/tests/*_test.sh')
for t in "${tests[@]}"; do echo "==> $t"; bash "$t"; done
