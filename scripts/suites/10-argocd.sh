#!/usr/bin/env bash
# Suite argocd: every Application on the cluster is Synced and Healthy, without an
# error condition. Waits up to ARGOCD_TIMEOUT (300 s) for a sync that is under way. Read-only.
# While live-verify.sh tests a branch, the root Application is paused and differs from main on
# purpose, so it is left out.
set -euo pipefail
# shellcheck source=../../examples/_lib/guard.sh
source "$(dirname "$0")/../../examples/_lib/guard.sh"
ex_guard

deadline=$((SECONDS + ${ARGOCD_TIMEOUT:-300}))
while :; do
  apps="$(kubectl -n "$EX_ARGOCD_NAMESPACE" get applications -o json)" || ex_die "cannot list the Applications."
  total="$(jq '.items | length' <<<"$apps")"
  bad="$(jq -r --arg key "$EX_PIN_ANNOTATION" '.items[] | select(.metadata.annotations[$key] == null)
    | [.status.conditions[]? | select(.type | endswith("Error")) | "\(.type): \(.message[0:200])"] as $errors
    | select(.status.sync.status != "Synced" or .status.health.status != "Healthy" or $errors != [])
    | "\(.metadata.name): \(.status.sync.status // "Unknown")/\(.status.health.status // "Unknown") \($errors | join("; "))"' <<<"$apps")"
  if [[ -z "$bad" ]] || (( SECONDS >= deadline )); then break; fi
  sleep 10
done
# An empty list proves nothing.
(( total > 0 )) || ex_die "no Applications in namespace $EX_ARGOCD_NAMESPACE."
if [[ -n "$bad" ]]; then
  # The name first: only that is published (scripts/weekly/report.py).
  fail() { printf '  FAIL %s\n' "$*" >&2; }
  while read -r line; do fail "every Application is Synced and Healthy: $line"; done <<<"$bad"
  exit 1
fi
ex_ok "$total Applications are Synced/Healthy"
