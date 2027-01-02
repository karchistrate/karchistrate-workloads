#!/usr/bin/env bash
# Tear down example 09-private-repo and prove nothing is left. Idempotent.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
# The unit first: Argo CD needs no repo to delete it, but the tenant's project has to be there.
ex_units_delete
ex_log "Deleting Argo CD's credential and the Git server"
argo delete secret "$CREDENTIAL" --ignore-not-found >/dev/null
argo get configmap "$CERTIFICATES" -o json | jq -e --arg host "$GIT_HOST" '.data[$host]' >/dev/null \
  && argo patch configmap "$CERTIFICATES" --type merge -p "$(jq -n --arg host "$GIT_HOST" '{data: {($host): null}}')" >/dev/null
kubectl delete namespace "$GIT_NAMESPACE" --ignore-not-found --timeout=120s >/dev/null
ex_ok "$CREDENTIAL, the certificate of $GIT_HOST and namespace $GIT_NAMESPACE are gone"
ex_leftovers
