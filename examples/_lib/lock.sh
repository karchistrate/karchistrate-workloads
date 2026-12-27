# shellcheck shell=bash
# ---------------------------------------------------------------------------
# One user of the cluster at a time: a Lease that a session or a run of
# scripts/verify-all.sh holds. ex_guard refuses every example script while
# somebody else holds it. Taking it is optional: without a Lease nothing changes.
#
#   ex_lock_read                    the Lease as JSON, empty if there is none;
#                                   fails if the cluster doesn't answer
#   ex_lock_other <lease-json>      who else holds it: "<holder> until <time>",
#                                   empty if it is free, expired or ours
#   ex_lock_take <holder> <seconds> take it, or take over an expired one. 1: refused
#                                   or no answer, with the reason on stderr
#   ex_lock_renew                   0: still ours, 1: no answer, 2: no longer ours
#   ex_lock_release                 give it back if it is ours. The Lease stays, without a holder
#
# Every write carries the resourceVersion that was read, so of two that write at
# once only one succeeds.
#   EX_LOCK_HOLDER   who we are (set by ex_lock_take; export it for child scripts)
#   EX_LOCK_NAME     live-checks, in namespace EX_ARGOCD_NAMESPACE
# ---------------------------------------------------------------------------

# shellcheck source=config.sh
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

: "${EX_LOCK_NAME:=live-checks}"
: "${EX_LOCK_HOLDER:=}"

_ex_lock_kubectl() { kubectl -n "$EX_ARGOCD_NAMESPACE" --request-timeout=20s "$@"; }

ex_lock_read() { _ex_lock_kubectl get lease "$EX_LOCK_NAME" --ignore-not-found -o json; }

ex_lock_other() {
  [[ -n "$1" ]] || return 0
  jq -r --arg me "$EX_LOCK_HOLDER" '.spec | select((.holderIdentity // "") != "" and .holderIdentity != $me)
    | ((.renewTime | sub("\\.[0-9]+"; "") | fromdate) + .leaseDurationSeconds) as $until | select($until > now)
    | "\(.holderIdentity) until \($until | todate)"' <<<"$1"
}

# _ex_lock_write <current lease or empty> <holder or empty> <seconds>
_ex_lock_write() {
  local verb=create
  [[ -z "$1" ]] || verb=replace
  jq -n --argjson current "${1:-null}" --arg name "$EX_LOCK_NAME" --arg holder "$2" --argjson seconds "$3" '
    (now | strftime("%Y-%m-%dT%H:%M:%S.000000Z")) as $now
    | {apiVersion: "coordination.k8s.io/v1", kind: "Lease",
       metadata: ({name: $name} + if $current then {resourceVersion: $current.metadata.resourceVersion} else {} end),
       spec: ({leaseDurationSeconds: $seconds, renewTime: $now,
               acquireTime: (if $current.spec.holderIdentity == $holder then $current.spec.acquireTime else $now end)}
              + if $holder == "" then {} else {holderIdentity: $holder} end)}' \
    | _ex_lock_kubectl "$verb" -f - >/dev/null
}

ex_lock_take() {
  local current other
  EX_LOCK_HOLDER="$1"
  current="$(ex_lock_read)" || { ex_warn "cannot read Lease $EX_ARGOCD_NAMESPACE/$EX_LOCK_NAME."; return 1; }
  other="$(ex_lock_other "$current")" || return 1
  [[ -z "$other" ]] || { ex_warn "the cluster is in use by $other."; return 1; }
  _ex_lock_write "$current" "$1" "$2" || { ex_warn "could not take the lock (somebody else was faster?)."; return 1; }
}

ex_lock_renew() {
  local current
  current="$(ex_lock_read)" || return 1
  [[ -n "$current" && "$(jq -r '.spec.holderIdentity // ""' <<<"$current")" == "$EX_LOCK_HOLDER" ]] || return 2
  _ex_lock_write "$current" "$EX_LOCK_HOLDER" "$(jq .spec.leaseDurationSeconds <<<"$current")" || return 1
}

ex_lock_release() {
  local current
  current="$(ex_lock_read)" || return 1
  [[ -n "$current" && "$(jq -r '.spec.holderIdentity // ""' <<<"$current")" == "$EX_LOCK_HOLDER" ]] || return 0
  _ex_lock_write "$current" "" 1
}
