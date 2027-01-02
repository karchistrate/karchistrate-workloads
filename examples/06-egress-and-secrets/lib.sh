# shellcheck shell=bash
# shellcheck disable=SC2034  # settings read by deploy.sh, verify.sh, teardown.sh and probe.sh
# Shared by deploy.sh, verify.sh and teardown.sh of example 06-egress-and-secrets.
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
ex_require base64 curl jq sha256sum yq

AGENT="account-agent"
AGENT_REF="$EX_NAMESPACE/$AGENT"
EGRESS_POLICY="$AGENT-dummyjson"
# model_host: where the platform's shared model is, which kagent grants on its own. The platform's setting models.default decides.
model_host() {
  local provider
  provider="$(kubectl -n kagent get modelconfigs.api.kagent.dev shared-default -o jsonpath='{.spec.provider}')" || return 1
  case "$provider" in
    Anthropic) echo api.anthropic.com ;;
    OpenAI) echo api.openai.com ;;
    *) echo "    unknown provider of ModelConfig kagent/shared-default: $provider" >&2; return 1 ;;
  esac
}
# curl 8.24.0 (amd64 + arm64): the probe actors and the plain probe pod.
CURL_IMAGE="docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c"

# The throwaway Keycloak user (group kagent-users only) and the Secret, in the
# example namespace, that holds its random password. Not synced by Argo CD:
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

# shellcheck source=site.sh
source "$EX_DIR/site.sh"
# shellcheck source=probe.sh
source "$EX_DIR/probe.sh"
