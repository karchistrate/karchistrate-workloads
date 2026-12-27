#!/usr/bin/env bash
# Suite kafka-smoke: the platform's oauth-smoke-test.sh. A client on this machine gets a
# Keycloak token, then writes and reads topic app-events through kgateway. Needs Docker.
set -euo pipefail
# shellcheck source=../../examples/_lib/guard.sh
source "$(dirname "$0")/../../examples/_lib/guard.sh"
# shellcheck source=../../examples/_lib/oidc.sh
source "$(dirname "$0")/../../examples/_lib/oidc.sh"
ex_guard
ex_require docker curl openssl

# The test maps every name to one address, so ask where Keycloak's leads: the kind host,
# on this machine or another one.
GATEWAY_IP="$(_ex_oidc_curl -o /dev/null -w '%{remote_ip}' "$EX_OIDC_ISSUER")" \
  || ex_die "cannot reach $EX_OIDC_ISSUER."
export GATEWAY_IP
"$(ex_platform_script infrastructure/environments/kind/kafka/oauth-smoke-test.sh)"
ex_ok "messages written and read with a Keycloak token through $GATEWAY_IP"
