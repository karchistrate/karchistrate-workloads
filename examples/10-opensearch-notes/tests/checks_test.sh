#!/usr/bin/env bash
# The names have to agree in the tenant's document, the two units and the scripts: with a wrong one, the
# example fails only on a cluster. And each check must fail when what it guards is broken.
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export EX_DOMAIN=platform.example.test # no cluster to ask (_lib/config.sh)
# shellcheck source=../lib.sh
source "$DIR/lib.sh"
# shellcheck source=../checks.sh
source "$DIR/checks.sh"

passes() { local d="$1"; shift; "$@" 2>/dev/null || { echo "  FAIL $d" >&2; exit 1; }; echo "  ok   $d"; }
fails() { local d="$1"; shift; ! "$@" 2>/dev/null || { echo "  FAIL $d" >&2; exit 1; }; echo "  ok   $d"; }
same() { [[ -n "$2" && "$2" == "$3" ]] || { echo "  FAIL $1: '$2' != '$3'" >&2; exit 1; }; echo "  ok   $1"; }

# --- the names --------------------------------------------------------------
data() { yq -r "$1" "$DIR/../$DATA_UNIT/deploy/envs/kind/values.yaml"; }
agent() { yq -r ".platform-agent$1" "$DIR/deploy/envs/kind/values.yaml"; }
grant() { yq -r ".spec.grants.$1" "$DIR/../_tenants/kind/$EX_TENANT/tenant.yaml"; }

same "only the writer may write" "$(grant 'opensearch.readWrite | join(" ")')" "$DATA_NAMESPACE/$(data .platform-app.name)"
same "only the MCP server may read" "$(grant 'opensearch.read | join(" ")')" "$DATA_NAMESPACE/$(data .platform-mcp.name)"
same "the scripts know both programs" "$WRITER $SERVER" "$(data '.platform-app.name + " " + .platform-mcp.name')"
same "the index is the one that the writer makes" "$INDEX" "$(data '.platform-app.opensearch.indices[0].name')"
same "writes into" "$INDEX" "$(data .platform-app.env.NOTES_INDEX)"
same "and the MCP server searches" "$INDEX" "$(data .platform-mcp.env.NOTES_INDEX)"
pattern="$(grant 'opensearch.indexPatterns[0]')"
# shellcheck disable=SC2053  # a pattern
passes "the tenant may have it: $pattern" test "${INDEX#"${pattern%\*}"}" != "$INDEX"
same "the agent's server is the one that the gateway has" "$(agent '.mcpServers[0].server')" "$(data .platform-mcp.publicName)"
same "whose address the probes use" "${GATEWAY_URL##*/}" "$(data .platform-mcp.publicName)"
same "it lets in the agent's namespace" "$(data '.platform-mcp.callers[].namespace')" "$EX_NAMESPACE"
same "with the tool that the agent has" "$(data '.platform-mcp.callers[0].tools | join(" ")')" "$(agent '.mcpServers[0].tools | join(" ")')"
same "the scripts know the agent" "$AGENT" "$(agent .name)"
same "its namespace has only agents" "$(grant "namespaces.names[] | select(.name == \"$EX_NAMESPACE\") | .runs[0]")" agents
same "one note has the code" "$(data '.platform-app.files["/etc/notes/notes.json"]' | jq -r '.[] | select(.text | contains("{code}")) | .id')" "$CODE_NOTE"
fails "and the agent's definition doesn't name it, so an answer proves a search" grep -q "$CODE_NOTE" "$DIR/deploy/envs/kind/values.yaml"

# --- OpenSearch's answers ---------------------------------------------------
CODE=4f1c-09ae
# kubectl, as the checks use it. FAKE_STATUS and FAKE_BODY: OpenSearch's answer. What it was asked goes to $TMP/asked.
# shellcheck disable=SC2329  # the checks call it
kubectl() {
  case "$*" in
    *"create token"*) echo "token-of-${*: -5:1}" ;;
    *"get secret opensearch-admin-credentials"*) jq -n '{data: {username: ("admin" | @base64), password: ("pass\"word" | @base64)}}' ;;
    *"exec -i svc/opensearch"*) cat >"$TMP/asked"; printf '%s\n%s' "$FAKE_BODY" "$FAKE_STATUS" ;;
    *" logs "*) cat "$TMP/log" ;;
    *) echo "unexpected: kubectl $*" >&2; return 1 ;;
  esac
}
FAKE_STATUS=200 FAKE_BODY="{\"_source\":{\"text\":\"the code $CODE\"}}"
passes "a note with the code was read" reader_reads
passes "with a token, which isn't in a command line" grep -qF 'header = "Authorization: Bearer token-of-' "$TMP/asked"
FAKE_BODY='{"_source":{"text":"the code 0000-0000"}}'
fails "one with an old code wasn't" reader_reads
fails "an account that may write isn't refused" reader_writes_nothing
fails "nor is one that may read" others_read_nothing
FAKE_STATUS=403 FAKE_BODY='{"status":403}'
fails "a refused read is no read" reader_reads
passes "403 everywhere is refused" reader_writes_nothing
passes "for the others, too" others_read_nothing
FAKE_STATUS=401 FAKE_BODY=Unauthorized
fails "401 isn't: OpenSearch didn't know the account" reader_writes_nothing
FAKE_STATUS=404
passes "an index that is gone counts as deleted" index_delete
passes "the administrator's password is quoted for curl" grep -qxF 'user = "admin:pass\"word"' "$TMP/asked"
FAKE_STATUS=403
fails "one that can't be deleted doesn't" index_delete

log() { jq -nc "$1" >>"$TMP/log"; }
: >"$TMP/log"
fails "a writer that hasn't written has no code" new_code
log '{message: "notes written", code: "0000-0000"}'
log "{message: \"notes written\", code: \"$CODE\"}"
same "the code is the one of its last start" "$(new_code)" "$CODE"
: >"$TMP/log"
fails "a log without calls proves nothing about the token" token_stays_at_gateway
log '{message: "tool call", token_received: false}'
passes "a call without a token does" token_stays_at_gateway
log '{message: "tool call", token_received: true}'
fails "one with a token fails the check" token_stays_at_gateway

# --- the probes' answers ----------------------------------------------------
tools() { jq -nc --args '{result: {tools: ($ARGS.positional | map({name: .}))}}' "$@"; }
found() { jq -nc --arg text "$1" '{result: {content: [{type: "text", $text}]}}'; }
cat >"$TMP/allowed" <<<"PROBE tools-list 200 $(tools search_notes)
PROBE search 200 $(found "[$CODE_NOTE] The locker"$'\n'"Its code is $CODE.")
PROBE opensearch 000 curl: (6) Could not resolve host: opensearch.opensearch.svc.cluster.local"
passes "one tool is listed" only_search_listed
passes "the search finds the note" search_allowed
passes "OpenSearch can't be reached" opensearch_out_of_reach
cat >"$TMP/allowed" <<<"PROBE tools-list 200 $(tools search_notes delete_notes)
PROBE search 200 $(found "No note has any of these words.")
PROBE opensearch 401 Unauthorized"
fails "two tools are one too many" only_search_listed
fails "an empty search isn't enough" search_allowed
fails "an answer from OpenSearch means that it can be reached" opensearch_out_of_reach
printf 'PROBE %s 403 authorization failed\n' initialize tools-list search >"$TMP/other"
passes "403 for every request is refused" refused_everywhere "$TMP/other" 403
sed -i '/^PROBE search/d' "$TMP/other"
fails "a request that never ran isn't" refused_everywhere "$TMP/other" 403
