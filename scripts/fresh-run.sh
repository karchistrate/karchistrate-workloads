#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Build the platform on a new kind cluster on this machine, from nothing, run the suites that
# fit, and delete it again. It finds what a cluster that exists hides: a wrong order, a seed
# that is missing, a deadlock. A systemd user timer starts it once a week (scripts/fresh/).
#
# Usage:
#   scripts/fresh-run.sh install                clone both repos, write the systemd units.
#                                               It prints how to enable the timer
#   scripts/fresh-run.sh run [<branch>]         one run, now, of the platform's main or of a
#                                               branch that is pushed
#   scripts/fresh-run.sh clean                  delete what a run left that was killed, or
#                                               that had FRESH_KEEP=1
#   scripts/fresh-run.sh report <result.json>   report a finished run (again)
# Env:
#   FRESH_PRODUCTS    the platform's products or profiles to build, with everything they need, for
#                     quickstart.sh up (light). Empty: every product. keycloak: the smallest.
#                     `install` writes it to ~/.config/karchistrate/fresh-run.env
#   FRESH_REF         the branch of this repo whose suites run (main)
#   FRESH_KEEP        1: don't delete the cluster at the end. The next run does
#   FRESH_DRY_RUN     1: print the issue, don't post it. Always so for a branch
#   FRESH_WAIT        seconds for the Applications to become healthy after the bootstrap (1800)
#   FRESH_DIR         everything it writes, except the logs (~/.local/state/karchistrate/fresh)
#   ANTHROPIC_API_KEY, OPENAI_API_KEY
#                     optional. Without the key of the platform's default provider (its setting models.default, Claude
#                     today), the examples with an agent don't run. OpenSearch's agents always need OpenAI's key too
# Exit code: as weekly-run.sh. 75, not now, also if this machine has a cluster of the same name.
#
# It can't reach another cluster. Everything runs without your environment and with a HOME of
# its own, so there is no kubeconfig but the new one, and no token. The platform's default
# domain has no DNS, so on Linux each command gets an /etc/hosts of its own, where its names
# are 127.0.0.1. Yours isn't changed. Elsewhere yours has to have them (quickstart.sh hosts).
#
# "From nothing" is also without old data: the platform's clone with its local_mount/, the CA
# and the vaults are in $FRESH_DIR/run, which is deleted after the run.
# ---------------------------------------------------------------------------
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../examples/_lib/oidc.sh
source "$ROOT/examples/_lib/oidc.sh"
# shellcheck source=run-lib.sh
source "$ROOT/scripts/run-lib.sh"

UNIT=karchistrate-fresh-run
# shellcheck disable=SC2034  # for run-lib.sh
TITLE="The weekly run on a fresh cluster failed"
CLUSTER=karchistrate # quickstart.sh has no other name
: "${FRESH_PORTS:=80 443 5432 6443 9094 9095}" # kind/kind-config.yaml
: "${FRESH_PRODUCTS=light}" "${FRESH_REF:=main}" "${FRESH_KEEP:=0}" "${FRESH_DRY_RUN:=0}" "${FRESH_WAIT:=1800}"
: "${FRESH_DIR:=$HOME/.local/state/karchistrate/fresh}"
DRY_RUN="$FRESH_DRY_RUN"
BUILT="${FRESH_PRODUCTS:-every product}"
WORKLOADS="$FRESH_DIR/karchistrate-workloads" PLATFORM_CLONE="$FRESH_DIR/karchistrate-platform"
RUN="$FRESH_DIR/run"
PLATFORM="$RUN/karchistrate-platform" # a copy of the clone, for this run

