#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Test a branch on the live kind cluster before it is merged: the suites of the paths it
# changes (scripts/live-verify/*.map). The result is the commit status `live-verify`.
#
# Usage:
#   scripts/live-verify.sh suites <platform|workloads> [<commit>]   which suites test it, and
#                                       what they can't. Default: HEAD of that checkout. Changes nothing
#   scripts/live-verify.sh run <platform|workloads> <commit>   one test, now. Posts nothing
#   scripts/live-verify.sh poll         the oldest open request on GitHub, if there is one
#   scripts/live-verify.sh restore      put Argo CD back to main after a test that ended badly
#   scripts/live-verify.sh install      clone both repos, write the systemd units.
#                                       It prints how to enable the timer
# Env: KUBECONFIG and KIND_REMOTE_SSH as for weekly-run.sh, whose settings the units use
#   LIVE_DRY_RUN      1: poll prints the status instead of posting it
#   LIVE_DIR          its clones of both repos (~/.local/state/karchistrate/live-verify)
# Exit code: as weekly-run.sh. `run`: 1 also if something changed that it could not test.
#
# To ask for a test, write this comment on a pull request, with its newest commit in full:
#   /live-verify <commit>
# Nothing connects to this machine: it asks GitHub. It takes a request only from the account
# that `gh` is signed in with, unedited, for the head of an open pull request whose branch is in
# the repo itself, and only if a branch there has that commit (GitHub also serves commits of
# forks under our name). The commit's scripts run on this machine.
#
# A platform commit has to be deployed for that: scripts/live-verify/pin.sh. An upgrade that
# can't be undone is refused, because going back to main would be a downgrade.
# The status is public and has only the names of suites, stages and checks. Logs stay here.
# ---------------------------------------------------------------------------
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../examples/_lib/oidc.sh
source "$ROOT/examples/_lib/oidc.sh"
# shellcheck source=../examples/_lib/lock.sh
source "$ROOT/examples/_lib/lock.sh"
# shellcheck source=run-lib.sh
source "$ROOT/scripts/run-lib.sh"
: "${LIVE_DRY_RUN:=0}" "${LIVE_DIR:=$HOME/.local/state/karchistrate/live-verify}"
UNIT=karchistrate-live-verify
CONTEXT=live-verify
: "${LOCK_SECONDS:=900}" # a laptop that dozes off for some minutes keeps the cluster
declare -A CLONE=([workloads]="$LIVE_DIR/karchistrate-workloads" [platform]="$LIVE_DIR/karchistrate-platform")
STOP="" CHILD="" KEEPER="" HAS_LOCK=0
PINNED=0 # 1: main has to be put back (pin.sh)
PIN_DIR="$(mktemp -d)"
# shellcheck source=live-verify/pin.sh
source "$ROOT/scripts/live-verify/pin.sh"

usage() { sed -n '/^# Usage:/,/^# Env/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
is_commit() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }

# --- which suites ---------------------------------------------------------
# plan <platform|workloads> <checkout> <commit>: JSON (scripts/live-verify/suites.py)
plan() {
  local map="$ROOT/scripts/live-verify/$1.map" list="$ROOT/scripts/verify-all.sh" base
  local -a known
  # A branch of this repo brings its own suites, and their lines in the map.
  if [[ "$1" == workloads ]]; then
    list="$2/scripts/verify-all.sh"
    [[ ! -f "$2/scripts/live-verify/workloads.map" ]] || map="$2/scripts/live-verify/workloads.map"
  fi
  mapfile -t known < <("$list" --list)
  base="$(git -C "$2" merge-base origin/main "$3")" || return 1
  python3 "$ROOT/scripts/live-verify/suites.py" "$map" "$2" "$base" "$3" "${known[@]}"
}

show_plan() { # <JSON>
  jq -r '"Suites: \(if .suites == [] then "none" else (.suites | join(",")) end)\(if .quick and .suites != [] then " (--quick)" else "" end)",
    (if .pin then "Argo CD has to be pinned to the commit." else empty end),
    ({refused: "Refused, an upgrade that can not be undone. Back up, merge, then run the suites (platform: infrastructure/UPGRADING.md):",
      untested: "Not tested, because Argo CD does not deploy it from the branch:",
      unknown: "Not in the map (scripts/live-verify/*.map), so every suite runs. Add a line:"} as $text
     | to_entries[] | select($text[.key] and .value != []) | $text[.key], (.value[] | "  \(.)"))' <<<"$1"
}

