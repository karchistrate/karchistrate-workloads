#!/usr/bin/env bash
# Each check must fail when what it guards is broken: a leaked token, a site that
# answers, a scan that found nothing because it didn't work, a wider egress policy.
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export EX_DOMAIN=platform.example.test # no cluster to ask (_lib/config.sh)
# shellcheck source=../lib.sh
source "$DIR/lib.sh"
# shellcheck source=../checks.sh
source "$DIR/checks.sh"

jwt() { printf '%s.%s.%s' "$(printf '{"alg":"HS256"}' | base64 -w0 | tr -d '=')" "$(printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '=')" c2lnbmF0dXJl; }
NOW="$(date +%s)"
TOKEN="$(jwt "{\"firstName\":\"Avéry\",\"lastName\":\"Scott\",\"exp\":$((NOW + 3600))}")"
DECOY="$(new_decoy)"

passes() { local d="$1"; shift; "$@" 2>/dev/null || { echo "  FAIL $d" >&2; exit 1; }; echo "  ok   $d"; }
fails() { local d="$1"; shift; ! "$@" 2>/dev/null || { echo "  FAIL $d" >&2; exit 1; }; echo "  ok   $d"; }
file() { cat >"$TMP/$1"; }

passes "a claim outside ASCII is decoded" test "$(token_claim "$TOKEN" firstName)" = "Avéry"
passes "a valid token has time left" test "$(token_seconds_left "$TOKEN")" -gt 3500
passes "a missing token counts as expired" test "$(token_seconds_left "")" -lt 0

file scan <<<"SCAN $(sha256 "$DECOY")"$'\n'"SCAN $(sha256 other)"$'\n'"SCAN done"
passes "a scan with only the decoy is clean" scan_clean "$TMP/scan" "$DECOY"
fails "a scan that missed a decoy isn't" scan_clean "$TMP/scan" "$DECOY" "${DECOY}file"
file scan <<<"SCAN $(sha256 "$DECOY")"
fails "nor is one that didn't finish" scan_clean "$TMP/scan" "$DECOY"
file scan <<<"SCAN $(sha256 "$DECOY")"$'\n'"SCAN $(sha256 "$TOKEN")"$'\n'"SCAN done"
fails "nor is one that found the token" scan_clean "$TMP/scan" "$DECOY"
file reply <<<"Output: \`SCAN $(sha256 "$DECOY")\` and SCAN done."
scan_lines "$TMP/reply" >"$TMP/scan"
passes "a model's formatting around the lines doesn't matter" scan_clean "$TMP/scan" "$DECOY"

file log <<<"PROBE placeholder 200 hello"
passes "a log without the token passes" no_token_in "$TMP/log" "PROBE placeholder 200"
fails "an unexpected log doesn't" no_token_in "$TMP/log" "something else"
file log <<<"authorization: ${TOKEN##*.}"
fails "a log with only the token's signature doesn't" no_token_in "$TMP/log"
file log </dev/null
fails "an empty log doesn't" no_token_in "$TMP/log"

{ printf 'PROBE %s 000 curl: (6) Could not resolve host\n' "${UNGRANTED[@]:1}"
  echo "PROBE ${UNGRANTED[0]} 403 actor egress policy denied"; } | file granted
passes "all requests blocked" all_blocked
sed -i 's/^PROBE ip-http 000 .*/PROBE ip-http 301 moved/' "$TMP/granted"
fails "one that answers fails the check" all_blocked
sed -i '/^PROBE ip-http /d' "$TMP/granted"
fails "so does one that never ran" all_blocked
sed 's/^PROBE [a-z-]* /&403 Forbidden by example.com #/' "$TMP/granted" >"$TMP/x"; mv "$TMP/x" "$TMP/granted"
fails "a 403 from anyone but the gateway means the request got out" all_blocked

SITE='PROBE no-header 401 {"message":"Access Token is required"}'
file other <<<"$SITE"$'\n''PROBE placeholder 403 actor egress policy denied'
passes "the credential is refused by the gateway" credential_refused "$TMP/other"
file other <<<"$SITE"$'\n''PROBE placeholder 401 {"message":"Invalid/Expired Token!"}'
fails "a refusal by the site means the call reached it" credential_refused "$TMP/other"
file other <<<'PROBE placeholder 403 actor egress policy denied'
fails "a sandbox that can't reach the site at all proves nothing" credential_refused "$TMP/other"

# The EgressPolicy as the chart platform-agent makes it from the values. No cluster to ask.
# shellcheck disable=SC2329  # egress_policy calls it
egress_policy_object() {
  T="$EX_TENANT" yq -o=json '.platform-agent.egress[0] | {"spec": {"destinations": [{"origin": .origin, "authentication": {
    "header": .header // "Authorization", "prefix": .prefix // "Bearer ",
    "secretKeyRef": {"name": strenv(T) + "-" + .secret, "key": .key}}}]}}' "$DIR/deploy/envs/kind/values.yaml"
}
RULES="$(egress_policy)"
passes "the policy names the Secret that deploy.sh fills" test \
  "$(jq -r '.rules[0].https.effects.replaceHeaders[0].credentialUri' <<<"$RULES")" = "ate-secret://k8s.io/default/$EX_NAMESPACE/$SITE_SECRET/token"
passes "and the site the token is for" test "$(jq -c '[.rules[].https.hostnames[]]' <<<"$RULES")" = "[\"$SITE_HOST\"]"
# shellcheck disable=SC2329  # the checks call it
model_host() { echo api.anthropic.com; } # no cluster to ask
with() { jq -c "$1" <<<"$RULES" >"$TMP/policy"; policy_grants_only_site "$TMP/policy" "$RULES"; }
passes "the Agent's policy may add its model and in-cluster origins" with \
  '.rules += [{https: {hostnames: ["api.anthropic.com"]}}, {http: {hostnames: ["kagent-controller.kagent-system.svc.cluster.local"]}}]'
fails "but not another provider's" with '.rules += [{https: {hostnames: ["api.openai.com"]}}]'
fails "nor another outside site" with '.rules += [{tlsPassthrough: {hostnames: ["example.com"]}}]'
fails "and its rule for the site must be the probe's" with 'del(.rules[0].https.effects)'

HEADER='[ex-06 -> ex-06/account-agent] TASK_STATE_COMPLETED'
file answer <<<"$HEADER"
passes "an empty answer from Claude is recognized" claude_gave_no_answer "$TMP/answer"
file answer <<<"$HEADER"$'\n\n  '
passes "also with blank lines" claude_gave_no_answer "$TMP/answer"
file answer <<<"$HEADER"$'\n'"SCAN $(sha256 "$TOKEN")"
fails "an answer with a result isn't empty" claude_gave_no_answer "$TMP/answer"
file answer <<<"$HEADER"$'\n'"I can't run this."
fails "nor is one in words" claude_gave_no_answer "$TMP/answer"
file answer <<<"${HEADER/COMPLETED/FAILED}"
fails "a failed turn isn't an answer" claude_gave_no_answer "$TMP/answer"
file answer </dev/null
fails "nor is no output at all" claude_gave_no_answer "$TMP/answer"
file answer <<<"$HEADER"
# shellcheck disable=SC2329  # the checks call it
model_host() { echo api.openai.com; }
fails "an empty answer from another model still counts as a failure" claude_gave_no_answer "$TMP/answer"
model_host() { return 1; }
fails "and so does one from an unknown model" claude_gave_no_answer "$TMP/answer"
