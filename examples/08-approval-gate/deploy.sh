#!/usr/bin/env bash
# Deploy example 08-approval-gate: two throwaway Keycloak users, ntfy's passwords, then two
# units of the tenant `examples`: the gate with the tool server, the WorkflowTemplate and
# ntfy, and the Agent. Idempotent.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_tenant_ready
# Without the policies, the tool server's right to create a workflow would be a right to approve.
for policy in submit decide results; do
  kubectl get validatingadmissionpolicybindings.admissionregistration.k8s.io "$GATE_POLICY-$policy" >/dev/null 2>&1 \
    || ex_die "admission policy $GATE_POLICY-$policy is missing. The platform makes it for the \`gate\` in the tenant's document."
done
ex_kc_login
ex_log "Throwaway Keycloak users"
users_ensure

ntfy_secrets_ensure
# The Agent is Healthy only once its golden snapshot exists (a few minutes on first sync).
ex_units_deploy 600
ex_log "Deployed $EX_NAME. Next: $(dirname "$0")/verify.sh"