# --- one test -------------------------------------------------------------
# The status: success, failure (the commit is bad), error (it was not, or not fully, tested).
STATE="" TEXT=""
result() { STATE="$1" TEXT="$2"; ex_log "$1: $2"; }

# shellcheck disable=SC2329  # called by the traps
stop() {
  STOP="$1"
  ex_warn "stopping ($1)"
  [[ -z "$CHILD" ]] || kill -TERM "$CHILD" 2>/dev/null || true
}
# shellcheck disable=SC2329  # called by the trap
finish() {
  local rc=$?
  trap '' INT TERM
  give_back || true
  [[ -z "$AWAKE" ]] || kill "$AWAKE" 2>/dev/null || true
  rm -rf "${PIN_DIR:?}"
  exit "$rc"
}
# give_back: main and the lock. If main can't be put back, the lock runs out and the guard does it.
give_back() {
  local rc=0
  if (( PINNED )); then
    # Then the guard is putting main back already, and has the lock. The next poll tidies up.
    if [[ "$STOP" == "lock lost" ]]; then ex_warn "the guard puts Argo CD back to main."; rc=1
    else unpin || rc=1; fi
  fi
  [[ -z "$KEEPER" ]] || kill "$KEEPER" 2>/dev/null || true
  KEEPER=""
  if (( HAS_LOCK && ! rc )); then ex_lock_release || ex_warn "could not release the lock; it expires within $LOCK_SECONDS s."; fi
  HAS_LOCK=0
  return "$rc"
}

keep_lock() {
  trap - INT TERM USR1 EXIT
  local rc
  while :; do
    sleep $((LOCK_SECONDS / 15)) & wait $!
    kill -0 $$ 2>/dev/null || return 0 # killed: the lock has to run out, or the guard never acts
    rc=0; ex_lock_renew || rc=$?
    (( rc != 2 )) || { kill -USR1 $$; return; }
  done
}
take_lock() { # <holder> [<holder that is gone, whose lock is still valid>]
  EX_LOCK_HOLDER="${2:-}"
  if [[ -z "$EX_LOCK_HOLDER" ]] || ! ex_lock_renew; then
    ex_lock_take "$1" "$LOCK_SECONDS" || not_now "the cluster's lock is taken."
  fi
  export EX_LOCK_HOLDER
  HAS_LOCK=1
  keep_lock </dev/null >/dev/null 2>&1 9>&- & KEEPER=$!
}

# checkout <platform|workloads> <commit>: a worktree of the clone, next to it
checkout() {
  local dir="${LIVE_DIR:?}/tested/$1"
  git -C "${CLONE[$1]}" worktree remove --force "$dir" 2>/dev/null || rm -rf "${dir:?}"
  git -C "${CLONE[$1]}" worktree prune
  git -C "${CLONE[$1]}" worktree add --quiet --force --detach "$dir" "$2" || return 1
  printf '%s\n' "$dir"
}

