#!/usr/bin/env bash
# Tear down example 00-smoke and prove nothing is left. Idempotent.
set -euo pipefail
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=../_lib/guard.sh
source "$LIB/guard.sh"
# shellcheck source=../_lib/tenant.sh
source "$LIB/tenant.sh"
# shellcheck source=../_lib/leftovers.sh
source "$LIB/leftovers.sh"

ex_init "$(dirname "$0")"
ex_guard

# Throwaway Applications of an interrupted verify.sh.
kubectl -n "$EX_ARGOCD_NAMESPACE" delete application -l "$EX_SELECTOR" \
  --ignore-not-found --wait=true --timeout=60s >/dev/null
ex_units_delete
ex_leftovers
