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
# ---------------------------------------------------------------------------

# shellcheck source=config.sh
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"
# shellcheck source=lock.sh
source "$(dirname "${BASH_SOURCE[0]}")/lock.sh"

ex_guard() {
  ex_require kubectl jq

  local ctx allowed ok=0
  ctx="$(kubectl config current-context 2>/dev/null)" || ex_die "no current kube context (KUBECONFIG=${KUBECONFIG:-~/.kube/config})."
  for allowed in $EX_ALLOWED_CONTEXTS; do
    [[ "$ctx" == "$allowed" ]] && ok=1
  done
  (( ok )) || ex_die "kube context '$ctx' is not in EX_ALLOWED_CONTEXTS ($EX_ALLOWED_CONTEXTS). Examples run on kind only."

  local providers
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

  ex_log "Target: kind context '$ctx' (KUBECONFIG=${KUBECONFIG:-~/.kube/config})"
}
