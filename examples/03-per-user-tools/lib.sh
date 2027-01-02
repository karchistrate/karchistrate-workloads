# shellcheck shell=bash
# shellcheck disable=SC2034  # settings read by deploy.sh, verify.sh and teardown.sh
# Shared by deploy.sh, verify.sh and teardown.sh of example 03-per-user-tools.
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
# shellcheck source=../_lib/leftovers.sh
source "$LIB/leftovers.sh"

ex_init "$(dirname "${BASH_SOURCE[0]}")"
# The server first: the agent uses it. Each is a unit of the tenant, with a namespace of its own.
SERVER_UNIT="03-team-notes"
SERVER_NAMESPACE="$(ex_unit_namespace "$SERVER_UNIT")"
EX_UNITS=("$SERVER_UNIT" "$EX_NAME")

AGENT="team-notes-agent"
AGENT_REF="$EX_NAMESPACE/$AGENT"
SERVER="team-notes"
GATEWAY_PATH="/mcp/ex-03-notes"
GATEWAY_URL="http://agentgateway.agentgateway.svc.cluster.local:8080$GATEWAY_PATH"
SERVER_URL="http://$SERVER.$SERVER_NAMESPACE.svc.cluster.local:8080/mcp"
# curl 8.24.0 (amd64 + arm64): the plain probe pod.
CURL_IMAGE="docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c"

# One realm role per capability (03-team-notes, gateway.yaml) and the group that grants it. They are in
# the tenant's document.
READER_ROLE="$EX_NAMESPACE-reader"; READERS="$EX_NAMESPACE-readers"
WRITER_ROLE="$EX_NAMESPACE-writer"; WRITERS="$EX_NAMESPACE-writers"

# Two throwaway Keycloak users. Both may use kagent; only alice may use the notebook.
# Their random passwords are in one Secret in the example namespace (keys alice, bob).
# Not synced by Argo CD: deploy.sh creates them, teardown.sh deletes them.
USERS=(alice bob)
declare -A USER_GROUPS=([alice]="kagent-users $READERS" [bob]="kagent-users")
USERS_SECRET="$AGENT-users"

username() { printf '%s-%s\n' "$EX_NAMESPACE" "$1"; }

# user_password <alice|bob>: the stored password, empty if there is none.
user_password() {
  local encoded
  encoded="$(kubectl -n "$EX_NAMESPACE" get secret "$USERS_SECRET" -o jsonpath="{.data.$1}" 2>/dev/null || true)"
  [[ -z "$encoded" ]] || base64 -d <<<"$encoded"
}

# users_ensure <alice|bob>...: create or update these users, their groups and the
# Secret. Stored passwords are kept; missing ones are new, so name every user that
# exists, or its old password no longer matches the Secret.
users_ensure() {
  local user
  local -A password=()
  for user in "${USERS[@]}"; do
    password[$user]="$(user_password "$user")"
    [[ -n "${password[$user]}" ]] || password[$user]="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  done
  for user in "${USERS[@]}"; do printf '%s=%s\n' "$user" "${password[$user]}"; done \
    | kubectl -n "$EX_NAMESPACE" create secret generic "$USERS_SECRET" --from-env-file=/dev/stdin --dry-run=client -o yaml \
    | kubectl label --local -f - "$EX_SELECTOR" -o yaml \
    | kubectl apply -f - >/dev/null
  ex_ok "passwords stored in Secret $EX_NAMESPACE/$USERS_SECRET"
  for user in "$@"; do
    # shellcheck disable=SC2086  # a list of groups
    ex_kc_user_ensure "$(username "$user")" "${password[$user]}" ${USER_GROUPS[$user]}
  done
}

# agent_objects [template-uid...]: the Agent's Substrate objects in its atespace
# (one "<kind> <atespace>/<name>" line each).
agent_objects() { ex_ate_agent_objects "$EX_NAMESPACE" "$AGENT" "$@"; }
