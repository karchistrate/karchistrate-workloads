# shellcheck shell=bash
# ---------------------------------------------------------------------------
# What weekly-run.sh and live-verify.sh share: their clones, and a cluster that is awake,
# reachable and free. Sourced after examples/_lib/oidc.sh.
#
#   die2 / not_now <text>       exit 2 (somebody has to fix it) / exit 75 (try again later)
#   github_repo <checkout>      owner/name of its origin
#   clone <from> <to>           over HTTPS, so it needs no key
#   update <clone> <branch>     to the newest commit of that branch
#   wait_for_cluster            or not_now. Sets AWAKE, the process that keeps the Mac awake:
#                               kill it at the end
# ---------------------------------------------------------------------------
: "${KIND_REMOTE_SSH:=}"
: "${WEEKLY_PAUSE:=20}" # between two tries to reach the Mac or the cluster
AWAKE=""

die2() { printf 'Error: %s\n' "$*" >&2; exit 2; }
not_now() { ex_warn "$*"; exit 75; }

# github_repo <checkout>: owner/name of its origin
github_repo() { git -C "$1" remote get-url origin | sed -nE 's#^(https://|git@)github\.com[:/]([^/]+/[^/]+)$#\2#p' | sed 's/\.git$//'; }

clone() { # <from> <to>: over HTTPS, so it needs no key
  local repo
  [[ ! -d "$2/.git" ]] || return 0
  repo="$(github_repo "$1")"
  [[ -n "$repo" ]] || die2 "the origin of $1 is not on github.com."
  git clone --quiet "https://github.com/$repo.git" "$2"
}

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

wait_for_cluster() {
  if [[ -n "$KIND_REMOTE_SSH" ]]; then
    try ssh "${SSH_OPTIONS[@]}" "$KIND_REMOTE_SSH" true || not_now "cannot reach the kind host with SSH."
    ssh "${SSH_OPTIONS[@]}" "$KIND_REMOTE_SSH" 'command -v caffeinate' >/dev/null || die2 "the kind host has no caffeinate: it can't be kept awake."
    keep_awake 9>&- &
    # shellcheck disable=SC2034  # for the caller
    AWAKE=$!
  fi
  try kubectl --request-timeout=10s get --raw /readyz || not_now "the cluster doesn't answer."
  names_lead_to_cluster || not_now "$EX_OIDC_ISSUER doesn't lead to this cluster (use-cluster.sh status)."
  local user_of_cluster
  user_of_cluster="$("$ROOT/scripts/cluster-lock.sh" status)" || not_now "cannot read the cluster's lock."
  [[ "$user_of_cluster" == free ]] || not_now "the cluster is in use by $user_of_cluster."
}
