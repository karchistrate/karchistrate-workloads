#!/usr/bin/env bash
# Reserve the cluster for one session, so that no other session and no
# scripts/verify-all.sh changes it meanwhile. The lock is the Lease
# argocd/live-checks (examples/_lib/lock.sh).
#
# Usage:
#   scripts/cluster-lock.sh status
#   scripts/cluster-lock.sh take "<who, for example: K.8 verify>" [hours]   default: 4 hours
#   scripts/cluster-lock.sh release
#
# `take` prints `export EX_LOCK_HOLDER=...`. Run that line in your shell: the example
# scripts and verify-all.sh know you by it, and refuse everybody else. A lock that
# nobody releases expires.
set -euo pipefail
# shellcheck source=../examples/_lib/guard.sh
source "$(dirname "$0")/../examples/_lib/guard.sh"

usage() { sed -n '/^# Usage:/,/ release$/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

case "${1:-}" in
  status)
    (( $# == 1 )) || usage
    ex_require kubectl jq
    lease="$(ex_lock_read)" || ex_die "cannot read the lock."
    EX_LOCK_HOLDER="" # name the holder also when it is us
    other="$(ex_lock_other "$lease")"
    echo "${other:-free}"
    ;;
  take)
    (( $# == 2 || $# == 3 )) && [[ -n "$2" && "${3:-4}" =~ ^[1-9][0-9]?$ ]] || usage
    ex_guard
    # Not only the name: a second session with the same one must not pass for the first.
    ex_lock_take "$2 ($(id -un)@$(uname -n), $(od -An -N3 -tx1 /dev/urandom | tr -d ' \n'))" "$(( ${3:-4} * 3600 ))" || exit 1
    printf 'export EX_LOCK_HOLDER=%q\n' "$EX_LOCK_HOLDER"
    ;;
  release)
    (( $# == 1 )) || usage
    [[ -n "$EX_LOCK_HOLDER" ]] || ex_die "EX_LOCK_HOLDER is not set: run this in the shell of the session that took the lock."
    ex_guard
    ex_lock_release || ex_die "could not release the lock; it expires by itself."
    ex_ok "released"
    ;;
  *) usage ;;
esac
