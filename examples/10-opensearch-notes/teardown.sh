#!/usr/bin/env bash
# Tear down example 10-opensearch-notes and prove nothing is left. Idempotent.
#
# Order matters (platform ADR 0008 decision 4): a kagent session pins its
# Agent's Substrate actor template and golden tag and keeps a suspended actor,
# and only its creator can delete it. So: the user's sessions first, then the
# Applications, then the user. The index goes after the writer, which would
# otherwise write into it again. kagent's runtime-revision GC (1-minute sweep)
# then deletes the template and tag. Probe objects of an interrupted verify.sh
# go first: the actors run on this WorkerPool.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_kc_login
ex_ate_login
# Tags reference their template by uid: remember the uids before the GC
# deletes the templates, so an orphaned tag still counts as a leftover.
mapfile -t TEMPLATE_UIDS < <(ex_ate_template_uids "$EX_NAMESPACE" "$AGENT")

probe_cleanup || ex_die "could not delete the probe objects of an interrupted verify.sh."

ex_log "Deleting $EX_USER's kagent sessions"
if [[ -n "$(ex_kc_user_id "$EX_USER")" ]]; then
  password="$(user_password)"
  if [[ -z "$password" ]]; then
    # An interrupted teardown lost the Secret: give the user a fresh password.
    password="$(new_password)"
    store_password "$password"
    ex_kc_user_ensure "$EX_USER" "$password" "${EX_USER_GROUPS[@]}"
  fi
  ex_kagent_sessions "$EX_USER" "$password" delete
else
  ex_ok "Keycloak user $EX_USER absent: no sessions to delete"
fi

ex_units_delete
# The platform never deletes a tenant's data by itself, so the index is still there.
index_delete || ex_die "the index $INDEX was not deleted."
ex_ok "index $INDEX deleted"
ex_kc_user_delete "$EX_USER"
kubectl -n "$EX_NAMESPACE" delete secret "$EX_USER_SECRET" --ignore-not-found >/dev/null
ex_ok "Secret $EX_NAMESPACE/$EX_USER_SECRET deleted"

# Out-of-cluster state for ex_leftovers: the index, the user, the Agent's Substrate
# objects, probes, and pods. The platform owns the namespaces
# with their worker pod, and the (then empty) atespace.
ex_extra_leftovers() {
  local status
  status="$(index_status)" || status="no answer"
  [[ "$status" == 404 ]] || echo "opensearch index $INDEX ($status)"
  [[ -z "$(ex_kc_user_id "$EX_USER")" ]] || echo "keycloak user $EX_USER"
  agent_objects "${TEMPLATE_UIDS[@]}" || echo "substrate atespace $EX_NAMESPACE: query failed"
  probe_leftovers
  ex_units_pods | sed 's/^/kubernetes /'
}

ex_log "Waiting for kagent's GC to delete $AGENT's Substrate objects (up to ${EX_TIMEOUT}s)"
deadline=$((SECONDS + EX_TIMEOUT))
while [[ -n "$(ex_extra_leftovers)" ]] && (( SECONDS < deadline )); do sleep 10; done
ex_leftovers
