#!/usr/bin/env bash
# Suite spark-smoke: the platform's WorkflowTemplate spark-platform-smoke (SparkPi, then
# Iceberg and Delta tables through Polaris). It runs before the suite clickhouse, which
# reads these tables. It deletes its Workflow and its SparkApplications, and appends
# 1,000 rows per run to the tables in platform_smoke.
set -euo pipefail
# shellcheck source=../../examples/_lib/guard.sh
source "$(dirname "$0")/../../examples/_lib/guard.sh"
ex_guard

NS=argo-workflows-system
workflow=""
cleanup() {
  [[ -n "$workflow" ]] || return 0
  kubectl -n "$NS" delete workflow "$workflow" --ignore-not-found --wait=false >/dev/null || true
  # The operator keeps a finished application until its TTL.
  kubectl -n spark delete sparkapplications.spark.apache.org "$workflow-pi" "$workflow-lakehouse" \
    --ignore-not-found --wait=false >/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

workflow="$(kubectl create -o jsonpath='{.metadata.name}' -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  generateName: verify-spark-
  namespace: $NS
spec:
  workflowTemplateRef:
    name: spark-platform-smoke
EOF
)"
ex_log "Workflow $NS/$workflow"

deadline=$((SECONDS + 2400))
while :; do
  json="$(kubectl -n "$NS" get workflow "$workflow" -o json || echo '{}')"
  phase="$(jq -r '.status.phase // "Pending"' <<<"$json")"
  if [[ "$phase" == Succeeded || "$phase" == Failed || "$phase" == Error ]] || (( SECONDS >= deadline )); then break; fi
  sleep 10
done

failed=0
for step in spark-pi lakehouse-smoke; do
  result="$(jq -r --arg step "$step" '[.status.nodes[]? | select(.displayName == $step)
    | "\(.phase) \(.message // "")"] | first // "did not run"' <<<"$json")"
  if [[ "$result" == Succeeded* ]]; then ex_ok "$step"; else printf '  FAIL %s: %s\n' "$step" "$result" >&2; failed=1; fi
done
[[ "$phase" == Succeeded && "$failed" == 0 ]] || ex_die "the workflow ended as $phase: $(jq -r '.status.message // "no message"' <<<"$json")"
