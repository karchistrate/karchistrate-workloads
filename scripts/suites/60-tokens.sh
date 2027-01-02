#!/usr/bin/env bash
# Suite tokens: agentgateway, OpenSearch, Polaris, Spark Connect and RustFS take only the tokens that are meant for
# them, a tenant's program gets no role of the platform, and people keep their own rights through an agent
# (karchistrate-platform docs/adr/0020). The platform's own script does it, and leaves nothing behind.
# It doesn't wait for 11 minutes until tokens expire: that is `token-test.sh session`, by hand.
set -euo pipefail
# shellcheck source=../../examples/_lib/guard.sh
source "$(dirname "$0")/../../examples/_lib/guard.sh"
ex_guard
ex_require python3
"$(ex_platform_script scripts/staging/token-test.sh)" check
