# shellcheck shell=bash
# ---------------------------------------------------------------------------
# What weekly-run.sh, fresh-run.sh and live-verify.sh share: their clones, the GitHub issue, and
# a cluster that is awake, reachable and free. Sourced after examples/_lib/oidc.sh.
#
#   die2 / not_now <text>       exit 2 (somebody has to fix it) / exit 75 (try again later)
#   github_repo <checkout>      owner/name of its origin
#   clone <from> <to>           over HTTPS, so it needs no key
#   update <clone> <branch>     to the newest commit of that branch
#   unit_path <tool>...         the PATH that a systemd unit needs for them
#   report <result.json>        post it to the issue $TITLE (DRY_RUN=1: print it)
#   report_no_start             the same for a run that couldn't start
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

# unit_path <tool>...: a unit doesn't get the PATH of a login shell.
unit_path() {
  local tool dir path=""
  for tool in "$@"; do
    ex_require "$tool"
    dir="$(dirname "$(command -v "$tool")")"
    [[ ":$path:" == *":$dir:"* ]] || path="$path${path:+:}$dir"
  done
  printf '%s:/usr/bin:/bin\n' "$path"
}

# --- the issue ------------------------------------------------------------
# post_issue <failed|passed> <text file>: opens the issue $TITLE, or comments on the open one.
post_issue() {
  local repo number
  repo="$(github_repo "$ROOT")"
  if [[ "${DRY_RUN:-0}" == 1 ]]; then ex_log "Would post to $repo ($1):"; cat "$2" >&2; return 0; fi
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
  python3 "$ROOT/scripts/weekly/report.py" "$1" "$ROOT" "$KARCHISTRATE_PLATFORM_DIR" >"$text" || { rm -f "$text"; return 1; }
  if [[ "$(jq -r .result "$1")" == passed ]]; then state=passed
  else printf '\nThe logs are on the machine that ran it. Later runs are in the comments.\n' >>"$text"; fi
  post_issue "$state" "$text" || { rm -f "$text"; return 1; }
  rm -f "$text"
}

report_no_start() {
  local text rc=0
  text="$(mktemp)"
  echo "The weekly run could not start, so nothing was tested. The reason is in the log of the machine that runs it." >"$text"
  post_issue failed "$text" || rc=1
  rm -f "$text"
  return "$rc"
}

# --- the cluster ----------------------------------------------------------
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
  (ex_settings) || not_now "the platform's settings can't be read."
  ex_settings
  names_lead_to_cluster || not_now "$EX_OIDC_ISSUER doesn't lead to this cluster (use-cluster.sh status)."
  local user_of_cluster
  user_of_cluster="$("$ROOT/scripts/cluster-lock.sh" status)" || not_now "cannot read the cluster's lock."
  [[ "$user_of_cluster" == free ]] || not_now "the cluster is in use by $user_of_cluster."
}
