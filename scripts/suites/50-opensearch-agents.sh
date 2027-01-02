#!/usr/bin/env bash
# Suite opensearch-agents: the platform's agents opensearch-rag-agent (searches with its own identity)
# and opensearch-obo-agent (searches as the user who asks) answer from a document in the knowledge
# base rag-platform, and name it as their source. The document has a part number and an address that
# are new in every run, so no model can guess them.
#
# It writes the document into the index, not into Kafka's topic rag-documents: Kafka would keep it. The
# index's pipeline adds the embedding, with OpenAI's key. At the end the document, the sessions and the
# user are deleted. The next run deletes what a killed one left.
set -euo pipefail
LIB="$(cd "$(dirname "$0")/../../examples/_lib" && pwd)"
# shellcheck source=../../examples/_lib/guard.sh
source "$LIB/guard.sh"
# shellcheck source=../../examples/_lib/keycloak.sh
source "$LIB/keycloak.sh"
# shellcheck source=../../examples/_lib/kagent.sh
source "$LIB/kagent.sh"
ex_guard
ex_require curl od

export EX_NAME=opensearch-agents # the user's last name
ASKER=verify-opensearch-agents
SOURCE=verify-opensearch-agents # the document's field `source`: what is deleted goes by it
INDEX=rag-platform
random() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }
PASSWORD="$(random 24)"
PART="QF-$(random 4)"
ADDRESS="https://docs.example.com/quillfen/$(random 4)"
QUESTION="Which part number does the spare lamp of the Quillfen lighthouse have? Name the document that says so as your source."

failures=0
# The name first: only that is published (scripts/weekly/report.py).
check() {
  local description="$1"; shift
  if "$@"; then ex_ok "$description"; else printf '  FAIL %s\n' "$description" >&2; failures=$((failures + 1)); fi
}

# --- the document -----------------------------------------------------------
# os <method> <path> <body>: OpenSearch's answer, as its administrator, from inside its pod (there is no
# route to it). Fails on an HTTP error. curl reads everything from stdin, so the password is in no command line.
LOGIN="$(kubectl -n opensearch get secret opensearch-admin-credentials -o json \
  | jq -r '.data | "\(.username | @base64d):\(.password | @base64d)"')" || ex_die "cannot read OpenSearch's credentials. Is the product opensearch deployed?"
os() {
  local answer rc=0
  answer="$(LOGIN="$LOGIN" jq -rn --arg method "$1" --arg url "https://localhost:9200/$2" --arg body "$3" '
      "user = \(env.LOGIN | @json)", "request = \($method | @json)", "url = \($url | @json)",
      "header = \("Content-Type: application/json" | @json)", "data = \($body | @json)"' \
    | kubectl -n opensearch exec -i svc/opensearch -c opensearch -- curl -sSk --fail-with-body --max-time 90 -K -)" || rc=$?
  (( rc == 0 )) || printf '    %s %s: %s\n' "$1" "$2" "${answer:0:500}" >&2
  printf '%s\n' "$answer"
  return "$rc"
}
OURS="$(jq -cn --arg source "$SOURCE" '{query: {term: {source: $source}}}')"
load_document() {
  local document
  document="$(jq -cn --arg source "$SOURCE" --arg uri "$ADDRESS" --arg part "$PART" '{
    document_id: $source, chunk_id: "\($source)-0", chunk_index: 0, source: $source, uri: $uri, content_type: "text/plain",
    title: "Quillfen lighthouse: spare parts",
    content: "The Quillfen lighthouse keeps one spare lamp in the store room. The part number of the spare lamp is \($part)."}')"
  os PUT "$INDEX/_doc/$SOURCE-0?refresh=true" "$document" >/dev/null
}
delete_document() {
  os POST "$INDEX/_delete_by_query?refresh=true&conflicts=proceed&ignore_unavailable=true" "$OURS" >/dev/null
}
document_gone() {
  local answer
  delete_document && answer="$(os POST "$INDEX/_count" "$OURS")" && jq -e '.count == 0' >/dev/null <<<"$answer"
}

# --- the user and the questions ---------------------------------------------
# The sessions first: only their user can delete them. If that fails the user stays, for the next run.
user_gone() {
  local left
  ex_kagent_sessions "$ASKER" "$PASSWORD" delete && left="$(ex_kagent_sessions "$ASKER" "$PASSWORD" list)" && [[ -z "$left" ]] \
    && ex_kc_user_delete "$ASKER" && left="$(ex_kc_user_id "$ASKER")" && [[ -z "$left" ]]
}
agent_ready() {
  [[ "$(kubectl -n kagent get agents.api.kagent.dev "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == True ]]
}
# ask <agent>: the reply is in $TMP/<agent>
ask() {
  local rc=0
  ex_kagent_invoke "kagent/$1" "$ASKER" "$PASSWORD" "$QUESTION" >"$TMP/$1" || rc=$?
  sed 's/^/    /' "$TMP/$1" >&2
  (( rc == 0 )) && [[ "$(head -1 "$TMP/$1")" == *TASK_STATE_COMPLETED* ]]
}
says() { grep -qF -- "$2" "$TMP/$1"; }

TMP="$(mktemp -d)"
LOADED=0 HAS_USER=0
# shellcheck disable=SC2329  # called by the trap
cleanup() {
  (( ! LOADED )) || delete_document || ex_warn "the document with source=$SOURCE is still in $INDEX."
  (( ! HAS_USER )) || user_gone || ex_warn "Keycloak user $ASKER or a session of it is still there."
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

ex_log "A document in $INDEX, and a user who may read it"
check "opensearch-rag-agent is Ready" agent_ready opensearch-rag-agent
check "opensearch-obo-agent is Ready" agent_ready opensearch-obo-agent
LOADED=1
check "a document is written into the knowledge base" load_document
# Without them the agents can only fail, and every answer costs money.
(( ! failures )) || ex_die "$failures check(s) failed, so the agents are not asked."
ex_kc_login
HAS_USER=1
ex_kc_user_ensure "$ASKER" "$PASSWORD" kagent-users opensearch-rag-readers

ex_log "$QUESTION"
check "opensearch-rag-agent answers" ask opensearch-rag-agent
check "opensearch-rag-agent's answer has what only the document says" says opensearch-rag-agent "$PART"
check "opensearch-rag-agent names the document as its source" says opensearch-rag-agent "$ADDRESS"
check "opensearch-obo-agent answers" ask opensearch-obo-agent
check "opensearch-obo-agent's answer has what only the document says" says opensearch-obo-agent "$PART"
check "opensearch-obo-agent names the document as its source" says opensearch-obo-agent "$ADDRESS"

ex_log "Nothing is left"
check "the document is deleted" document_gone
LOADED=0
check "the sessions and the user are deleted" user_gone
HAS_USER=0

if (( failures )); then ex_die "$failures check(s) failed."; fi
ex_log "All checks passed."
