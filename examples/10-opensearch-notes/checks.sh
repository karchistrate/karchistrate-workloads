# shellcheck shell=bash
# ---------------------------------------------------------------------------
# The checks of verify.sh that need no model and no person: what each account may do in OpenSearch,
# and which agents agentgateway lets in. Sourced after lib.sh, with TMP set to a private directory,
# and CODE to what new_code says before the first check.
# ---------------------------------------------------------------------------

failures=0
check() {
  local description="$1"; shift
  if "$@"; then ex_ok "$description"; else printf '  FAIL %s\n' "$description" >&2; failures=$((failures + 1)); fi
}

# --- OpenSearch -------------------------------------------------------------
# new_code: what the writer wrote into $CODE_NOTE at its last start. It says so in its log.
new_code() {
  local value
  value="$(kubectl -n "$DATA_NAMESPACE" logs "deployment/$WRITER" --tail=-1 \
    | jq -rR 'fromjson? | select(.message == "notes written") | .code' | tail -n 1)" || return 1
  [[ "$value" =~ ^[0-9a-f]{4}-[0-9a-f]{4}$ ]] || { echo "    the writer's log has no code: '$value'" >&2; return 1; }
  printf '%s\n' "$value"
}
# The account of the MCP server reads the note, with the code of this run.
reader_reads() {
  local answer
  answer="$(ex_os "$DATA_NAMESPACE/$SERVER" GET "$INDEX/_doc/$CODE_NOTE")" || return 1
  [[ "${answer%%$'\n'*}" == 200 ]] && grep -qF -- "$CODE" <<<"$answer"
}
# refused <account> <method> <path> [<body>]: 403, so OpenSearch knows who asks, and says no.
refused() {
  local status
  status="$(ex_os_status "$@")" || return 1
  printf '    %s %s as %s: %s\n' "$2" "$3" "$1" "$status" >&2
  [[ "$status" == 403 ]]
}
reader_writes_nothing() {
  local account="$DATA_NAMESPACE/$SERVER" note='{"title": "forged", "text": "forged"}' rc=0
  refused "$account" PUT "$INDEX/_doc/forged" "$note" || rc=1
  refused "$account" PUT "$INDEX/_doc/$CODE_NOTE" "$note" || rc=1
  refused "$account" DELETE "$INDEX/_doc/$CODE_NOTE" || rc=1
  refused "$account" PUT ex-10-other || rc=1
  refused "$account" DELETE "$INDEX" || rc=1
  return "$rc"
}
# An account of the same namespace, and one of the agent's: neither is in the tenant's document.
others_read_nothing() {
  local account rc=0
  for account in "$DATA_NAMESPACE/default" "$EX_NAMESPACE/default"; do
    refused "$account" GET "$INDEX/_search" || rc=1
  done
  return "$rc"
}
opensearch_checks() {
  ex_log "What each account may do in OpenSearch"
  check "the MCP server's account reads the notes" reader_reads
  check "it can't write, change or delete anything (403)" reader_writes_nothing
  check "an account without the grant can't read the index (403)" others_read_nothing
}

# --- agentgateway -----------------------------------------------------------
# One JSON line for each search that reached the server: .caller .token_received .found
server_calls() {
  kubectl -n "$DATA_NAMESPACE" logs "deployment/$SERVER" --tail=-1 | jq -cR 'fromjson? | select(.message == "tool call")'
}
# answer <file> <request>: "<status> <answer>" of a probe's request, also shown.
answer() {
  local line
  line="$(sed -n "s/^PROBE $2 //p" "$1")"
  printf '    %s: %s\n' "$2" "${line:-no answer}" | cut -c1-200 >&2
  printf '%s\n' "$line"
}
only_search_listed() {
  local line; line="$(answer "$TMP/allowed" tools-list)"
  [[ "${line%% *}" == 200 && "$(jq -c '[.result.tools[].name]' <<<"${line#* }")" == '["search_notes"]' ]]
}
search_allowed() {
  local line; line="$(answer "$TMP/allowed" search)"
  [[ "${line%% *}" == 200 && "$(jq -r '.result.content[0].text' <<<"${line#* }")" == *"[$CODE_NOTE]"*"$CODE"* ]]
}
opensearch_out_of_reach() {
  local line; line="$(answer "$TMP/allowed" opensearch)"
  grep -qE '^000 .*Could not resolve host' <<<"$line"
}
refused_everywhere() { # <file> <status>
  local request line rc=0
  for request in initialize tools-list search; do
    line="$(answer "$1" "$request")"
    [[ "${line%% *}" == "$2" ]] || rc=1
  done
  return "$rc"
}
# Over the pod's whole life. At least one call, or the log proves nothing.
token_stays_at_gateway() {
  jq -se 'length > 0 and all(.token_received == false)' >/dev/null <<<"$(server_calls)"
}
probe_to() { probe_actor "$1" "$2" "$3" >"$TMP/$1"; }

gateway_checks() {
  ex_log "An actor of namespace $EX_NAMESPACE, without the Agent's definition"
  check "the probe ran with a genuine actor JWT" probe_to allowed "$EX_NAMESPACE" "$AUDIENCE"
  check "it sees one tool, search_notes" only_search_listed
  check "its search finds the note with the code" search_allowed
  check "OpenSearch itself is out of the sandbox's reach" opensearch_out_of_reach
  check "the token stays at the gateway; the server gets only the subject" token_stays_at_gateway

  ex_log "An actor of another namespace"
  check "the probe ran as an actor of $PROBE_OTHER_ATESPACE" probe_to other-atespace "$PROBE_OTHER_ATESPACE" "$AUDIENCE"
  check "agentgateway refuses it (403)" refused_everywhere "$TMP/other-atespace" 403
}
