#!/usr/bin/env bash
# Deploy example 10-opensearch-notes: Argo CD syncs the program that writes the notes and the MCP
# server that searches them, then the Agent, as two units of the tenant `examples`. Then a
# throwaway Keycloak user is created to call the agent. Idempotent.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_tenant_ready
# The writer is Healthy only once its notes are in OpenSearch, and the Agent only once its golden
# snapshot exists (a few minutes on first sync).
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
