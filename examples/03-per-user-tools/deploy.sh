#!/usr/bin/env bash
# Deploy example 03-per-user-tools: Argo CD syncs the MCP server, its agentgateway
# route and policies, and the Agent, as two units of the tenant `examples`, then two
# throwaway Keycloak users are created. The realm roles and groups are in the tenant's
# document. Idempotent.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_tenant_ready
# The Agent is Healthy only once its golden snapshot exists (a few minutes on first sync).
ex_units_deploy 600

ex_log "Throwaway Keycloak users"
ex_kc_login
users_ensure "${USERS[@]}"
ex_log "Deployed $EX_NAME. Next: $(dirname "$0")/verify.sh"
