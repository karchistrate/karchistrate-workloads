#!/usr/bin/env bash
# Tear down example 05-edge-exposure and prove nothing is left. Idempotent.
#
# Order matters (platform ADR 0008 decision 4): a kagent session pins its Agent's
# Substrate actor template and golden tag and keeps a suspended actor, and only its
# creator can delete it. So: the users' sessions first, then the Applications (with the
# edge route, which goes before its policy: reverse sync waves, and the client), then the
# users. The realm role and its group stay: they are the tenant's. kagent's runtime-revision GC (1-minute sweep) then
# deletes the template and tag.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_kc_login
ex_ate_login
# Tags reference their template by uid: remember the uids before the GC
# deletes the templates, so an orphaned tag still counts as a leftover.
mapfile -t TEMPLATE_UIDS < <(ex_ate_template_uids "$EX_NAMESPACE" "$AGENT")

# An interrupted teardown may have lost the Secret or the group. Every user that still
# exists gets the stored (or a new) password; deleting sessions needs no role.
existing=()
for user in "${USERS[@]}"; do
  if [[ -n "$(ex_kc_user_id "$(username "$user")")" ]]; then
    existing+=("$user")
    USER_GROUPS[$user]=""
  else
    ex_ok "Keycloak user $(username "$user") absent: no sessions to delete"
  fi
done
if (( ${#existing[@]} )); then users_ensure "${existing[@]}"; fi
for user in "${existing[@]}"; do
  ex_log "Deleting $(username "$user")'s kagent sessions"
  ex_kagent_sessions "$(username "$user")" "$(user_password "$user")" delete
done

ex_units_delete
for user in "${USERS[@]}"; do ex_kc_user_delete "$(username "$user")"; done
kubectl -n "$EX_NAMESPACE" delete secret "$USERS_SECRET" --ignore-not-found >/dev/null
ex_ok "Secret $EX_NAMESPACE/$USERS_SECRET deleted"
kubectl -n "$EX_NAMESPACE" delete pod probe-pod --ignore-not-found >/dev/null

# Out-of-cluster state for ex_leftovers: the client, the users, the Agent's
# Substrate objects, and pods. The platform owns the namespaces with their worker pod, and the
# (then empty) atespace.
ex_extra_leftovers() {
  local user
  [[ -z "$(ex_kc_client_id "$CLIENT")" ]] || echo "keycloak client $CLIENT"
  for user in "${USERS[@]}"; do
    [[ -z "$(ex_kc_user_id "$(username "$user")")" ]] || echo "keycloak user $(username "$user")"
  done
  agent_objects "${TEMPLATE_UIDS[@]}" || echo "substrate atespace $EX_NAMESPACE: query failed"
  ex_units_pods | sed 's/^/kubernetes /'
}

ex_log "Waiting for kagent's GC to delete $AGENT's Substrate objects (up to ${EX_TIMEOUT}s)"
deadline=$((SECONDS + EX_TIMEOUT))
while [[ -n "$(ex_extra_leftovers)" ]] && (( SECONDS < deadline )); do sleep 10; done
ex_leftovers
