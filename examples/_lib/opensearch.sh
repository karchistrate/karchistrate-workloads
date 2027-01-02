# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Ask the platform's OpenSearch something, as a given account. There is no route to it from outside of
# the cluster, so curl runs in its own pod. That says what an account may do, not who can connect:
# the network isn't tested this way.
#
#   ex_os <account> <method> <path> [<JSON body>]
#                        prints the HTTP status in the first line, and then the answer. Exit 1 if there is
#                        no answer. <account>:
#                          <namespace>/<ServiceAccount>   with a token like the one its pods get
#                          admin                          the cluster's administrator. Only to clean up
#   ex_os_status <account> <method> <path> [<JSON body>]   only the status
#
# What is secret goes through stdin, never into a command line.
# ---------------------------------------------------------------------------

# shellcheck source=config.sh
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

# _ex_os_login <account>: a line of curl's configuration.
_ex_os_login() {
  local login
  if [[ "$1" == admin ]]; then
    login="$(kubectl -n opensearch get secret opensearch-admin-credentials -o json \
      | jq -r '.data | "\(.username | @base64d):\(.password | @base64d)"')" || return 1
    LOGIN="$login" jq -rn '"user = \(env.LOGIN | @json)"'
  else
    login="$(kubectl -n "${1%%/*}" create token "${1#*/}" --audience opensearch --duration 10m)" || return 1
    LOGIN="$login" jq -rn '"header = \("Authorization: Bearer \(env.LOGIN)" | @json)"'
  fi
}

ex_os() {
  local login answer
  login="$(_ex_os_login "$1")" || { echo "    no login for OpenSearch as $1" >&2; return 1; }
  answer="$({ printf '%s\n' "$login"; jq -rn --arg method "$2" --arg url "https://localhost:9200/$3" --arg body "${4:-}" '
      "request = \($method | @json)", "url = \($url | @json)", "write-out = \("\n%{http_code}" | @json)",
      if $body == "" then empty else "header = \("Content-Type: application/json" | @json)", "data = \($body | @json)" end'; } \
    | kubectl -n opensearch exec -i svc/opensearch -c opensearch -- curl -sSk --max-time 30 -K -)" || return 1
  printf '%s\n%s\n' "${answer##*$'\n'}" "${answer%$'\n'*}"
}

ex_os_status() {
  local answer
  answer="$(ex_os "$@")" || return 1
  printf '%s\n' "${answer%%$'\n'*}"
}
