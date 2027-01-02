#!/usr/bin/env bash
# Verify example 00-smoke: the ConfigMap arrived through Argo CD (positive), and
# the tenant's AppProject refuses what it must (negative).
set -euo pipefail
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=../_lib/guard.sh
source "$LIB/guard.sh"
# shellcheck source=../_lib/tenant.sh
source "$LIB/tenant.sh"

ex_init "$(dirname "$0")"
ex_guard

failures=0
check() {
  local description="$1"; shift
  if "$@"; then ex_ok "$description"; else printf '  FAIL %s\n' "$description" >&2; failures=$((failures + 1)); fi
}

configmap_delivered() {
  [[ "$(kubectl -n "$EX_NAMESPACE" get configmap smoke -o jsonpath='{.data.message}')" == "hello from karchistrate-workloads" ]]
}
nothing_forbidden_created() {
  ! kubectl get clusterrole ex-00-smoke-forbidden >/dev/null 2>&1 \
    && ! kubectl -n "$EX_NAMESPACE" get secret ex-00-smoke-forbidden >/dev/null 2>&1
}

ex_log "Positive checks"
check "Application $EX_APP is Synced/Healthy in project $EX_ARGOCD_PROJECT" ex_units_synced
check "ConfigMap $EX_NAMESPACE/smoke has the message from Git" configmap_delivered
check "ConfigMap is tracked by $EX_APP" ex_unit_has "$EX_NAME" configmap smoke

ex_log "Negative checks (the tenant's AppProject must refuse these)"
check "a namespace that isn't the tenant's is refused" \
  ex_app_expect_refused "$EX_APP-neg-dest" "examples/$EX_NAME/deploy/envs/kind" default 'allowed destinations|not permitted'
check "cluster-scoped kind (ClusterRole) is refused" \
  ex_app_expect_refused "$EX_APP-neg-cluster" "examples/$EX_NAME/negative/cluster-scoped" "$EX_NAMESPACE" 'ClusterRole.*not permitted'
check "a kind that no tenant may deploy (Secret) is refused" \
  ex_app_expect_refused "$EX_APP-neg-kind" "examples/$EX_NAME/negative/secret" "$EX_NAMESPACE" 'Secret.*not permitted'
check "no forbidden object was created" nothing_forbidden_created

if (( failures )); then ex_die "$failures check(s) failed."; fi
ex_log "All checks passed."
