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
# Env (install writes the first two to ~/.config/archistrate/weekly-run.env, for the timer):
#   KUBECONFIG        the cluster to test
#   KIND_REMOTE_SSH   <user>@<host> of the Mac with the cluster, which is kept awake.
#                     Unset: the cluster is on this machine
#   WEEKLY_REF        what to test instead of main: a branch of this repo
#   WEEKLY_DRY_RUN    1: print the issue, don't post it
#   WEEKLY_DIR        its clones of both repos (~/.local/state/archistrate/weekly)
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

UNIT=archistrate-weekly-run
TITLE="The weekly run failed"
: "${WEEKLY_REF:=main}" "${WEEKLY_DRY_RUN:=0}" "${WEEKLY_DIR:=$HOME/.local/state/archistrate/weekly}" "${KIND_REMOTE_SSH:=}"
: "${WEEKLY_PAUSE:=20}" # between two tries to reach the Mac or the cluster
WORKLOADS="$WEEKLY_DIR/archistrate-workloads" PLATFORM="$WEEKLY_DIR/archistrate-platform"

usage() { sed -n '/^# Usage:/,/^# Env/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
die2() { printf 'Error: %s\n' "$*" >&2; exit 2; }
not_now() { ex_warn "$*"; exit 75; }

# github_repo <checkout>: owner/name of its origin
github_repo() { git -C "$1" remote get-url origin | sed -nE 's#^(https://|git@)github\.com[:/]([^/]+/[^/]+)$#\2#p' | sed 's/\.git$//'; }

# --- install --------------------------------------------------------------
clone() { # <from> <to>: over HTTPS, so it needs no key
  local repo
  [[ ! -d "$2/.git" ]] || return 0
  repo="$(github_repo "$1")"
  [[ -n "$repo" ]] || die2 "the origin of $1 is not on github.com."
  git clone --quiet "https://github.com/$repo.git" "$2"
}

install_units() {
  local tool dir path="" units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user" config="$HOME/.config/archistrate" kubeconfig
  ex_require systemctl realpath
  # A unit doesn't get the PATH of a login shell.
  for tool in kubectl kubectl-ate jq yq git gh curl openssl docker ssh python3; do
    ex_require "$tool"
    dir="$(dirname "$(command -v "$tool")")"
    [[ ":$path:" == *":$dir:"* ]] || path="$path${path:+:}$dir"
  done
  # ~/.kube/config is a link that use-cluster.sh moves to another cluster.
  kubeconfig="$(realpath -e "${KUBECONFIG:-$HOME/.kube/config}")" || die2 "no kubeconfig."
  mkdir -p "$WEEKLY_DIR" "$units" "$config"
  clone "$ROOT" "$WORKLOADS"
  clone "$ARCHISTRATE_PLATFORM_DIR" "$PLATFORM"
  update "$WORKLOADS" "$WEEKLY_REF"
  update "$PLATFORM" main
  [[ -x "$WORKLOADS/scripts/weekly-run.sh" ]] || die2 "$WEEKLY_REF has no scripts/weekly-run.sh."
  printf '%s=%s\n' PATH "$path:/usr/bin:/bin" KUBECONFIG "$kubeconfig" KIND_REMOTE_SSH "$KIND_REMOTE_SSH" >"$config/weekly-run.env"
  cp "$ROOT/scripts/weekly/$UNIT".{service,timer} "$units/"
  systemctl --user daemon-reload
  [[ -n "$KIND_REMOTE_SSH" ]] || ex_warn "KIND_REMOTE_SSH is not set: the machine with the cluster is not kept awake."
  ex_log "Installed for $kubeconfig. The timer is not enabled by this script:"
  printf '  systemctl --user enable --now %s.timer    # every week\n  systemctl --user start --no-block %s      # one run, now\n' "$UNIT" "$UNIT" >&2
}

# --- the issue ------------------------------------------------------------
# post <failed|passed> <text file>: opens the issue, or comments on the open one.
post() {
  local repo number
  repo="$(github_repo "$ROOT")"
  if [[ "$WEEKLY_DRY_RUN" == 1 ]]; then ex_log "Would post to $repo ($1):"; cat "$2" >&2; return 0; fi
  # Only our own: on a public repo anybody can open an issue with this title.
  number="$(gh issue list -R "$repo" --state open --author @me --limit 200 --json number,title \
    | jq -r --arg title "$TITLE" '[.[] | select(.title == $title) | .number] | min // empty')" || return 1
  if [[ -n "$number" ]]; then gh issue comment "$number" -R "$repo" --body-file "$2"
  elif [[ "$1" == failed ]]; then gh issue create -R "$repo" --title "$TITLE" --body-file "$2"
  fi
}

report() { # <result.json>
  local text state=failed
  text="$(mktemp)"
  python3 "$ROOT/scripts/weekly/report.py" "$1" "$ROOT" "$ARCHISTRATE_PLATFORM_DIR" >"$text" || { rm -f "$text"; return 1; }
  if [[ "$(jq -r .result "$1")" == passed ]]; then state=passed
  else printf '\nThe logs are on the machine that ran it. Later runs are in the comments.\n' >>"$text"; fi
  post "$state" "$text" || { rm -f "$text"; return 1; }
  rm -f "$text"
}

report_no_start() {
  local text rc=0
  text="$(mktemp)"
  echo "The weekly run could not start, so nothing was tested. The reason is in the log of the machine that runs it." >"$text"
  post failed "$text" || rc=1
  rm -f "$text"
  return "$rc"
}

# --- run ------------------------------------------------------------------
update() { # <clone> <ref>
  git -C "$1" fetch --quiet --prune origin || not_now "cannot fetch $1."
  git -C "$1" checkout --quiet --force --detach "origin/$2" || die2 "no branch $2 in $1."
  git -C "$1" clean -fdq
}

# keep_awake: until it is killed. `caffeinate` ends with its connection, also if this machine
# crashes, and nobody else's is touched. -t: in case the Mac never learns that we are gone.
keep_awake() {
  local connection=""
  trap '[[ -z "$connection" ]] || kill "$connection" 2>/dev/null; exit 0' TERM
  while :; do
    ssh -tt "${SSH_OPTIONS[@]}" "$KIND_REMOTE_SSH" 'exec caffeinate -i -s -t 14400' </dev/null >/dev/null 2>&1 & connection=$!
    wait "$connection" || true
    sleep "$WEEKLY_PAUSE" & wait $! # the network was gone: again
  done
}
SSH_OPTIONS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

# try <what>...: up to 10 times. A Mac that sleeps needs a moment to answer.
try() {
  local i
  for i in {1..10}; do
    ! "$@" >/dev/null 2>&1 || return 0
    (( i == 10 )) || sleep "$WEEKLY_PAUSE"
  done
  return 1
}

# The suites reach the cluster through names, and use-cluster.sh can point those at another one.
names_lead_to_cluster() {
  local server host
  server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' | sed -E 's#^https?://##; s#[:/].*##')"
  [[ "$server" != 0.0.0.0 ]] || server=127.0.0.1
  host="$(sed -E 's#^https?://##; s#[:/].*##' <<<"$EX_OIDC_ISSUER")"
  [[ "$(getent ahostsv4 "$host" | awk 'NR == 1 {print $1}')" == "$(getent ahostsv4 "$server" | awk 'NR == 1 {print $1}')" ]]
}

CHILD="" AWAKE=""
# shellcheck disable=SC2329  # called by the traps
finish() { [[ -z "$AWAKE" ]] || kill "$AWAKE" 2>/dev/null || true; }

run() { # [verify-all option...]
  local rc=0 dir user_of_cluster
  trap finish EXIT
  trap '[[ -n "$CHILD" ]] || exit 130; kill -TERM "$CHILD" 2>/dev/null || true' INT TERM

  if [[ -n "$KIND_REMOTE_SSH" ]]; then
    try ssh "${SSH_OPTIONS[@]}" "$KIND_REMOTE_SSH" true || not_now "cannot reach the kind host with SSH."
    ssh "${SSH_OPTIONS[@]}" "$KIND_REMOTE_SSH" 'command -v caffeinate' >/dev/null || die2 "the kind host has no caffeinate: it can't be kept awake."
    keep_awake 9>&- & AWAKE=$!
  fi
  try kubectl --request-timeout=10s get --raw /readyz || not_now "the cluster doesn't answer."
  names_lead_to_cluster || not_now "$EX_OIDC_ISSUER doesn't lead to this cluster (use-cluster.sh status)."
  user_of_cluster="$("$ROOT/scripts/cluster-lock.sh" status)" || not_now "cannot read the cluster's lock."
  [[ "$user_of_cluster" == free ]] || not_now "the cluster is in use by $user_of_cluster."

  dir="${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/verify-all/weekly-$(date -u +%Y-%m-%dT%H%M%SZ)"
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
    ARCHISTRATE_PLATFORM_DIR="$PLATFORM" exec "$WORKLOADS/scripts/weekly-run.sh" _run "$@" ;;
  _run) shift; run "$@" ;;
  *) usage ;;
esac