usage() { sed -n '/^# Usage:/,/^# Env/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }

install_units() {
  local path units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user" config="$HOME/.config/karchistrate"
  ex_require systemctl unshare
  path="$(unit_path docker kind kubectl kubectl-ate helm yq jq git gh curl openssl python3)"
  mkdir -p "$FRESH_DIR" "$units" "$config"
  clone "$ROOT" "$WORKLOADS"
  clone "$KARCHISTRATE_PLATFORM_DIR" "$PLATFORM_CLONE"
  update "$WORKLOADS" "$FRESH_REF"
  [[ -x "$WORKLOADS/scripts/fresh-run.sh" ]] || die2 "$FRESH_REF has no scripts/fresh-run.sh."
  printf '%s=%s\n' PATH "$path" FRESH_PRODUCTS "$FRESH_PRODUCTS" >"$config/fresh-run.env"
  cp "$ROOT/scripts/fresh/$UNIT".{service,timer} "$units/"
  systemctl --user daemon-reload
  ex_log "Installed, for a cluster with $BUILT. The timer is not enabled by this script:"
  printf '  systemctl --user enable --now %s.timer    # every week\n  systemctl --user start --no-block %s      # one run, now\n' "$UNIT" "$UNIT" >&2
}

# --- away from every other cluster ----------------------------------------
own_hosts() { unshare --map-root-user --mount true 2>/dev/null; }

# isolated <command...>: with nothing of the caller's environment but what is listed here.
isolated() {
  local name
  local -a env=(HOME="$RUN/home" PATH="$PATH" TMPDIR="$RUN/tmp" LANG="${LANG:-C}" USER="${USER:-$(id -un)}"
    KUBECONFIG="$RUN/home/.kube/config_kind" HOSTS_FILE="$RUN/hosts" DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}"
    KARCHISTRATE_PLATFORM_DIR="$PLATFORM" FRESH_DIR="$FRESH_DIR"
    # The examples are a tenant of the platform, and here its only one.
    TENANTS_DIR="$ROOT/examples/_tenants/kind"
    # Where the bootstrap waits an hour by default. The seeds wait for the tiers, one after another.
    QUICKSTART_WAIT="$FRESH_WAIT" SEED_NAMESPACE_TIMEOUT=$((FRESH_WAIT + 900)) CNPG_BOOTSTRAP_TIMEOUT=$((FRESH_WAIT + 900)))
  for name in DOCKER_HOST DOCKER_CONTEXT ANTHROPIC_API_KEY OPENAI_API_KEY; do
    [[ -z "${!name:-}" ]] || env+=("$name=${!name}")
  done
  # The new cluster's own CA, for curl and openssl.
  [[ ! -s "$RUN/ca-bundle.crt" ]] || env+=(CURL_CA_BUNDLE="$RUN/ca-bundle.crt" SSL_CERT_FILE="$RUN/ca-bundle.crt")
  # The caller's subshell or background process becomes the command, so a signal reaches it.
  if own_hosts; then
    # shellcheck disable=SC2016  # for the inner shell
    exec env -i "${env[@]}" unshare --map-root-user --mount sh -c 'mount --bind "$HOSTS_FILE" /etc/hosts && exec "$@"' sh "$@"
  fi
  exec env -i "${env[@]}" "$@"
}

# names_are_local: every name of the platform is 127.0.0.1 for what `isolated` runs. The list is the platform's.
names_are_local() { (isolated "$PLATFORM/kind/scripts/quickstart.sh" hosts 127.0.0.1); }

