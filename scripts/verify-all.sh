#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Run every check there is, one suite after another, against the live kind cluster:
#   1. the platform's own checks: scripts/suites/<NN>-<name>.sh, in their order;
#   2. every example: deploy.sh, verify.sh, teardown.sh (teardown.sh always runs).
# A new file there, or a new example, is a new suite. Nothing else to register.
#
# It compares the whole cluster before and after each suite. A suite also fails if an
# Application is worse, new or gone, if a container restarted, or if any object is
# new or gone (except the short-lived kinds in NOISE).
#
# Usage:
#   scripts/verify-all.sh [--quick] [--only a,b] [--skip a,b] [--output <dir>]
#   scripts/verify-all.sh --list
#     --quick   leave out what only waits for a long time (EX_QUICK=1)
#     --only, --skip   suites by name, as --list shows them
#     --output  where result.json and the logs go
#               (~/.local/state/karchistrate/verify-all/<UTC time>)
# Env:
#   KUBECONFIG, and the settings in examples/_lib/config.sh
#   EX_LOCK_HOLDER   set if your session already has the lock (scripts/cluster-lock.sh)
#   LIMIT_SUITE, LIMIT_DEPLOY, LIMIT_VERIFY, LIMIT_TEARDOWN   seconds before a script
#                    is stopped and counts as failed (3600, 1200, 5400, 1200)
#   SETTLE           seconds the cluster gets to look as before a suite (300)
# Exit code: 0 all passed, 1 a suite failed, 2 it didn't start, 130 stopped.
#
# It tests what is committed AND pushed: Argo CD deploys this checkout's commit. The
# platform's scripts come from its clone; the result has that commit and the one
# Argo CD deploys. Keep the kind host awake, and this machine: a run takes over an hour.
# While this machine sleeps, the time limits go on. The result says for how long (asleep).
#
# While it runs, it holds the cluster's lock (examples/_lib/lock.sh). Ctrl-C stops the
# suite, tears its example down and writes the result; a second one stops the teardown too.
# ---------------------------------------------------------------------------
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../examples/_lib/guard.sh
source "$ROOT/examples/_lib/guard.sh"

: "${LIMIT_SUITE:=3600}" "${LIMIT_DEPLOY:=1200}" "${LIMIT_VERIFY:=5400}" "${LIMIT_TEARDOWN:=1200}" "${SETTLE:=300}"
LOCK_SECONDS=300 # renewed every minute
: "${SNAPSHOT_PAUSE:=20}" # between two tries, if the cluster doesn't answer
# Kinds that come and go on an idle cluster, or that belong to another object in the list.
NOISE='^(events|leases|endpoints|endpointslices|componentstatuses|pods|replicasets|controllerrevisions|jobs|ipaddresses|certificaterequests|orders|challenges|certificatesigningrequests|podcertificaterequests|volumeattachments|backups|generatorstates|applications)(\.|$)|\.metrics\.k8s\.io$'

die2() { printf 'Error: %s\n' "$*" >&2; exit 2; }
usage() { sed -n '/^# Usage:/,/^# Exit code:/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# --- which suites ---------------------------------------------------------
declare -A SCRIPT=() # platform suites; the others are examples
ALL=()
for file in "$ROOT"/scripts/suites/[0-9][0-9]-*.sh; do
  name="$(basename "$file" .sh)"; name="${name#[0-9][0-9]-}"
  SCRIPT[$name]="$file"; ALL+=("$name")
done
for file in "$ROOT"/examples/[0-9][0-9]-*/verify.sh; do ALL+=("$(basename "$(dirname "$file")")"); done

MODE=full ONLY="" SKIP="" DIR=""
while (( $# )); do
  case "$1" in
    --quick) MODE=quick ;;
    --list) printf '%s\n' "${ALL[@]}"; exit 0 ;;
    --only | --skip | --output)
      [[ -n "${2:-}" ]] || usage
      case "$1" in --only) ONLY="$2" ;; --skip) SKIP="$2" ;; --output) DIR="$2" ;; esac
      shift ;;
    *) usage ;;
  esac
  shift
