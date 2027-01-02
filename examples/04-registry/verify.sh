#!/usr/bin/env bash
# Verify example 04-registry. Positive: the entries are published, and an agent
# that knows nothing about them finds them through the read-only registry MCP
# server, as itself. Negative: a reader can't publish, an actor can't publish,
# and other atespaces, callers without a token and direct calls are refused.
# Needs no publisher sign-in. Each run starts one new session; teardown.sh
# deletes them all.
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
  ex_unit_has "$EX_NAME" remotemcpservers.api.kagent.dev "$AGENT-agentregistry" && ex_unit_has "$EX_NAME" agents.api.kagent.dev "$AGENT"
}

ex_log "Argo CD"
check "Application $EX_APP is Synced/Healthy in project $EX_ARGOCD_PROJECT" ex_units_synced
check "the Agent and its MCP server are tracked by $EX_APP" all_tracked

registry_checks

if (( failures )); then ex_die "$failures check(s) failed."; fi
ex_log "All checks passed."
