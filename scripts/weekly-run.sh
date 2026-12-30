#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Once a week, run verify-all.sh against `main` and report failures in one GitHub issue.
# A systemd user timer starts it on the owner's workstation (scripts/weekly/).
#
# Usage:
#   scripts/weekly-run.sh install                  clone both repos, write the systemd units.
#                                                  It prints how to enable the timer
#   scripts/weekly-run.sh run [verify-all option...]   one run, now
#   scripts/weekly-run.sh report <result.json>     report a finished run (again)
# Env (install writes the first two to ~/.config/karchistrate/weekly-run.env, for the timer):
#   KUBECONFIG        the cluster to test
#   KIND_REMOTE_SSH   <user>@<host> of the Mac with the cluster, which is kept awake.
#                     Unset: the cluster is on this machine
#   WEEKLY_REF        what to test instead of main: a branch of this repo
#   WEEKLY_DRY_RUN    1: print the issue, don't post it
#   WEEKLY_DIR        its clones of both repos (~/.local/state/karchistrate/weekly)
# Exit code: 0 all passed; 1 a suite failed; 2 it can't run until somebody fixes something;
#   75 not now (no network, the Mac is off, somebody uses the cluster): the unit tries again;
#   130 stopped.
#
# It uses its own clones, so your checkouts can be on any branch. The logs stay on this
# machine: the issue is public and has only the names of suites, stages and checks
# (scripts/weekly/report.py). A failure opens the issue, or comments on the open one; a later
# run that passes comments too. Closing it is up to you.
# ---------------------------------------------------------------------------
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../examples/_lib/oidc.sh
source "$ROOT/examples/_lib/oidc.sh"
# shellcheck source=run-lib.sh
source "$ROOT/scripts/run-lib.sh"

UNIT=karchistrate-weekly-run
# shellcheck disable=SC2034  # for run-lib.sh
TITLE="The weekly run failed"
: "${WEEKLY_REF:=main}" "${WEEKLY_DRY_RUN:=0}" "${WEEKLY_DIR:=$HOME/.local/state/karchistrate/weekly}"
# shellcheck disable=SC2034  # for run-lib.sh
DRY_RUN="$WEEKLY_DRY_RUN"
WORKLOADS="$WEEKLY_DIR/karchistrate-workloads" PLATFORM="$WEEKLY_DIR/karchistrate-platform"

usage() { sed -n '/^# Usage:/,/^# Env/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
# --- install --------------------------------------------------------------
install_units() {
  local path units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user" config="$HOME/.config/karchistrate" kubeconfig
  ex_require systemctl realpath
  path="$(unit_path kubectl kubectl-ate helm jq yq git gh curl openssl docker ssh python3)"
  # ~/.kube/config is a link that use-cluster.sh moves to another cluster.
  kubeconfig="$(realpath -e "${KUBECONFIG:-$HOME/.kube/config}")" || die2 "no kubeconfig."
  mkdir -p "$WEEKLY_DIR" "$units" "$config"
  clone "$ROOT" "$WORKLOADS"
  clone "$KARCHISTRATE_PLATFORM_DIR" "$PLATFORM"
  update "$WORKLOADS" "$WEEKLY_REF"
  update "$PLATFORM" main
  [[ -x "$WORKLOADS/scripts/weekly-run.sh" ]] || die2 "$WEEKLY_REF has no scripts/weekly-run.sh."
  printf '%s=%s\n' PATH "$path" KUBECONFIG "$kubeconfig" KIND_REMOTE_SSH "$KIND_REMOTE_SSH" >"$config/weekly-run.env"
  cp "$ROOT/scripts/weekly/$UNIT".{service,timer} "$units/"
  systemctl --user daemon-reload
  [[ -n "$KIND_REMOTE_SSH" ]] || ex_warn "KIND_REMOTE_SSH is not set: the machine with the cluster is not kept awake."
  ex_log "Installed for $kubeconfig. The timer is not enabled by this script:"
  printf '  systemctl --user enable --now %s.timer    # every week\n  systemctl --user start --no-block %s      # one run, now\n' "$UNIT" "$UNIT" >&2
}

# --- run ------------------------------------------------------------------
CHILD=""
# shellcheck disable=SC2329  # called by the traps
finish() { [[ -z "$AWAKE" ]] || kill "$AWAKE" 2>/dev/null || true; }

run() { # [verify-all option...]
  local rc=0 dir
  trap finish EXIT
  trap '[[ -n "$CHILD" ]] || exit 130; kill -TERM "$CHILD" 2>/dev/null || true' INT TERM

  wait_for_cluster
  # A test of a branch (live-verify.sh) that ended badly: back to main first.
  if [[ -n "$(kubectl -n "$EX_ARGOCD_NAMESPACE" get application "$EX_ROOT_APP" -o json | jq -r --arg key "$EX_PIN_ANNOTATION" '.metadata.annotations[$key] // ""')" ]]; then
    "$ROOT/scripts/live-verify.sh" restore 9>&- || not_now "Argo CD could not be put back to main."
  fi

  dir="${XDG_STATE_HOME:-$HOME/.local/state}/karchistrate/verify-all/weekly-$(date -u +%Y-%m-%dT%H%M%SZ)"
  # 9 is the lock of `run`: a child that outlives us must not keep it.
  "$ROOT/scripts/verify-all.sh" --output "$dir" "$@" 9>&- & CHILD=$!
  # A signal ends `wait` early: wait again, because verify-all.sh tears its example down.
  while :; do
    rc=0; wait "$CHILD" || rc=$?
    kill -0 "$CHILD" 2>/dev/null || break
  done
  CHILD=""

  case "$rc" in
    0 | 1) report "$dir/result.json" || { ex_warn "could not post the result. Again: $0 report $dir/result.json"; rc=1; } ;;
    2) # Somebody may have taken the lock since.
       [[ "$("$ROOT/scripts/cluster-lock.sh" status)" == free ]] || not_now "somebody else was faster."
       report_no_start || ex_warn "could not post that the run didn't start." ;;
  esac
  exit "$rc"
}

case "${1:-}" in
  install) (( $# == 1 )) || usage; install_units ;;
  report) (( $# == 2 )) && [[ -f "$2" ]] || usage; report "$2" ;;
  run)
    shift
    [[ -d "$WORKLOADS/.git" && -d "$PLATFORM/.git" ]] || die2 "no clones in $WEEKLY_DIR: run $0 install first."
    exec 9>"$WEEKLY_DIR/lock"
    flock -n 9 || not_now "another weekly run is under way."
    update "$WORKLOADS" "$WEEKLY_REF"
    update "$PLATFORM" main
    [[ -x "$WORKLOADS/scripts/weekly-run.sh" ]] || die2 "$WEEKLY_REF has no scripts/weekly-run.sh."
    # This file may just have changed, so the new one goes on.
    KARCHISTRATE_PLATFORM_DIR="$PLATFORM" exec "$WORKLOADS/scripts/weekly-run.sh" _run "$@" ;;
  _run) shift; run "$@" ;;
  *) usage ;;
esac
