#!/usr/bin/env bash
# Deploy example 00-smoke: one ConfigMap synced by Argo CD. Idempotent.
set -euo pipefail
LIB="$(cd "$(dirname "$0")/../_lib" && pwd)"
# shellcheck source=../_lib/guard.sh
source "$LIB/guard.sh"
# shellcheck source=../_lib/tenant.sh
source "$LIB/tenant.sh"

ex_init "$(dirname "$0")"
ex_guard
ex_tenant_ready
ex_units_deploy
ex_log "Deployed $EX_NAME. Next: $(dirname "$0")/verify.sh"