# kubectl_is_local: and kubectl has this machine's cluster
kubectl_is_local() {
  local server
  server="$(isolated kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')" || return 1
  [[ "$server" =~ ^https://(0\.0\.0\.0|127\.0\.0\.1|localhost):[0-9]+$ ]] && (isolated kubectl --request-timeout=10s get --raw /readyz) >/dev/null
}

# --- the cluster ----------------------------------------------------------
nodes() { docker ps --all --quiet --filter "label=io.x-k8s.kind.cluster=$CLUSTER"; }
# is_ours: its nodes mount our directory. That is so from their first second, and needs no note that can be wrong.
is_ours() { # <nodes>
  # shellcheck disable=SC2086  # a list
  grep -qF "$RUN/" < <(docker inspect --format '{{range .Mounts}}{{println .Source}}{{end}}' $1)
}

# remove_all: the cluster, if it is ours, and everything the run wrote. Prints what is left.
remove_all() {
  local ids volumes="" volume mount="$PLATFORM/local_mount"
  ids="$(nodes)" || { echo "Docker doesn't answer"; return 0; }
  if [[ -n "$ids" ]] && is_ours "$ids"; then
    # shellcheck disable=SC2086  # a list
    volumes="$(docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' $ids | sed '/^$/d')"
    mkdir -p "$RUN/home" "$RUN/tmp"
    kind delete cluster --name "$CLUSTER" --kubeconfig "$RUN/home/.kube/config_kind" >&2 || true
    [[ -z "$(nodes)" ]] || echo "a node of the cluster"
    while read -r volume; do
      [[ -z "$volume" ]] || ! docker volume inspect "$volume" >/dev/null 2>&1 || echo "a volume of the cluster"
    done <<<"$volumes"
  fi
  # The pods wrote as other users.
  [[ ! -d "$mount" ]] || docker run --rm -v "$mount:/data" busybox sh -c 'rm -rf /data/* /data/.[!.]*' >&2 || true
  rm -rf "${RUN:?}" || true
  [[ ! -e "$RUN" ]] || echo "$RUN"
}

# free_for_us: or not_now. Removes what an earlier run left.
free_for_us() {
  local ids port left
  docker info >/dev/null 2>&1 || not_now "Docker is not running."
  ids="$(nodes)" || not_now "Docker doesn't answer."
  [[ -z "$ids" ]] || is_ours "$ids" \
    || not_now "this machine has a kind cluster '$CLUSTER' that this script didn't create. It would have to be deleted, so nothing runs."
  if [[ -n "$ids" || -e "$RUN" ]]; then
    ex_log "Deleting what an earlier run left"
    left="$(remove_all)"
    [[ -z "$left" ]] || die2 "cannot delete $left."
  fi
  for port in $FRESH_PORTS; do
    ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null || not_now "port $port of this machine is in use, and the cluster needs it."
  done
}

# --- the checks of the bootstrap -------------------------------------------
# The name first: only that is published (scripts/weekly/report.py).
FAILURES=() PASSED=0
fail() { FAILURES+=("$STAGE: $1"); printf '  FAIL %s\n' "$1" >&2; }
pass() { PASSED=$((PASSED + 1)); ex_ok "$1"; }

# products: what the bootstrap was asked for, with what it needs, one per line. The platform's chart says so.
products() {
  local overlay="$RUN/home/.local/state/karchistrate/quickstart-values.yaml" sets
  [[ -f "$overlay" ]] || overlay=""
  sets="$(isolated "$PLATFORM/scripts/staging/render-apps.sh" sets kind ${overlay:+"$overlay"})" || return 1
  yq -N 'select(. != null) | .metadata.name' <<<"$sets" | sed 's/^kind-//' | sort
}

check_bootstrap() { # <exit code of quickstart.sh> <its log>
  local line missing
  if (( $1 )); then fail "the bootstrap ends without an error: exit code $1"; else pass "the bootstrap ends without an error"; fi
  # Its steps go on after an error, with a warning. The ones about this machine's size are no failure.
  line="$(grep 'WARNING: ' "$2" | grep -vE 'below the (recommended|minimum) memory|below the minimum|fewer than [0-9]+ CPUs' || true)"
  if [[ -n "$line" ]]; then
    while read -r line; do fail "no step of the bootstrap gave a warning: $line"; done <<<"$line"
  else pass "no step of the bootstrap gave a warning"; fi
  (( ! $1 )) || return 0
  PRODUCTS="$(products)" && [[ -n "$PRODUCTS" ]] || { fail "the platform says which products it deploys"; return 0; }
  missing="$(comm -23 <(echo "$PRODUCTS") <(isolated kubectl -n "$EX_ARGOCD_NAMESPACE" get applicationsets -o name | sed 's#.*/kind-##' | sort) | paste -sd' ')"
  if [[ -n "$missing" ]]; then fail "every product has its ApplicationSet: not $missing"; else pass "every product has its ApplicationSet"; fi
  if line="$( (isolated "$ROOT/scripts/fresh-run.sh" _sign-in) 2>&1)"; then pass "the seeded administrator signs in to Argo CD with Keycloak"
  else fail "the seeded administrator signs in to Argo CD with Keycloak: $(tail -1 <<<"$line")"; fi
}

# sign_in: the way of a browser. It needs the gateway, its certificate, the realm, the seeded
# password and the client secret that Argo CD and Keycloak share.
sign_in() {
  ex_settings
  local argocd="${EX_OIDC_ISSUER/\/\/iam./\/\/cd.argo.}" jar="$RUN/tmp/cookies" password page action
  argocd="${argocd%/realms/*}"
  password="$(kubectl -n keycloak get secret keycloak-local-vault -o jsonpath='{.data.platform-admin-password}' | base64 -d)"
  [[ -n "$password" ]] || ex_die "there is no seeded password."
  page="$(_ex_oidc_curl -L -c "$jar" -b "$jar" "$argocd/auth/login")" || ex_die "cannot reach $argocd."
  action="$(_ex_oidc_form "$page")"
  [[ -n "$action" ]] || ex_die "no sign-in form of Keycloak behind $argocd/auth/login."
  _ex_oidc_curl -L -c "$jar" -b "$jar" -o /dev/null "$action" --data-urlencode username=platform-admin \
    --data-urlencode "password=$password" -d credentialId= || ex_die "the sign-in form got no answer."
  [[ "$(_ex_oidc_curl -b "$jar" "$argocd/api/v1/session/userinfo" | jq -r .loggedIn)" == true ]] || ex_die "Argo CD has no session."
}

# suites: those whose needs are there (scripts/fresh/needs.map), comma-separated
suites() {
  local have name needs need missing provider chosen="" skipped=""
  have=" $(paste -sd' ' <<<"$PRODUCTS") "
  provider="$(isolated "$PLATFORM/scripts/lib/settings.sh" setting models.default)" || provider=""
  case "$provider" in
    anthropic) [[ -z "${ANTHROPIC_API_KEY:-}" ]] || have+="model-key " ;;
    openai) [[ -z "${OPENAI_API_KEY:-}" ]] || have+="model-key " ;;
    *) ex_warn "the platform doesn't say which provider is the default, so no agent is tested" ;;
  esac
  [[ -z "${OPENAI_API_KEY:-}" ]] || have+="openai-key "
  while read -r name needs; do
    [[ -n "$name" && "$name" != "#"* ]] || continue
    missing=""
    for need in $needs; do [[ "$have" == *" $need "* ]] || missing+=" $need"; done
    if [[ -z "$missing" ]]; then chosen+="${chosen:+,}$name"; else skipped+="    $name: no$missing"$'\n'; fi
  done <"$ROOT/scripts/fresh/needs.map"
  [[ -z "$skipped" ]] || { ex_log "Suites that this cluster can't run:"; printf '%s' "$skipped" >&2; }
  printf '%s\n' "$chosen"
}

