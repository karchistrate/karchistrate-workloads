# shellcheck shell=bash
# shellcheck disable=SC2034  # settings read by deploy.sh, verify.sh, teardown.sh and probe.sh
# Shared by deploy.sh, verify.sh and teardown.sh of example 04-registry.
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../_lib" && pwd)"
# shellcheck source=../_lib/guard.sh
source "$LIB/guard.sh"
# shellcheck source=../_lib/tenant.sh
source "$LIB/tenant.sh"
# shellcheck source=../_lib/keycloak.sh
source "$LIB/keycloak.sh"
# shellcheck source=../_lib/kagent.sh
source "$LIB/kagent.sh"
# shellcheck source=../_lib/substrate.sh
source "$LIB/substrate.sh"
# shellcheck source=../_lib/oidc.sh
source "$LIB/oidc.sh"
# shellcheck source=../_lib/registry.sh
source "$LIB/registry.sh"
# shellcheck source=../_lib/leftovers.sh
source "$LIB/leftovers.sh"

ex_init "$(dirname "${BASH_SOURCE[0]}")"

AGENT="catalog-agent"
AGENT_REF="$EX_NAMESPACE/$AGENT"
# What deploy.sh publishes and teardown.sh removes.
ENTRIES="$EX_DIR/registry/entries.yaml"
# The platform's route to the registry MCP server, for actors (audience agentregistry).
AUDIENCE="agentregistry"
GATEWAY_HOST="agentgateway.agentgateway.svc.cluster.local"
GATEWAY_URL="http://$GATEWAY_HOST:8080/mcp/actors/agentregistry"
# The registry MCP server itself, which only agentgateway may reach.
SERVER_URL="http://agentregistry.agentregistry.svc.cluster.local:31313/mcp"
# curl 8.24.0 (amd64 + arm64): the probe actors and the plain probe pod.
CURL_IMAGE="docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c"

# The throwaway Keycloak user and the Secret, in the example namespace, that holds
# its random password. It may call agents and read the registry, not publish: that
# takes a person in group agentregistry-admins. Not synced by Argo CD:
# deploy.sh creates both, teardown.sh deletes both.
EX_USER="$EX_NAMESPACE"
EX_USER_GROUPS=(kagent-users agentregistry-users)
EX_USER_SECRET="$AGENT-user"

# With EX_TEST_PUBLISHER=1 (scripts/verify-all.sh) nobody has to sign in: a throwaway
# publisher does, through the same device flow. It may change the whole catalog, so it
# exists only while the script writes its entries.
PUBLISHER="$EX_NAMESPACE-publisher"
publisher_begin() {
  [[ "${EX_TEST_PUBLISHER:-0}" == 1 ]] || return 0
  local password; password="$(new_password)"
  ex_log "Throwaway publisher $PUBLISHER"
  ex_kc_login
  trap 'ex_kc_user_delete "$PUBLISHER"' EXIT
  ex_kc_user_ensure "$PUBLISHER" "$password" agentregistry-admins
  ARCTL_API_TOKEN="$(ex_oidc_device_token agentregistry-cli ex_oidc_device_approve "$PUBLISHER" "$password")" \
    || ex_die "$PUBLISHER could not sign in."
  export ARCTL_API_TOKEN
}
publisher_end() {
  [[ "${EX_TEST_PUBLISHER:-0}" == 1 ]] || return 0
  trap - EXIT
  ex_kc_user_delete "$PUBLISHER"
}

# registry_route_granted: the platform's policy admits this example's atespace.
registry_route_granted() {
  kubectl -n agentregistry get agentgatewaypolicies.agentgateway.dev agentregistry-mcp-actors \
    -o jsonpath='{.spec.traffic.authorization.policy.matchExpressions}' 2>/dev/null | grep -F "actor/$EX_NAMESPACE/" >/dev/null
}

# user_password: the stored password, empty if the Secret is absent.
user_password() {
  local encoded
  encoded="$(kubectl -n "$EX_NAMESPACE" get secret "$EX_USER_SECRET" -o jsonpath='{.data.password}' 2>/dev/null || true)"
  [[ -z "$encoded" ]] || base64 -d <<<"$encoded"
}

new_password() { od -An -N24 -tx1 /dev/urandom | tr -d ' \n'; }

store_password() {
  kubectl -n "$EX_NAMESPACE" create secret generic "$EX_USER_SECRET" \
    --from-literal=username="$EX_USER" --from-literal=password="$1" --dry-run=client -o yaml \
    | kubectl label --local -f - "$EX_SELECTOR" -o yaml \
    | kubectl apply -f - >/dev/null
}

# agent_objects [template-uid...]: the Agent's Substrate objects in its atespace
# (one "<kind> <atespace>/<name>" line each).
agent_objects() { ex_ate_agent_objects "$EX_NAMESPACE" "$AGENT" "$@"; }

# The probe actors of 02-mcp-actor-jwt, running this example's probe/actor.sh.
# shellcheck source=../02-mcp-actor-jwt/probe.sh
source "$EX_DIR/../02-mcp-actor-jwt/probe.sh"
