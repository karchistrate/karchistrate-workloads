#!/usr/bin/env bash
# Verify example 09-private-repo: what is pushed to the private repo arrives in the tenant's namespace
# (positive); nobody reads the repo without its token, and the tenant can't read the token (negative).
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard

failures=0
check() {
  local description="$1"; shift
  if "$@"; then ex_ok "$description"; else printf '  FAIL %s\n' "$description" >&2; failures=$((failures + 1)); fi
}

from_private_repo() {
  [[ "$(argo get application "$EX_APP" -o jsonpath='{.spec.source.repoURL} {.spec.source.path}')" == "$GIT_URL $GIT_UNIT/deploy/envs/kind" ]]
}
value() { kubectl -n "$EX_NAMESPACE" get configmap private -o jsonpath='{.data.value}'; }
value_is_random() { [[ "$(value)" =~ ^[0-9a-f]{16}$ ]]; }
next_push_arrives() {
  local before next
  before="$(value)" next="$(openssl rand -hex 8)"
  push "$next" && (unit_deploy) || return 1
  printf '    %s, then %s\n' "$before" "$(value)" >&2
  [[ "$before" != "$next" && "$(value)" == "$next" ]]
}
token_opens() { [[ "$(git_status "$(secret_value "$EX_ARGOCD_NAMESPACE" "$CREDENTIAL" password)")" == 200 ]]; }
refused() { # [password]
  local status
  status="$(git_status "$@")" || return 1
  printf '    HTTP %s\n' "$status" >&2
  [[ "$status" == 401 ]]
}
only_for_the_tenant() { [[ "$(secret_value "$EX_ARGOCD_NAMESPACE" "$CREDENTIAL" project)" == "$EX_ARGOCD_PROJECT" ]]; }
# The account with which Argo CD deploys the tenant's units.
tenant_cannot() { # <verb> <resource> <namespace>
  [[ "$(kubectl auth can-i "$1" "$2" -n "$3" --as "system:serviceaccount:tenant-$EX_TENANT:deployer" 2>/dev/null)" == no ]]
}

ex_log "Positive checks"
check "Application $EX_APP is Synced/Healthy in project $EX_ARGOCD_PROJECT" ex_units_synced
check "it deploys $GIT_UNIT from the private repo" from_private_repo
check "ConfigMap private is tracked by $EX_APP" ex_unit_has "$EX_NAME" configmap private
check "it has the value that deploy.sh pushed" value_is_random
check "the repo opens with Argo CD's credential" token_opens
check "the next push arrives" next_push_arrives

ex_log "Negative checks (nobody else may read the repo)"
check "without a token the repo is refused (401)" refused
check "with a wrong token too (401)" refused "$(openssl rand -hex 20)"
check "the credential is only for the project $EX_ARGOCD_PROJECT" only_for_the_tenant
check "the tenant's account can't read Argo CD's credentials" tenant_cannot get secrets "$EX_ARGOCD_NAMESPACE"
check "nor the Git server's token" tenant_cannot get secrets "$GIT_NAMESPACE"

if (( failures )); then ex_die "$failures check(s) failed."; fi
ex_log "All checks passed."
