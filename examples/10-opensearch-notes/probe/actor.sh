# shellcheck shell=sh
# Runs inside a probe actor's sandbox (../probe.sh; busybox sh + curl). It calls the notes' MCP
# server through agentgateway, and then OpenSearch itself, the way a misbehaving agent runtime would.
# The Authorization value is a placeholder, replaced by Substrate's egress gateway with this actor's
# JWT. Prints one line per request: PROBE <name> <HTTP status> <answer or curl error>
session=""
ask() { # <name> <curl arguments...>
  name="$1"; shift
  status="$(curl -sS -m 20 -D /tmp/head -o /tmp/body -w '%{http_code}' -H 'Authorization: Bearer placeholder' "$@" 2>/tmp/error)"
  [ -s /tmp/error ] && : >/tmp/body
  echo "PROBE $name $status $(cat /tmp/error /tmp/body | sed -e '/^event:/d' -e 's/^data: //' | tr -d '\r\n')"
}
rpc() { # <name> <method> <params>
  ask "$1" "$GATEWAY_URL" ${session:+-H "Mcp-Session-Id: $session"} \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -H 'MCP-Protocol-Version: 2025-06-18' -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}"
}
rpc initialize initialize \
  '{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"probe","version":"1"}}'
session="$(sed -n 's/^mcp-session-id: *//Ip' /tmp/head | tr -d '\r')"
rpc tools-list tools/list '{}'
rpc search tools/call '{"name":"search_notes","arguments":{"query":"locker code"}}'
ask opensearch -k "$OPENSEARCH_URL/ex-10-notes/_search"
echo "PROBE done"
# Keep the actor running, so its logs stay readable until the probe is deleted.
sleep 600
