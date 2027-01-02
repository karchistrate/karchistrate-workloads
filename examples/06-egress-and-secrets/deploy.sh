#!/usr/bin/env bash
# Deploy example 06-egress-and-secrets: get a throwaway token from the outside site
# and store it in the tenant's vault, let Argo CD sync the EgressPolicy and the Agent,
# as a unit of the tenant `examples`, then create a throwaway Keycloak user to call the
# agent. Idempotent; a token with less than a day left is replaced.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_tenant_ready
[[ "$(kubectl auth can-i get "secrets/$SITE_SECRET" -n "$EX_NAMESPACE" \
  --as system:serviceaccount:ate-system:k8s-credential-provider 2>/dev/null)" == yes ]] \
  || ex_die "Substrate's credential provider may not read Secret $EX_NAMESPACE/$SITE_SECRET. The platform grants it for every entry of secrets in the tenant's document."

# Before the Application: kagent grants nothing from an EgressPolicy whose Secret is missing.
ex_log "Throwaway credential for $SITE_URL"
site_token_ensure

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
