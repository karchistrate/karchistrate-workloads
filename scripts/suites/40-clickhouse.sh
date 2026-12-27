#!/usr/bin/env bash
# Suite clickhouse: the platform's scripts/clickhouse/check.sh with every flag except
# --failover, which stops servers of the shared cluster.
set -euo pipefail
# shellcheck source=../../examples/_lib/guard.sh
source "$(dirname "$0")/../../examples/_lib/guard.sh"
ex_guard
check="$(ex_platform_script scripts/clickhouse/check.sh)"
exec "$check" --kafka --grant --backup --grafana --lake --routes
