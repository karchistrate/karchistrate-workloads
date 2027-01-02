# shellcheck shell=bash
# ---------------------------------------------------------------------------
# The examples as a tenant of the platform: the tenant `examples`, whose document is
# examples/_tenants/kind/examples/tenant.yaml. An example is one or more units of it,
# examples/<unit>/deploy/envs/kind. The platform deploys them on demand (karchistrate-platform
# ADR 0021), with the rights of the tenant and no others.
#
# An example with a folder deploy/ is such a unit. 07-ambient-agent and 11-kafka-markets
# aren't yet, and use the Application of argocd.sh.
#
#   EX_TENANT  the tenant (examples)
#   EX_UNITS   the example's units, in the order to deploy them. Default: only <NN-name>
#              itself. An agent's namespace has only agents, so its tool server is another
#              unit. Set it after ex_init
#
#   ex_unit_app <unit>          its Application, examples-<unit>
#   ex_unit_namespace <unit>    its namespace, ex-<unit>
#   ex_tenant_ready             an error that says what to do, unless the tenant with these units is there
#   ex_units_deploy [timeout]   deploy all units at EX_REVISION, and wait until they are Healthy
#   ex_units_delete [timeout]   delete them, in reverse order, with all that they made
#   ex_units_synced             exit 0 if each is Synced and Healthy in the tenant's project
#   ex_unit_has <unit> <resource> <name> [namespace]   exit 0 if this object came with this unit
#   ex_units_pods               the pods of the units, but not the platform's workers
#   ex_units_objects            what is left of the units, one line for each object
# ---------------------------------------------------------------------------

# shellcheck source=argocd.sh
source "$(dirname "${BASH_SOURCE[0]}")/argocd.sh"

EX_ON_DEMAND="scripts/bootstrap/on-demand.sh"

ex_unit_app() { printf '%s-%s\n' "$EX_TENANT" "$1"; }
ex_unit_namespace() { printf 'ex-%s\n' "$1"; }

ex_tenant_ready() {
  local unit missing=()
  kubectl -n "tenant-$EX_TENANT" get configmap on-demand >/dev/null 2>&1 || missing+=("the tenant")
  for unit in "${EX_UNITS[@]}"; do
    [[ "$(kubectl get namespace "$(ex_unit_namespace "$unit")" -o jsonpath='{.metadata.labels.platform\.karchistrate\.dev/tenant}' 2>/dev/null)" == "$EX_TENANT" ]] \
      || missing+=("its namespace $(ex_unit_namespace "$unit")")
  done
  (( ${#missing[@]} == 0 )) && return 0
  ex_die "the tenant '$EX_TENANT' of the platform isn't on this cluster as this example needs it. Missing: $(printf '%s, ' "${missing[@]}" | sed 's/, $//').
Its document is examples/_tenants/kind/$EX_TENANT/tenant.yaml. Copy it into the folder with your tenants and deploy that. Without other tenants:
  TENANTS_DIR=$EX_REPO_ROOT/examples/_tenants/kind $KARCHISTRATE_PLATFORM_DIR/scripts/bootstrap/deploy-argo-cd.sh kind"
}

ex_units_deploy() {
  local timeout="${1:-$EX_TIMEOUT}" unit dir kind script
  script="$(ex_platform_script "$EX_ON_DEMAND")"
  ex_resolve_revision
  for unit in "${EX_UNITS[@]}"; do
    dir="$EX_REPO_ROOT/examples/$unit/deploy/envs/kind"
    [[ -d "$dir" ]] || ex_die "examples/$unit isn't a unit: it has no deploy/envs/kind."
    kind=--plain; [[ ! -f "$dir/Chart.yaml" ]] || kind=--chart
    ex_log "Deploying $(ex_unit_app "$unit") (project $EX_ARGOCD_PROJECT, revision $EX_REVISION)"
    "$script" deploy "$EX_TENANT" "examples/$unit" --revision "$EX_REVISION" "$kind" >/dev/null \
      || ex_die "$EX_ON_DEMAND couldn't deploy examples/$unit."
  done
  for unit in "${EX_UNITS[@]}"; do ex_app_wait "$timeout" "$(ex_unit_app "$unit")"; done
}

ex_units_delete() {
  local timeout="${1:-$EX_TIMEOUT}" i script
  script="$(ex_platform_script "$EX_ON_DEMAND")"
  for (( i = ${#EX_UNITS[@]} - 1; i >= 0; i-- )); do
    ex_log "Deleting $(ex_unit_app "${EX_UNITS[i]}") with all that it made (up to ${timeout}s)"
    ON_DEMAND_TIMEOUT="$timeout" "$script" delete "$EX_TENANT" "examples/${EX_UNITS[i]}" >/dev/null \
      || ex_die "$(ex_unit_app "${EX_UNITS[i]}") was not deleted."
    ex_ok "$(ex_unit_app "${EX_UNITS[i]}") is gone"
  done
}

ex_units_synced() {
  local unit
  for unit in "${EX_UNITS[@]}"; do
    [[ "$(kubectl -n "$EX_ARGOCD_NAMESPACE" get application "$(ex_unit_app "$unit")" \
      -o jsonpath='{.spec.project} {.status.sync.status} {.status.health.status}')" == "$EX_ARGOCD_PROJECT Synced Healthy" ]] || return 1
  done
}

# Argo CD 3 tracks resources by annotation: <app>:<group>/<kind>:<namespace>/<name>.
ex_unit_has() {
  local unit="$1" resource="$2" name="$3" namespace="${4:-$(ex_unit_namespace "$1")}" id
  id="$(kubectl -n "$namespace" get "$resource" "$name" -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}')" || return 1
  [[ "$id" == "$(ex_unit_app "$unit"):"*":$namespace/$name" ]] || { echo "    $resource $namespace/$name isn't from $(ex_unit_app "$unit"): ${id:-no tracking id}" >&2; return 1; }
}

ex_units_pods() {
  local unit
  for unit in "${EX_UNITS[@]}"; do
    kubectl -n "$(ex_unit_namespace "$unit")" get pods -l '!ate.dev/worker-pool' -o name | sed "s|^|$(ex_unit_namespace "$unit") |"
  done
}

# Also in the platform's namespaces where a tenant may have something. The charts set no label of ours.
ex_units_objects() {
  local types namespace unit apps namespaces=(keycloak)
  types="$(kubectl api-resources --namespaced --verbs=list -o name | grep -v '^events' | paste -sd, -)" || return 1
  for unit in "${EX_UNITS[@]}"; do namespaces+=("$(ex_unit_namespace "$unit")"); done
  apps="$(for unit in "${EX_UNITS[@]}"; do ex_unit_app "$unit"; done | jq -R . | jq -sc .)"
  for namespace in "${namespaces[@]}"; do
    kubectl -n "$namespace" get "$types" --ignore-not-found -o json | jq -r --argjson apps "$apps" '
      .items[]? | (.metadata.annotations["argocd.argoproj.io/tracking-id"] // "" | split(":")[0]) as $app
      | select($apps | index($app)) | "\(.kind) \(.metadata.namespace) \(.metadata.name)"' || return 1
  done
}