# what_is_wrong: for the log, because the cluster is about to go
what_is_wrong() {
  isolated sh -c 'kubectl -n argocd get applications.argoproj.io -o wide
    kubectl -n argocd get applications.argoproj.io -o json | jq -r ".items[] | select(.status.health.status != \"Healthy\" or .status.sync.status != \"Synced\")
      | \"--- \(.metadata.name)\", (.status.conditions[]?.message), (.status.operationState.message // empty), (.status.resources[]? | select((.health.status // \"Healthy\") != \"Healthy\") | \"\(.kind) \(.namespace)/\(.name): \(.health.message // .health.status)\")"
    kubectl get pods --all-namespaces -o wide
    kubectl get events --all-namespaces --sort-by=.lastTimestamp | tail -200'
}

# --- run ------------------------------------------------------------------
PRODUCTS="" CHILD="" STOP="" STAGE="" STAGES='[]' UP=0 DIR="" STARTED="" HAS_RUN=0
# shellcheck disable=SC2329  # called by the trap
stop() {
  STOP=1
  ex_warn "stopping; the cluster is deleted first"
  [[ -z "$CHILD" ]] || kill -TERM "$CHILD" 2>/dev/null || true
}
# child <log> <command...>: isolated, and a stop reaches it
child() {
  local log="$1" rc; shift
  # 8 and 9 are the locks of `run`: a child that outlives us must not keep them.
  isolated "$@" >"$log" 2>&1 </dev/null 8>&- 9>&- & CHILD=$!
  while :; do
    rc=0; wait "$CHILD" || rc=$?
    kill -0 "$CHILD" 2>/dev/null || break
  done
  CHILD=""
  return "$rc"
}
end_stage() { # <seconds it took>
  local result=passed name
  for name in "${FAILURES[@]}"; do [[ "$name" != "$STAGE: "* ]] || result=failed; done
  [[ -z "$STOP" || "$STAGE" == delete ]] || result=stopped
  ex_log "$STAGE: $result ($1 s)"
  STAGES="$(jq -c --arg name "$STAGE" --arg result "$result" --argjson seconds "$1" '. + [{name: $name, result: $result, seconds: $seconds}]' <<<"$STAGES")"
}

