#!/usr/bin/env bash
# Verify example 10-opensearch-notes. Positive: Argo CD owns everything, and the agent answers with a
# random code that only the index has, and names the note. Negative: the MCP server's account can't
# write, an account without the grant can't read, an agent of another namespace isn't let in, and the
# agent's sandbox can't reach OpenSearch. The negative checks don't use the model. Each run starts one
# new session; teardown.sh deletes them all.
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
  ex_unit_has "$DATA_UNIT" deployments.apps "$WRITER" \
    && ex_unit_has "$DATA_UNIT" deployments.apps "$SERVER" \
    && ex_unit_has "$DATA_UNIT" httproutes.gateway.networking.k8s.io "$SERVER-actors" \
    && ex_unit_has "$DATA_UNIT" agentgatewaypolicies.agentgateway.dev "$SERVER-actors" \
    && ex_unit_has "$EX_NAME" remotemcpservers.api.kagent.dev "$AGENT-$AUDIENCE" \
    && ex_unit_has "$EX_NAME" agents.api.kagent.dev "$AGENT"
}
agent_ready() {
  [[ "$(kubectl -n "$EX_NAMESPACE" get agents.api.kagent.dev "$AGENT" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == "True" ]]
}
agent_answers() {
  ex_kagent_invoke "$AGENT_REF" "$EX_USER" "$password" "$QUESTION" >"$TMP/reply" || { cat "$TMP/reply" >&2; return 1; }
  sed 's/^/    /' "$TMP/reply" >&2
  [[ "$(head -1 "$TMP/reply")" == *TASK_STATE_COMPLETED* ]]
}
says() { grep -qF -- "$1" "$TMP/reply"; }
# The session's actor, not a shared account, is the caller the server logged.
agent_is_the_caller() {
  local sessions callers id
  sessions="$(ex_kagent_sessions "$EX_USER" "$password" list "$AGENT_REF")" || return 1
  # By position in the log, not by time: the cluster's clock can differ from this machine's.
  callers="$(server_calls | jq -rs --argjson n "$CALLS_BEFORE" '.[$n:][] | .caller')"
  while read -r id _; do
    [[ -n "$id" ]] || continue
    if grep -qxF "actor/$EX_NAMESPACE/session-${id,,}" <<<"$callers"; then
      echo "    search_notes called by actor/$EX_NAMESPACE/session-${id,,}" >&2
      return 0
    fi
  done <<<"$sessions"
  echo "    no session of $EX_USER among the callers: ${callers:-none}" >&2
  return 1
}

ex_log "Positive checks"
check "both Applications are Synced/Healthy in project $EX_ARGOCD_PROJECT" ex_units_synced
check "the programs, the route, its policy and the Agent are tracked by their Applications" all_tracked
check "Agent $AGENT_REF is Ready (golden snapshot taken)" agent_ready
CODE="$(new_code)" || ex_die "without the code nothing can be compared. Is $DATA_NAMESPACE/$WRITER running?"
CALLS_BEFORE="$(server_calls | wc -l)"
ex_log "$QUESTION"
check "the agent answers" agent_answers
check "its answer has the code, which only the index has" says "$CODE"
check "it names the note as its source" says "$CODE_NOTE"
check "the server saw the agent's own identity (its session's actor)" agent_is_the_caller

opensearch_checks
gateway_checks

if (( failures )); then ex_die "$failures check(s) failed."; fi
ex_log "All checks passed."
