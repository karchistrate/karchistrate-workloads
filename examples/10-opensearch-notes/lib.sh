# shellcheck shell=bash
# shellcheck disable=SC2034  # settings read by deploy.sh, verify.sh, teardown.sh, checks.sh and probe.sh
# Shared by deploy.sh, verify.sh and teardown.sh of example 10-opensearch-notes.
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../_lib" && pwd)"
# shellcheck source=../_lib/guard.sh
source "$LIB/guard.sh"
# shellcheck source=../_lib/tenant.sh
source "$LIB/tenant.sh"
# shellcheck source=../_lib/keycloak.sh
source "$LIB/keycloak.sh"
# shellcheck source=../_lib/kagent.sh
source "$LIB/kagent.sh"
# shellcheck source=../_lib/opensearch.sh
source "$LIB/opensearch.sh"
# shellcheck source=../_lib/substrate.sh
source "$LIB/substrate.sh"
# shellcheck source=../_lib/leftovers.sh
source "$LIB/leftovers.sh"

ex_init "$(dirname "${BASH_SOURCE[0]}")"
# The data first: the agent uses it. Each is a unit of the tenant, with a namespace of its own.
DATA_UNIT="10-notes-data"
DATA_NAMESPACE="$(ex_unit_namespace "$DATA_UNIT")"
EX_UNITS=("$DATA_UNIT" "$EX_NAME")

INDEX="ex-10-notes"
WRITER="notes-writer"
SERVER="notes-search"
AGENT="harbour-agent"
AGENT_REF="$EX_NAMESPACE/$AGENT"
# The note with the code that is new at each start of the writer (10-notes-data, values.yaml).
CODE_NOTE="harbour-locker"
QUESTION="Which code opens the harbour master's locker? Name the note that says so."

# The route's audience (`publicName` of notes-search = `server` of the agent).
AUDIENCE="ex-10-notes"
GATEWAY_HOST="agentgateway.agentgateway.svc.cluster.local"
GATEWAY_URL="http://$GATEWAY_HOST:8080/mcp/actors/$AUDIENCE"
OPENSEARCH_URL="https://opensearch.opensearch.svc.cluster.local:9200"
# curl 8.24.0 (amd64 + arm64): the probe actors.
CURL_IMAGE="docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c"

# The throwaway Keycloak user (group kagent-users only) and the Secret, in the
# agent's namespace, that holds its random password. Not synced by Argo CD:
# deploy.sh creates both, teardown.sh deletes both.
EX_USER="$EX_NAMESPACE"
EX_USER_GROUPS=(kagent-users)
EX_USER_SECRET="$AGENT-user"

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

# index_status: 200 if the index is there, 404 if not.
index_status() { ex_os_status admin GET "$INDEX/_count"; }

# index_delete: as the administrator, because the writer's account is gone by then. Idempotent.
index_delete() {
  local status
  status="$(ex_os_status admin DELETE "$INDEX")" || return 1
  [[ "$status" == 200 || "$status" == 404 ]] || { echo "    DELETE $INDEX: $status" >&2; return 1; }
}

# shellcheck source=probe.sh
source "$EX_DIR/probe.sh"
