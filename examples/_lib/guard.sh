# shellcheck shell=bash
# ---------------------------------------------------------------------------
# ex_guard: refuse to run unless kubectl targets an allow-listed kind cluster.
#
# Three checks, all required:
#   1. the current context is in EX_ALLOWED_CONTEXTS (respects KUBECONFIG,
#      e.g. ~/.kube/config-remote);
#   2. every node's providerID starts with kind:// (a renamed EKS context
#      can't pass);
#   3. nobody else holds the cluster's lock (lock.sh).
# Then it reads the platform's settings, if ex_init hasn't (ex_settings).
# ---------------------------------------------------------------------------

# shellcheck source=config.sh
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"
# shellcheck source=lock.sh
source "$(dirname "${BASH_SOURCE[0]}")/lock.sh"

ex_guard() {
  ex_require kubectl jq

  local ctx providers
  ex_context
  ctx="$(kubectl config current-context)"
  providers="$(kubectl get nodes -o json | jq -r '.items[].spec.providerID // ""')" \
    || ex_die "cannot list nodes in context '$ctx'."
  [[ -n "$providers" ]] || ex_die "context '$ctx' has no nodes."
  if grep -qv '^kind://' <<<"$providers"; then
    ex_die "context '$ctx' is not a kind cluster (node providerIDs: $(tr '\n' ' ' <<<"$providers"))."
  fi

  local lease other
  if ! lease="$(ex_lock_read)" || ! other="$(ex_lock_other "$lease")"; then
    ex_die "cannot read the cluster's lock (Lease $EX_ARGOCD_NAMESPACE/$EX_LOCK_NAME)."
  fi
  [[ -z "$other" ]] || ex_die "the cluster is in use by $other. Wait for it (scripts/cluster-lock.sh status). If that is you: export EX_LOCK_HOLDER='<the holder>'."

  ex_settings
  ex_log "Target: kind context '$ctx' (KUBECONFIG=${KUBECONFIG:-~/.kube/config}), domain $EX_DOMAIN"
}
