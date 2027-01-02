#!/usr/bin/env bash
# Verify example 02-mcp-actor-jwt. Positive: Argo CD owns everything, the agent
# answers from the MCP server's data, and the server saw the agent's own actor
# identity. Negative: the write tool is refused at the gateway, and so are an
# actor of another atespace, a wrong audience, a missing token, and every way
# around the gateway. The negative checks use probe actors (probe.sh), not the
# model. Each run starts one new session; teardown.sh deletes them all.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
password="$(user_password)"
[[ -n "$password" ]] || ex_die "Secret $EX_NAMESPACE/$EX_USER_SECRET not found: run $(dirname "$0")/deploy.sh first."
ex_ate_login

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# An interrupted run must not leave probe objects behind.
trap 'probe_cleanup; exit 130' INT TERM

# shellcheck source=checks.sh
source "$EX_DIR/checks.sh"

all_tracked() {
  ex_unit_has "$SERVER_UNIT" deployments.apps "$SERVER" \
    && ex_unit_has "$SERVER_UNIT" networkpolicies.networking.k8s.io "$SERVER" \
    && ex_unit_has "$SERVER_UNIT" httproutes.gateway.networking.k8s.io "$SERVER-actors" \
    && ex_unit_has "$SERVER_UNIT" agentgatewaypolicies.agentgateway.dev "$SERVER-actors" \
    && ex_unit_has "$SERVER_UNIT" agentgatewaypolicies.agentgateway.dev "$SERVER-tools" \
    && ex_unit_has "$EX_NAME" remotemcpservers.api.kagent.dev "$AGENT-$AUDIENCE" \
    && ex_unit_has "$EX_NAME" agents.api.kagent.dev "$AGENT"
}
agent_ready() {
  [[ "$(kubectl -n "$EX_NAMESPACE" get agents.api.kagent.dev "$AGENT" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == "True" ]]
}
agent_reads() {
  ex_kagent_invoke "$AGENT_REF" "$EX_USER" "$password" \
    "Which pod does the notebook live in? Look it up in the notes." >"$TMP/reply" || { cat "$TMP/reply" >&2; return 1; }
  sed 's/^/    /' "$TMP/reply" >&2
  [[ "$(head -1 "$TMP/reply")" == *TASK_STATE_COMPLETED* ]] && grep -qF "$(server_pod)" "$TMP/reply"
}
# The session's actor, not a shared account, is the caller the server logged.
agent_is_the_caller() {
  local sessions callers id
  sessions="$(ex_kagent_sessions "$EX_USER" "$password" list "$AGENT_REF")" || return 1
  # By position in the log, not by time: the cluster's clock can differ from this machine's.
  callers="$(server_calls | jq -rs --argjson n "$CALLS_BEFORE" '.[$n:][] | select(.tool == "list_notes") | .caller')"
  while read -r id _; do
    [[ -n "$id" ]] || continue
    if grep -qxF "actor/$EX_NAMESPACE/session-${id,,}" <<<"$callers"; then
      echo "    list_notes called by actor/$EX_NAMESPACE/session-${id,,}" >&2
      return 0
    fi
  done <<<"$sessions"
  echo "    no session of $EX_USER among the callers: ${callers:-none}" >&2
  return 1
}

ex_log "Positive checks"
check "both Applications are Synced/Healthy in project $EX_ARGOCD_PROJECT" ex_units_synced
check "the server, its route, policies and the Agent are tracked by their Applications" all_tracked
check "agentgateway accepted the route, both backends and both policies" gateway_accepted
check "Agent $AGENT_REF is Ready (golden snapshot taken)" agent_ready
CALLS_BEFORE="$(server_calls | wc -l)"
check "the agent answers with a fact only the MCP server knows" agent_reads
check "the server saw the agent's own identity (its session's actor)" agent_is_the_caller

gateway_checks

if (( failures )); then ex_die "$failures check(s) failed."; fi
ex_log "All checks passed."