# verify <platform|workloads> <commit> [<function to call before the cluster is changed>]: sets STATE and TEXT
verify() {
  local repo="$1" commit="$2" started="${3:-true}" clone="${CLONE[$1]}" dir plan pin suites removed untested out rc=0
  local workloads="$ROOT" platform="${CLONE[platform]}"
  local -a options=()
  if ! git -C "$clone" merge-base --is-ancestor origin/main "$commit"; then
    result error "Not run: the branch doesn't have the newest commit of main. Rebase it first."; return 0
  fi
  if ! dir="$(checkout "$repo" "$commit")"; then result error "Not run: the commit can't be checked out."; return 0; fi
  if [[ "$repo" == workloads ]]; then workloads="$dir"; else platform="$dir"; fi
  if ! plan="$(plan "$repo" "$dir" "$commit")"; then result error "Not run: its suites can't be worked out (scripts/live-verify)."; return 0; fi
  show_plan "$plan" >&2
  if [[ "$(jq '.refused | length' <<<"$plan")" != 0 ]]; then
    result error "Not run: an upgrade of a product with data can't be undone. Back up, merge, then run its suites."; return 0
  fi
  pin="$(jq -r .pin <<<"$plan")" suites="$(jq -r '.suites | join(",")' <<<"$plan")"
  untested="$(jq '(.untested + .unknown) | length' <<<"$plan")"
  if [[ -z "$suites" ]]; then
    if (( untested )); then result error "No suite ran. Changed paths that this can't test: $untested"
    else result success "Nothing here changes the kind cluster, so no suite ran."; fi
    return 0
  fi

  wait_for_cluster
  [[ -z "$(pin_marker)" ]] || not_now "Argo CD is still pinned by an earlier test: $0 restore."
  if [[ "$pin" == true ]]; then
    pin_read
    if ! removed="$(pin_removes "$clone" "$commit")"; then result error "Not run: its ApplicationSets can't be read."; return 0; fi
    if [[ -n "$removed" ]]; then
      ex_warn "removed: $(paste -sd' ' <<<"$removed")"
      result error "Not run: the branch removes an Application, and testing that would delete its data."; return 0
    fi
    untested="$({ jq -r '(.untested + .unknown)[]' <<<"$plan"
      git -C "$clone" diff --name-only --no-renames origin/main "$commit" | pin_untested | tee "$PIN_DIR/untested"; } | sort -u | wc -l)"
    [[ ! -s "$PIN_DIR/untested" ]] || { ex_warn "not tested, these Applications stay on main:"; sed 's/^/    /' "$PIN_DIR/untested" >&2; }
  fi
  take_lock "live-verify ($repo ${commit:0:7}, $(id -un)@$(uname -n), $(date -u +%Y-%m-%dT%H:%M:%SZ), pid $$)"
  "$started" "Running: ${suites//,/, }"

  if [[ "$pin" == true ]]; then
    pin "$clone" "$commit" || rc=$?
    if (( rc )); then
      if [[ -n "$STOP" ]]; then result error "Stopped before the end."
      elif (( rc == 3 )); then result error "Not run: the branch deletes a volume, namespace, CRD, database or topic."
      elif (( rc == 4 )); then result error "Not run: Argo CD could not be pinned to the commit."
      else result failure "The Applications didn't become healthy on this commit, so no suite ran."; fi
      give_back || result error "$TEXT Then main didn't become healthy again."
      return 0
    fi
  fi

  [[ "$(jq .quick <<<"$plan")" == false ]] || options+=(--quick)
  out="${XDG_STATE_HOME:-$HOME/.local/state}/karchistrate/verify-all/live-verify-$(date -u +%Y-%m-%dT%H%M%SZ)"
  if [[ -z "$STOP" ]]; then
    env -u EX_REVISION KARCHISTRATE_PLATFORM_DIR="$platform" "$workloads/scripts/verify-all.sh" --output "$out" --only "$suites" "${options[@]}" 9>&- & CHILD=$!
    # A signal ends `wait` early: wait again, because verify-all.sh tears its example down.
    while :; do
      rc=0; wait "$CHILD" || rc=$?
      kill -0 "$CHILD" 2>/dev/null || break
    done
    CHILD=""
  fi

  if [[ -n "$STOP" ]] || (( rc == 130 )); then result error "Stopped before the end."
  elif [[ "$pin" == true ]] && ! pin_intact "$commit"; then result error "Not valid: Argo CD left this commit during the run."
  elif (( rc == 0 || rc == 1 )); then
    TEXT="$(python3 "$ROOT/scripts/weekly/report.py" --status "$out/result.json" "$workloads" "$platform")" || die2 "cannot read $out/result.json."
    if (( rc )); then result failure "$TEXT"
    elif (( untested )); then result error "$TEXT. Changed paths that this can't test: $untested"
    else result success "$TEXT"; fi
  else result error "Not run: the suites could not start."; fi
  give_back || result error "$TEXT Then main didn't become healthy again."
}

