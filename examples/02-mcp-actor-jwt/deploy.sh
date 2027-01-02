#!/usr/bin/env bash
# Deploy example 02-mcp-actor-jwt: Argo CD syncs the MCP server, its agentgateway
# route and policies, and the Agent, as two units of the tenant `examples`,
# then a throwaway Keycloak user is created to call the agent. Idempotent.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_tenant_ready
# The Agent is Healthy only once its golden snapshot exists (a few minutes on first sync).
ex_units_deploy 600

ex_log "Throwaway Keycloak user $EX_USER (groups: ${EX_USER_GROUPS[*]})"
ex_kc_login
password="$(user_password)"
if [[ -z "$password" ]]; then
  password="$(new_password)"
  store_password "$password"
  ex_ok "random password stored in Secret $EX_NAMESPACE/$EX_USER_SECRET"
fi
ex_kc_user_ensure "$EX_USER" "$password" "${EX_USER_GROUPS[@]}"
ex_log "Deployed $EX_NAME. Next: $(dirname "$0")/verify.sh"
