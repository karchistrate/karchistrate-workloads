#!/usr/bin/env bash
# Deploy example 05-edge-exposure: Argo CD syncs the MCP server with its edge route and
# the outside users' Keycloak client, and the Agent, as two units of the tenant
# `examples`, then two throwaway Keycloak users are created. The Agent's edge route is the
# platform's, and the realm role and its group are in the tenant's document. Idempotent.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_tenant_ready
kubectl -n kagent-system get httproutes.gateway.networking.k8s.io "$AGENT_ROUTE" >/dev/null 2>&1 \
  || ex_die "the platform's route to $AGENT_REF is missing (karchistrate-platform kagent/manifests/edge-agents.yaml)."
# The Agent is Healthy only once its golden snapshot exists (a few minutes on first sync).
ex_units_deploy 600

ex_log "The client that outside users sign in with"
ex_kc_login
ex_kc_client_reconciled "$CLIENT" "$ROLE"
ex_log "Two throwaway users"
users_ensure "${USERS[@]}"
ex_log "Deployed $EX_NAME. Next: $(dirname "$0")/verify.sh"