# --- GitHub ---------------------------------------------------------------
# post <repo on GitHub> <commit> <state> <text>
post() {
  local text="$4"
  (( ${#text} <= 140 )) || text="${text:0:139}…" # GitHub's limit
  if [[ "$LIVE_DRY_RUN" == 1 ]]; then ex_log "Would post to $1 ${2:0:7}: $3: $text"; return 0; fi
  gh api --silent -X POST "repos/$1/statuses/$2" -f state="$3" -f context="$CONTEXT" -f description="$text"
}

# requests: "<time> <id> <platform|workloads> <commit> <pull request>" of my comments, oldest first
requests() {
  local me since repo name
  me="$(gh api user --jq .id)" && [[ "$me" =~ ^[0-9]+$ ]] || return 1
  since="$(date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%SZ)"
  for repo in platform workloads; do
    name="$(github_repo "${CLONE[$repo]}")"
    # The account's number: a name can change hands. An edited comment may be somebody else's words.
    gh api --paginate "repos/$name/issues/comments?since=$since&per_page=100" \
      | jq -r --argjson me "$me" --arg repo "$repo" --arg since "$since" '.[]
        | select(.user.id == $me and .created_at == .updated_at and .created_at >= $since)
        | (.body | capture("\\A\\s*/live-verify +(?<commit>[0-9a-f]{40})\\s*\\z")? // empty) as $request
        | "\(.created_at) \(.id) \($repo) \($request.commit) \(.issue_url | split("/") | last)"' || return 1
  done | sort
}

# acceptable <platform|workloads> <commit> <pull request>: 0 yes, 1 never, 2 GitHub doesn't answer
acceptable() {
  local name pull branch
  name="$(github_repo "${CLONE[$1]}")"
  pull="$(gh api "repos/$name/issues/$3")" || return 2
  jq -e '.pull_request' <<<"$pull" >/dev/null || { ex_warn "#$3 is not a pull request."; return 1; }
  pull="$(gh api "repos/$name/pulls/$3")" || return 2
  jq -e --arg name "$name" --arg commit "$2" '.state == "open" and .head.repo.full_name == $name and .head.sha == $commit' <<<"$pull" >/dev/null \
    || { ex_warn "$2 is not the head of an open pull request from a branch of $name."; return 1; }
  # The clone has the branches of our repo and nothing else.
  branch="$(jq -r .head.ref <<<"$pull")"
  git -C "${CLONE[$1]}" merge-base --is-ancestor "$2" "refs/remotes/origin/$branch" 2>/dev/null \
    || { ex_warn "no branch $branch of $name has $2."; return 1; }
}

# recover: the last poll ended without a result.
recover() {
  local name commit holder
  [[ -f "$LIVE_DIR/current" ]] || return 0
  read -r name commit holder <"$LIVE_DIR/current"
  put_back "$holder" || not_now "an earlier test is not undone yet."
  post "$name" "$commit" error "Stopped before the end." || return 1
  rm "$LIVE_DIR/current"
}

# put_back [<the name under which it had the lock>]: undo a test whose script is gone.
put_back() {
  local other
  try kubectl --request-timeout=10s get --raw /readyz || not_now "the cluster doesn't answer."
  EX_LOCK_HOLDER="${1:-}"
  other="$(ex_lock_other "$(ex_lock_read)")" || return 1
  [[ -z "$other" ]] || { ex_warn "the cluster is in use by $other."; return 1; }
  if [[ -z "$(pin_marker)" ]] && ! _pin_kubectl get job live-verify-guard >/dev/null 2>&1; then
    [[ -z "$EX_LOCK_HOLDER" ]] || ex_lock_release || true
    return 0
  fi
  take_lock "live-verify restore ($(id -un)@$(uname -n), pid $$)" "${1:-}"
  PINNED=1
  give_back
}

poll() {
  local list id repo commit pull name rc
  recover || die2 "could not post the result of an earlier test."
  list="$(requests)" || not_now "GitHub doesn't answer."
  touch "$LIVE_DIR/done"
  while read -r _ id repo commit pull; do
    if [[ -z "$id" ]] || grep -qxF "$id" "$LIVE_DIR/done"; then continue; fi
    rc=0; acceptable "$repo" "$commit" "$pull" || rc=$?
    (( rc != 2 )) || not_now "GitHub doesn't answer."
    # No status: a commit that is not ours gets nothing from us.
    if (( rc )); then echo "$id" >>"$LIVE_DIR/done"; continue; fi
    name="$(github_repo "${CLONE[$repo]}")"
    # CI also builds the images that the commit may need.
    [[ "$(gh api "repos/$name/commits/$commit/check-runs?per_page=100" --jq '[.check_runs[] | select(.status != "completed")] | length')" == 0 ]] \
      || not_now "CI of ${commit:0:7} is still running."
    ex_log "$name#$pull: $commit"
    # shellcheck disable=SC2329  # called by verify
    begin() {
      printf '%s %s %s\n' "$name" "$commit" "$EX_LOCK_HOLDER" >"$LIVE_DIR/current"
      echo "$id" >>"$LIVE_DIR/done"
      post "$name" "$commit" pending "$1" || ex_warn "could not post that it is running."
    }
    verify "$repo" "$commit" begin </dev/null
    post "$name" "$commit" "$STATE" "$TEXT" || die2 "could not post the result: $STATE: $TEXT"
    grep -qxF "$id" "$LIVE_DIR/done" || echo "$id" >>"$LIVE_DIR/done"
    # Kept if main is not back: the next poll looks again.
    (( PINNED )) || rm -f "$LIVE_DIR/current"
    return 0
  done <<<"$list"
}

install_units() {
  local units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  ex_require systemctl git
  [[ -f "$HOME/.config/karchistrate/weekly-run.env" ]] || die2 "run scripts/weekly-run.sh install first: the units use its settings."
  mkdir -p "$LIVE_DIR" "$units"
  clone "$ROOT" "${CLONE[workloads]}"
  clone "$KARCHISTRATE_PLATFORM_DIR" "${CLONE[platform]}"
  cp "$ROOT/scripts/live-verify/$UNIT".{service,timer} "$units/"
  systemctl --user daemon-reload
  ex_log "Installed. The timer is not enabled by this script:"
  printf '  systemctl --user enable --now %s.timer    # looks for requests every 5 minutes\n' "$UNIT" >&2
}

# --- main -----------------------------------------------------------------
trap finish EXIT
trap 'stop interrupted' INT TERM
trap 'stop "lock lost"' USR1

COMMAND="${1:-}"
[[ $# == 0 ]] || shift
case "$COMMAND" in
  suites)
    [[ "${1:-}" == platform || "${1:-}" == workloads ]] || usage
    (( $# <= 2 )) || usage
    dir="$ROOT"; [[ "$1" == workloads ]] || dir="$KARCHISTRATE_PLATFORM_DIR"
    commit="$(git -C "$dir" rev-parse --verify --quiet "${2:-HEAD}^{commit}")" || die2 "no commit ${2:-HEAD} in $dir."
    show_plan "$(plan "$1" "$dir" "$commit")" ;;
  install) (( $# == 0 )) || usage; install_units ;;
  restore) (( $# == 0 )) || usage; put_back || exit 1 ;;
  run | poll)
    if [[ "$COMMAND" == poll ]]; then (( $# == 0 )) || usage
    elif (( $# != 2 )) || [[ -z "${CLONE[$1]:-}" ]] || ! is_commit "$2"; then usage; fi
    [[ -d "${CLONE[workloads]}/.git" && -d "${CLONE[platform]}/.git" ]] || die2 "no clones in $LIVE_DIR: run $0 install first."
    exec 9>"$LIVE_DIR/lock"
    flock -n 9 || not_now "another test is under way."
    update "${CLONE[workloads]}" main
    update "${CLONE[platform]}" main
    [[ -x "${CLONE[workloads]}/scripts/live-verify.sh" ]] || die2 "main has no scripts/live-verify.sh."
    rm -rf "${PIN_DIR:?}"
    # What decides, pins and restores is always the version on main, never the one under test.
    KARCHISTRATE_PLATFORM_DIR="${CLONE[platform]}" exec "${CLONE[workloads]}/scripts/live-verify.sh" "_$COMMAND" "$@" ;;
  _poll) poll ;;
  _run)
    [[ -n "$(git -C "${CLONE[$1]}" branch --remotes --contains "$2" 2>/dev/null)" ]] || die2 "no branch of the repo has $2."
    verify "$1" "$2"
    printf '%s: %s\n' "$STATE" "$TEXT"
    [[ "$STATE" == success ]] || exit 1 ;;
  *) usage ;;
esac