delete_stage() {
  local left start=$SECONDS
  STAGE=delete UP=0
  if [[ "$FRESH_KEEP" == 1 && -z "$STOP" ]]; then
    ex_warn "FRESH_KEEP=1: the cluster stays, until the next run or '$0 clean'. For kubectl: export KUBECONFIG=$RUN/home/.kube/config_kind"
    return 0
  fi
  left="$(remove_all | paste -sd,)"
  if [[ -n "$left" ]]; then fail "nothing is left of the cluster: $left"; else pass "nothing is left of the cluster"; fi
  end_stage $((SECONDS - start))
}
# shellcheck disable=SC2329  # called by the trap
finish() {
  local rc=$?
  trap '' INT TERM HUP
  if (( UP )); then STOP=1; delete_stage || true
  elif (( HAS_RUN )) && [[ "$FRESH_KEEP" != 1 && -e "$RUN" ]]; then remove_all >/dev/null || true; fi
  exit "$rc"
}

# write_result: verify-all.sh's result.json, with the creation of the cluster as its first suite
write_result() {
  local result=passed suites=null
  (( ! ${#FAILURES[@]} )) || result=failed
  [[ -z "$STOP" ]] || result=stopped
  [[ ! -f "$DIR/result.json" ]] || suites="$(cat "$DIR/result.json")"
  printf '%s\n' "${FAILURES[@]}" >"$DIR/failures"
  printf '%s\n' "$suites" | jq --arg result "$result" --arg started "$STARTED" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson seconds "$SECONDS" --argjson stages "$STAGES" --argjson ok "$PASSED" --rawfile failures "$DIR/failures" \
    --arg workloads "$(git -C "$ROOT" rev-parse HEAD)" --arg platform "$COMMIT" --arg products "$FRESH_PRODUCTS" '
    ([$failures | split("\n")[] | select(. != "")]) as $failures
    | (. // {schema: 1, result: "passed", mode: "full", workloads: {commit: $workloads}, platform: {commit: $platform, deployed: $platform}, suites: []})
    | .suites = [{name: "fresh-cluster", result: $result, started: $started, seconds: ($stages | map(.seconds) | add),
        checks: {ok: $ok, failed: ($failures | length), skipped: 0}, stages: $stages, changes: {}, failures: $failures}] + .suites
    | .result = (if $result == "stopped" or .result == "stopped" then "stopped" elif $result == "failed" then "failed" else .result end)
    | .started = $started | .finished = $finished | .seconds = $seconds | .products = $products' >"$DIR/result.json.new"
  mv "$DIR/result.json.new" "$DIR/result.json"
  rm -f "$DIR/failures"
}

run() { # <platform branch>
  local branch="$1" rc=0 start chosen bundle result
  trap finish EXIT
  trap stop INT TERM HUP # HUP: the terminal was closed

  free_for_us
  HAS_RUN=1
  (umask 077; mkdir -p "$RUN/home/.kube" "$RUN/tmp")
  git -c advice.detachedHead=false clone --quiet "$PLATFORM_CLONE" "$PLATFORM"
  COMMIT="$(git -C "$PLATFORM" rev-parse HEAD)"
  cp /etc/hosts "$RUN/hosts"
  # Before anything is created. A check of the platform must not run against somebody's real one.
  names_are_local >"$RUN/names" 2>&1 \
    || { cat "$RUN/names" >&2; die2 "the platform's names don't lead to 127.0.0.1 here, so the checks could reach another cluster."; }

  STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  DIR="${XDG_STATE_HOME:-$HOME/.local/state}/karchistrate/verify-all/fresh-${STARTED//:/}"
  (umask 077; mkdir -p "$DIR")
  ex_log "The platform's $branch (${COMMIT:0:7}) on a new cluster, with $BUILT. Logs in $DIR"

  STAGE=create UP=1 start=$SECONDS
  local -a from=()
  # main is deployed the way everybody gets it, by the Application that manages the ApplicationSets.
  [[ "$branch" == main ]] || from=(env ARGOCD_TARGET_REVISION="$branch")
  # Without --yes: if somebody's cluster has appeared by now, it asks, gets no answer and ends.
  child "$DIR/create.log" "${from[@]}" timeout -k 60 "${LIMIT_CREATE:-7200}" \
    "$PLATFORM/kind/scripts/quickstart.sh" up ${FRESH_PRODUCTS:+"$FRESH_PRODUCTS"} --skip-host-setup || rc=$?
  if [[ -z "$STOP" ]]; then
    for bundle in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem /dev/null; do [[ ! -e "$bundle" ]] || break; done
    cat "$bundle" "$RUN/home/.local/state/karchistrate/tls/ca.crt" >"$RUN/ca-bundle.crt" 2>/dev/null || true
    if (( ! rc )) && ! { names_are_local && kubectl_is_local; } >>"$DIR/create.log" 2>&1; then
      fail "kubectl and the platform's names lead to the new cluster"; rc=1
    else check_bootstrap "$rc" "$DIR/create.log"; fi
  fi
  end_stage $((SECONDS - start))

  if [[ -z "$STOP" ]] && (( ! rc )); then
    chosen="$(suites)"
    ex_log "Suites: ${chosen//,/, }"
    # Its output is ours too: which suite is running.
    child >(tee "$DIR/verify-all.log" >&2) "$ROOT/scripts/verify-all.sh" --output "$DIR" --only "$chosen" || rc=$?
    if [[ -z "$STOP" ]] && (( rc != 0 && rc != 1 )); then STAGE=check; fail "the suites can start: exit code $rc"; end_stage 0; fi
  fi
  if [[ -z "$STOP" ]] && { (( rc )) || (( ${#FAILURES[@]} )); }; then (what_is_wrong) >"$DIR/what-is-wrong.log" 2>&1 || true; fi

  delete_stage
  write_result
  result="$(jq -r .result "$DIR/result.json")"
  ex_log "Result: $result ($((SECONDS / 60)) min)"
  jq -r '.suites[] | "  \(.name): \(.result)", (.failures[]? | "    ! \(.)")' "$DIR/result.json" >&2
  printf '%s\n' "$DIR/result.json"
  [[ "$result" != stopped ]] || exit 130
  # A branch is somebody's work, not the state of the platform: no public issue about it.
  [[ "$branch" == main && "$FRESH_REF" == main ]] || DRY_RUN=1
  report "$DIR/result.json" || { ex_warn "could not post the result. Again: $0 report $DIR/result.json"; exit 1; }
  [[ "$result" == passed ]] || exit 1
}

[[ -z "${FRESH_WITHOUT:-}" ]] || die2 "FRESH_WITHOUT is gone. Name what to build instead: FRESH_PRODUCTS=light, or keycloak for the smallest. Then: $0 install"
case "${1:-}" in
  install) (( $# == 1 )) || usage; install_units ;;
  report) (( $# == 2 )) && [[ -f "$2" ]] || usage; report "$2" ;;
  run)
    (( $# <= 2 )) && [[ "${2:-main}" != -* ]] || usage
    ex_require docker kind kubectl helm yq jq git curl openssl python3 flock timeout
    mkdir -p "$FRESH_DIR"
    exec 9>"$FRESH_DIR/lock"
    flock -n 9 || not_now "another run is under way."
    # The weekly run's suites would get slow, and time out, next to a cluster that starts here.
    if [[ -d "$FRESH_DIR/../weekly" ]]; then
      exec 8>"$FRESH_DIR/../weekly/lock"
      flock -n 8 || not_now "the weekly run is under way."
    fi
    clone "$ROOT" "$WORKLOADS"
    clone "$KARCHISTRATE_PLATFORM_DIR" "$PLATFORM_CLONE"
    update "$WORKLOADS" "$FRESH_REF"
    update "$PLATFORM_CLONE" "${2:-main}"
    [[ -x "$WORKLOADS/scripts/fresh-run.sh" ]] || die2 "$FRESH_REF has no scripts/fresh-run.sh."
    # This file may just have changed, so the new one goes on.
    KARCHISTRATE_PLATFORM_DIR="$PLATFORM_CLONE" exec "$WORKLOADS/scripts/fresh-run.sh" _run "${2:-main}" ;;
  _run) shift; run "$@" ;;
  _sign-in) sign_in ;;
  clean)
    (( $# == 1 )) || usage
    if [[ -e "$FRESH_DIR/lock" ]]; then exec 9>"$FRESH_DIR/lock"; flock -n 9 || not_now "a run is under way."; fi
    ids="$(nodes)"
    [[ -z "$ids" ]] || is_ours "$ids" || die2 "the kind cluster '$CLUSTER' is not from this script."
    left="$(remove_all)"
    [[ -z "$left" ]] || die2 "cannot delete $left."
    ex_ok "nothing is left" ;;
  *) usage ;;
esac