done
listed() { [[ ",$1," == *",$2,"* ]]; }
for name in ${ONLY//,/ } ${SKIP//,/ }; do
  listed "$(IFS=,; echo "${ALL[*]}")" "$name" || die2 "no suite '$name' (see --list)."
done
SUITES=()
for name in "${ALL[@]}"; do
  if [[ -z "$ONLY" ]] || listed "$ONLY" "$name"; then listed "$SKIP" "$name" || SUITES+=("$name"); fi
done
(( ${#SUITES[@]} )) || die2 "no suite left to run."

# --- before anything changes ----------------------------------------------
HOLDS_LOCK=0 # 1: this run took it, and gives it back
if [[ -z "$EX_LOCK_HOLDER" ]]; then
  HOLDS_LOCK=1
  EX_LOCK_HOLDER="verify-all ($(id -un)@$(uname -n), $(date -u +%Y-%m-%dT%H:%M:%SZ), pid $$)"
fi
export EX_LOCK_HOLDER

preflight() {
  local name need_docker=0 need_ate=0
  for name in "${SUITES[@]}"; do
    [[ "$name" != kafka-smoke ]] || need_docker=1
    [[ -n "${SCRIPT[$name]:-}" || "$name" == 00-smoke ]] || need_ate=1
  done
  # An hour into the run is a bad moment to miss a tool.
  ex_require kubectl jq yq git curl openssl od timeout
  (( ! need_docker )) || docker info >/dev/null 2>&1 || ex_die "suite kafka-smoke needs a running Docker."
  (( ! need_ate )) || kubectl ate --version >/dev/null 2>&1 \
    || ex_die "the examples need kubectl-ate (karchistrate-platform scripts/prereqs/install-kubectl-ate.sh)."
  [[ -d "$KARCHISTRATE_PLATFORM_DIR/.git" || -f "$KARCHISTRATE_PLATFORM_DIR/.git" ]] \
    || ex_die "no karchistrate-platform clone at $KARCHISTRATE_PLATFORM_DIR (KARCHISTRATE_PLATFORM_DIR)."
  local head; head="$(git -C "$ROOT" rev-parse HEAD)"
  [[ -n "$(git -C "$ROOT" branch -r --contains "$head" 2>/dev/null)" ]] \
    || ex_die "commit ${head:0:7} is not pushed, so Argo CD can't deploy it."
  [[ -z "$EX_REVISION" || "$EX_REVISION" == "$head" ]] \
    || ex_die "EX_REVISION is set to something else than this checkout's commit: check that revision out instead."
  ex_guard
}
(preflight) || exit 2
EX_REVISION="$(git -C "$ROOT" rev-parse HEAD)"
export EX_REVISION
[[ "$MODE" != quick ]] || export EX_QUICK=1
# 04-registry: a throwaway publisher signs in, not a person.
export EX_TEST_PUBLISHER=1

STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
: "${DIR:=${XDG_STATE_HOME:-$HOME/.local/state}/karchistrate/verify-all/${STARTED//:/}}"
(umask 077; mkdir -p "$DIR") # the logs name users and hosts
DIR="$(cd "$DIR" && pwd)"
[[ ! -e "$DIR/result.json" ]] || die2 "$DIR already has a result.json."
: >"$DIR/suites.jsonl"
: >"$DIR/asleep"

# --- the lock -------------------------------------------------------------
CHILD="" STOP="" LOCK_KEEPER=""
# shellcheck disable=SC2329  # called by the traps
stop() { # <why>
  STOP="$1"
  ex_warn "stopping ($1)"
  [[ -z "$CHILD" ]] || kill -TERM "$CHILD" 2>/dev/null || true
}
# stdout and stderr: a renewal that sleeps must not keep the caller's pipe open.
keep_lock() {
  trap - INT TERM USR1 EXIT
  local rc before gap i
  while :; do
    for i in {1..12}; do
      before="$(date +%s)"; sleep 5; gap=$(($(date +%s) - before))
      (( gap < 60 )) || echo "$gap" >>"$DIR/asleep"
    done
    kill -0 $$ 2>/dev/null || return 0 # this run was killed: don't keep its lock
    rc=0; ex_lock_renew || rc=$?
    (( rc != 2 )) || { kill -USR1 $$; return; }
  done
}
# shellcheck disable=SC2329  # called by the traps
finish() {
  [[ -z "$LOCK_KEEPER" ]] || kill "$LOCK_KEEPER" 2>/dev/null || true
  (( ! HOLDS_LOCK )) || ex_lock_release || ex_warn "could not release the lock; it expires within $LOCK_SECONDS s."
}
if (( HOLDS_LOCK )); then
  ex_lock_take "$EX_LOCK_HOLDER" "$LOCK_SECONDS" || exit 2
else
  ex_lock_renew || die2 "EX_LOCK_HOLDER is set, but that session doesn't hold the lock (any more): scripts/cluster-lock.sh status."
fi
trap finish EXIT
trap 'stop interrupted' INT TERM
trap 'stop "lock lost"' USR1
keep_lock >"$DIR/lock.log" 2>&1 </dev/null & LOCK_KEEPER=$!

# --- the cluster before and after -----------------------------------------
# snapshot <file>: {apps: {name: "sync/health"}, restarts: {container: {count, last}}, objects: {"Kind ns/name": 1}}
snapshot() {
  local types
  kubectl -n "$EX_ARGOCD_NAMESPACE" get applications -o json \
    | jq '[.items[] | {key: .metadata.name, value: "\(.status.sync.status // "Unknown")/\(.status.health.status // "Unknown")"}] | from_entries' \
      >"$1.apps" || return 1
  kubectl get pods --all-namespaces -o json | jq '{
      restarts: [.items[] | .metadata as $m | (.status.containerStatuses // [])[], (.status.initContainerStatuses // [])[]
        | {key: "\($m.namespace)/\($m.name)/\(.name) \($m.uid)", value: {count: .restartCount,
           last: (.lastState.terminated // {} | "\(.reason // "?"), exit code \(.exitCode // "?"), \(.finishedAt // "?")")}}] | from_entries,
      bare: [.items[] | select((.metadata.ownerReferences // []) == []) | "Pod \(.metadata.namespace)/\(.metadata.name)"]}' \
      >"$1.pods" || return 1
  types="$(kubectl api-resources --verbs=list -o name)" || return 1
  types="$(grep -vE "$NOISE" <<<"$types" | paste -sd, -)"
  kubectl get "$types" --all-namespaces --ignore-not-found --no-headers \
    -o custom-columns='KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name' >"$1.objects" 2>>"$DIR/snapshot.log" || return 1
  jq -n --slurpfile apps "$1.apps" --slurpfile pods "$1.pods" --rawfile objects "$1.objects" '{
      apps: $apps[0], restarts: $pods[0].restarts,
      objects: ([$objects | split("\n")[] | select(. != "") | [splits(" +")] | "\(.[0]) \(if .[1] == "<none>" then "" else .[1] + "/" end)\(.[2])"]
                + $pods[0].bare | map({key: ., value: 1}) | from_entries)}' >"$1" || return 1
  rm -f "$1.apps" "$1.pods" "$1.objects"
}
snapshot_retry() {
  local i
  for i in 1 2 3; do
    ! snapshot "$1" || return 0
    [[ -z "$STOP" ]] || return 1
    (( i == 3 )) || sleep "$SNAPSHOT_PAUSE"
  done
  return 1
}
# compare <before> <after>: what a suite may not leave behind.
compare() {
  jq -n --slurpfile b "$1" --slurpfile a "$2" '$b[0] as $b | $a[0] as $a | {
    applications: ([$b.apps | to_entries[] | $a.apps[.key] as $now | select($now != .value and $now != "Synced/Healthy")
                    | "\(.key): \(.value) -> \($now // "gone")"]
                   + [$a.apps | to_entries[] | select($b.apps[.key] == null) | "\(.key): new"]),
    restarts: [$a.restarts | to_entries[] | $b.restarts[.key] as $old | select($old != null and .value.count > $old.count)
               | "\(.key | split(" ")[0]): \(.value.count - $old.count) (last: \(.value.last))"],
    leftovers: [$a.objects | keys[] | select($b.objects[.] == null)],
    gone: [$b.objects | keys[] | select($a.objects[.] == null)]}'
}

# --- running a suite ------------------------------------------------------
# stage <suite> <name> <seconds> <script>: runs it with its output in a log, and appends
# to STAGES (JSON) and FAILURES. Its own process group, so that a stop reaches its children.
stage() {
  local name="$2" limit="$3" log="$DIR/$1-$2.log" start=$SECONDS rc result=passed
  local -a bad=()
  shift 3
  printf '    %-9s ' "$name" >&2
  timeout -k 60 "$limit" "$@" >"$log" 2>&1 </dev/null & CHILD=$!
  # A signal ends `wait` early: wait again for the script itself.
  while :; do
    rc=0; wait "$CHILD" || rc=$?
    kill -0 "$CHILD" 2>/dev/null || break
  done
  CHILD=""
  mapfile -t bad < <(grep -E '^ +FAIL ' "$log" | sed -E 's/^ +FAIL +//')
  # A script that ends well with a failed check in its output is wrong about one of the two.
  if (( rc != 0 || ${#bad[@]} )); then
    result=failed
    if (( rc == 124 || rc == 137 )) && [[ -z "$STOP" ]]; then bad+=("stopped after the limit of $limit s")
    elif (( ! ${#bad[@]} )); then bad+=("$(grep -E '^Error: ' "$log" | tail -1 || true)"); [[ -n "${bad[0]}" ]] || bad[0]="exit code $rc"
    fi
    FAILURES+=("${bad[@]/#/$name: }")
  fi
  [[ -z "$STOP" || "$rc" == 0 ]] || result=stopped
  printf '%s (%d s)\n' "$result" $((SECONDS - start)) >&2
  STAGES="$(jq -c --arg name "$name" --arg result "$result" --argjson seconds $((SECONDS - start)) --argjson exit "$rc" \
    --arg log "$(basename "$log")" '. + [{name: $name, result: $result, seconds: $seconds, exit: $exit, log: $log}]' <<<"$STAGES")"
  [[ "$result" == passed ]]
}

# asleep: for how many seconds this machine has slept since the run began
asleep() { awk '{s += $1} END {print s + 0}' "$DIR/asleep"; }

# count <ok|FAIL|skip> <log>: 0 without a log, which a skipped stage doesn't have.
count() { cat "$DIR/$2.log" 2>/dev/null | grep -cE "^ +$1 " || true; }

run_suite() { # <name>
  local name="$1" start=$SECONDS started main=check result=passed changes='{}' deadline slept
  slept="$(asleep)"
  started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  STAGES='[]' FAILURES=()
  ex_log "$name"
  if [[ -n "${SCRIPT[$name]:-}" ]]; then
    stage "$name" check "$LIMIT_SUITE" "${SCRIPT[$name]}" || true
  else
    main=verify
    if stage "$name" deploy "$LIMIT_DEPLOY" "$ROOT/examples/$name/deploy.sh" && [[ -z "$STOP" ]]; then
      stage "$name" verify "$LIMIT_VERIFY" "$ROOT/examples/$name/verify.sh" || true
    fi
    # Whoever has the lock now may be using this very example.
    [[ "$STOP" == "lock lost" ]] || stage "$name" teardown "$LIMIT_TEARDOWN" "$ROOT/examples/$name/teardown.sh" || true
  fi

  if [[ -z "$STOP" ]]; then
    # Deleted objects take a moment to go, and an Application a moment to settle.
    deadline=$((SECONDS + SETTLE))
    while :; do
      if ! snapshot_retry "$DIR/after.json"; then
        [[ -z "$STOP" ]] || break
        FAILURES+=("the cluster doesn't answer, so its state is unknown")
        CLUSTER_LOST=1
        break
      fi
      changes="$(compare "$DIR/before.json" "$DIR/after.json")"
      if [[ -n "$STOP" ]] || (( SECONDS >= deadline )) \
        || jq -e '.applications + .leftovers + .gone == []' >/dev/null <<<"$changes"; then break; fi
      sleep 10
    done
    if (( ! CLUSTER_LOST )) && [[ -z "$STOP" ]]; then
      # The next suite is compared with this state, so nothing is reported twice.
      mv "$DIR/after.json" "$DIR/before.json"
      mapfile -t -O "${#FAILURES[@]}" FAILURES < <(jq -r '
        (.applications[] | "Application \(.)"), (.restarts[] | "restarted: \(.)"), (.leftovers[] | "left behind: \(.)"), (.gone[] | "gone: \(.)")' <<<"$changes")
    fi
  fi
  (( ! ${#FAILURES[@]} )) || result=failed
  [[ -z "$STOP" ]] || result=stopped
  [[ "$result" == passed ]] || FAILED=1

  slept=$(($(asleep) - slept))
  (( ! slept )) || ex_warn "this machine slept for $slept s during $name: its times are wrong, and a time limit may have ended too early."

  # In files: a badly damaged cluster has more to say than fits into an argument.
  printf '%s\n' "$changes" >"$DIR/changes.json"
  printf '%s\n' "${FAILURES[@]}" >"$DIR/failures"
  jq -cn --arg name "$name" --arg result "$result" --arg started "$started" --argjson seconds $((SECONDS - start)) --argjson asleep "$slept" \
    --argjson stages "$STAGES" --slurpfile changes "$DIR/changes.json" --rawfile failures "$DIR/failures" \
    --argjson ok "$(count ok "$name-$main")" --argjson failed "$(count FAIL "$name-$main")" --argjson skipped "$(count skip "$name-$main")" \
    '{name: $name, result: $result, started: $started, seconds: $seconds, asleep: $asleep, checks: {ok: $ok, failed: $failed, skipped: $skipped},
      stages: $stages, changes: $changes[0], failures: [$failures | split("\n")[] | select(. != "")]}' >>"$DIR/suites.jsonl"
  write_result running
  sed '/^$/d; s/^/    ! /' "$DIR/failures" >&2
}

# repo <dir>: the commit of a checkout
repo() {
  local dirty=false
  [[ -z "$(git -C "$1" status --porcelain)" ]] || { dirty=true; ex_warn "$1 has uncommitted changes."; }
  jq -cn --arg commit "$(git -C "$1" rev-parse HEAD)" --argjson dirty "$dirty" '{commit: $commit, dirty: $dirty}'
}

# write_result <result>: result.json, complete after every suite, so a crash loses little.
write_result() {
  jq -s --arg result "$1" --arg mode "$MODE" --arg started "$STARTED" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson seconds "$SECONDS" --arg context "$CONTEXT" --argjson platform "$PLATFORM" --argjson workloads "$WORKLOADS" '
    . as $done | {schema: 1, result: $result, mode: $mode, started: $started, finished: $finished, seconds: $seconds, context: $context,
      platform: $platform, workloads: $workloads,
      suites: ($done + [$ARGS.positional[] | select(IN($done[].name) | not) | {name: ., result: "not run"}])}' \
    "$DIR/suites.jsonl" --args "${SUITES[@]}" >"$DIR/result.json.new"
  mv "$DIR/result.json.new" "$DIR/result.json"
}

# --- main -----------------------------------------------------------------
FAILED=0 CLUSTER_LOST=0
CONTEXT="$(kubectl config current-context)"
# While live-verify.sh tests a branch, the root Application says which commit it pinned.
deployed="$(kubectl -n "$EX_ARGOCD_NAMESPACE" get application "$EX_ROOT_APP" --ignore-not-found -o json \
  | jq -r --arg key "$EX_PIN_ANNOTATION" '.metadata.annotations[$key] // .status.sync.revision')" \
  || die2 "cannot read Application $EX_ROOT_APP."
# A cluster that was bootstrapped from a branch doesn't have that one: then the commit that all Applications have.
[[ -n "$deployed" ]] || deployed="$(kubectl -n "$EX_ARGOCD_NAMESPACE" get applications -o json \
  | jq -r '[.items[].status.sync | .revision // empty, .revisions[]?] | unique | if length == 1 then .[0] else "\(length) commits" end')" \
  || die2 "cannot read the Applications."
PLATFORM="$(repo "$KARCHISTRATE_PLATFORM_DIR" | jq -c --arg deployed "$deployed" '. + {deployed: $deployed}')"
WORKLOADS="$(repo "$ROOT")"
[[ "$(jq -r .commit <<<"$PLATFORM")" == "$deployed" ]] \
  || ex_warn "the platform clone is at $(jq -r '.commit[0:7]' <<<"$PLATFORM"), Argo CD deploys ${deployed:0:7}."

# Somebody's running example must not be torn down, and its verify.sh wants a fresh one.
in_use="$(kubectl get "$(kubectl api-resources --verbs=list -o name | paste -sd, -)" --all-namespaces -l "$EX_NAME_LABEL" \
  --ignore-not-found -o json 2>/dev/null | jq -r --arg key "$EX_NAME_LABEL" '[.items[]?.metadata.labels[$key]] | unique | .[]')" \
  || die2 "cannot look for deployed examples."
# The units of the tenant `examples` have no label of ours: their Applications do, and are named <tenant>-<unit>.
in_use+=$'\n'"$(kubectl -n "$EX_ARGOCD_NAMESPACE" get applications -l platform.karchistrate.dev/on-demand=true -o json \
  | jq -r --arg prefix "$EX_TENANT-" '.items[].metadata.name | select(startswith($prefix)) | ltrimstr($prefix)')" \
  || die2 "cannot look for deployed examples."
for name in "${SUITES[@]}"; do
  ! grep -qxF "$name" <<<"$in_use" \
    || die2 "example $name is deployed, or left something behind. Run examples/$name/teardown.sh first, or --skip $name."
done

snapshot_retry "$DIR/before.json" || die2 "cannot read the cluster's state."
ex_log "${#SUITES[@]} suites ($MODE), logs in $DIR"
for name in "${SUITES[@]}"; do
  if [[ -n "$STOP" ]] || (( CLUSTER_LOST )); then break; fi
  run_suite "$name"
done

result=passed
(( ! FAILED )) || result=failed
[[ -z "$STOP" ]] || result=stopped
write_result "$result"
rm -f "$DIR"/{before,after,changes}.json* "$DIR/failures" "$DIR/asleep" "$DIR/suites.jsonl"

ex_log "Result: $result ($((SECONDS / 60)) min)"
jq -r '.suites[] | [.name, .result, (if .seconds then "\(.seconds) s" else "" end),
  (if .checks then "\(.checks.ok) ok, \(.checks.failed) failed, \(.checks.skipped) skipped" else "" end)] | @tsv' "$DIR/result.json" \
  | awk -F'\t' '{printf "  %-22s %-8s %8s  %s\n", $1, $2, $3, $4}' >&2
printf '%s\n' "$DIR/result.json"
case "$result" in passed) exit 0 ;; failed) exit 1 ;; *) exit 130 ;; esac
