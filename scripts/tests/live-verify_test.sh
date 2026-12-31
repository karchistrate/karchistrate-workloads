#!/usr/bin/env bash
# Tests of live-verify.sh: the real scripts against stand-ins of GitHub (gh), Argo CD
# (fake_argocd.py) and verify-all.sh. No network, no cluster, no status.
# shellcheck disable=SC2016  # the stand-ins expand their variables themselves
set -euo pipefail
TESTS="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$TESTS/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP:?}"' EXIT
export FAKE="$TMP/state" HOME="$TMP/home" LIVE_DIR="$TMP/live" XDG_STATE_HOME="$TMP/home/state" GIT
export WEEKLY_PAUSE=0 PIN_PAUSE=0 PIN_TIMEOUT=2 RESTORE_TIMEOUT=5 KIND_REMOTE_SSH=""
unset EX_LOCK_HOLDER LIVE_DRY_RUN EX_REVISION
GIT="$(command -v git)"
SETS=infrastructure/environments/kind/applicationsets
mkdir -p "$HOME" "$TMP/bin" "$TMP/work/scripts/suites" "$TMP/platform/$SETS" "$LIVE_DIR"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$1"; chmod +x "$1"; }
stub "$TMP/bin/kubectl" "exec python3 '$TESTS/fake_argocd.py' \"\$@\""
stub "$TMP/bin/getent" 'echo "192.0.2.7 STREAM"'
stub "$TMP/bin/git" 'if [[ "$*" == *"remote get-url origin" ]]; then echo "https://github.com/us/$(basename "$2").git"; else exec "$GIT" "$@"; fi'
stub "$TMP/bin/gh" '[[ ! -e "$FAKE/gh-down" ]] || exit 1
case "$*" in
  "api user "*) echo 42 ;;
  *issues/comments*) cat "$FAKE/comments-$(cut -d/ -f3 <<<"$3")" 2>/dev/null || echo "[]" ;;
  *check-runs*) cat "$FAKE/ci" ;;
  *"-X POST"*) echo "${*#*repos/us/}" | sed -E "s# -f (state|context|description)=# #g" >>"$FAKE/posted" ;;
  *issues/*) echo "{\"pull_request\": {}}" ;;
  *pulls/*) cat "$FAKE/pull-${2##*/}" ;;
  *) exit 1 ;;
esac'
export PATH="$TMP/bin:$PATH"

# --- the two repos --------------------------------------------------------
g() { "$GIT" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
cp -R "$REPO/scripts/"{live-verify,live-verify.sh,run-lib.sh,cluster-lock.sh,weekly} "$TMP/work/scripts/"
mkdir -p "$TMP/work/examples/04-registry"; cp -R "$REPO/examples/_lib" "$TMP/work/examples/"
echo 'check "bob is refused with $CODE" x' >"$TMP/work/examples/04-registry/verify.sh"
"$REPO/scripts/verify-all.sh" --list >"$TMP/work/scripts/suites.txt"
stub "$TMP/work/scripts/verify-all.sh" 'root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "$1" == --list ]]; then cat "$root/scripts/suites.txt"; exit; fi
echo suites >>"$FAKE/log"
echo "${*:3} from=$(basename "$(dirname "$root")") platform=$(basename "$(dirname "$KARCHISTRATE_PLATFORM_DIR")")" >>"$FAKE/verify"
trap "echo torn-down >>\"$FAKE/log\"; exit 130" TERM
while [[ -e "$FAKE/hang" ]]; do touch "$FAKE/running"; sleep 0.1; done
mkdir -p "$2"; cp "$FAKE/result" "$2/result.json"; exit "$(cat "$FAKE/rc")"'
appset() { # <tier> <wave> <application>...
  local tier="$1" wave="$2"; shift 2
  jq -n --arg tier "$tier" --arg wave "$wave" '{apiVersion: "argoproj.io/v1alpha1", kind: "ApplicationSet",
    metadata: {name: "kind-\($tier)", namespace: "argocd", annotations: {"argocd.argoproj.io/sync-wave": $wave}},
    spec: {ignoreApplicationDifferences: [{name: "kind-\($tier)-db", jsonPointers: ["/spec/sources/0/helm/valuesObject"]}],
      generators: [{list: {elements: [$ARGS.positional[] | {name: ., targetRevision: "main", path: "infrastructure/environments/kind/\($tier)/\(.)"}]}}],
      template: {spec: {syncPolicy: {automated: {prune: true}}}}}}' --args "$@" >"$TMP/platform/$SETS/kind-$tier.yaml"
}
write() { mkdir -p "$(dirname "$1")"; echo "$2" >"$1"; }
cd "$TMP/platform"
appset jaeger 6 kind-jaeger; appset polaris 3 kind-polaris kind-polaris-db
write infrastructure/environments/kind/polaris/kind-polaris-db/db-values.yaml 'size: 1'
write infrastructure/environments/kind/polaris/values.yaml 'tag: "1"'
for repo in work platform; do (cd "$TMP/$repo" && g init && g add -A && g commit -m one); done
g clone "$TMP/work" "$LIVE_DIR/karchistrate-workloads"; g clone "$TMP/platform" "$LIVE_DIR/karchistrate-platform"
# branch <name> <command>...: a branch of the platform with one commit. Sets COMMIT.
branch() {
  BRANCH="$1"; shift
  cd "$TMP/platform"; g checkout -B "$BRANCH" main; "$@"; g add -A; g commit -m "$BRANCH"
  COMMIT="$("$GIT" rev-parse HEAD)"; g checkout main
}

fail() { echo "  FAIL $1" >&2; tail -40 "$TMP/output" >&2; for f in posted log verify; do echo "-- $f" >&2; cat "$FAKE/$f" >&2 2>/dev/null || true; done; exit 1; }
suites() { jq -s '{started: "2026-01-04T09:00:00Z", workloads: {commit: ("a" * 40)}, platform: {deployed: ("b" * 40)}, suites: .}' <<<"$*" >"$FAKE/result"; }
fresh() {
  rm -rf "${FAKE:?}"; rm -f "${LIVE_DIR:?}/done" "${LIVE_DIR:?}/current"
  mkdir -p "$FAKE"; : >"$TMP/output"
  echo 0 >"$FAKE/rc"; echo 0 >"$FAKE/ci"; suites '{"name": "argocd", "result": "passed", "failures": []}'
  jq -s 'map({key: .metadata.name, value: .}) | from_entries' "$TMP/platform/$SETS"/*.yaml >"$FAKE/main.json"
  jq '{sets: ., live: {"kind-polaris-db": {serverName: "generation-1"}},
    root: {metadata: {name: "kind-applicationsets", annotations: {}}, spec: {source: {targetRevision: "main", helm: {valuesObject: {environment: "kind", include: "", settings: {domain: "platform.example.test"}}}}, syncPolicy: {automated: {prune: true}}}}}' "$FAKE/main.json" >"$FAKE/argocd.json"
}
# comment <repo> <text> [<user> [<edited at>]]: on pull request 7, whose head is COMMIT on BRANCH
comment() {
  local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq -n --arg repo "$1" --arg body "$2" --argjson user "${3:-42}" --arg now "$now" --arg edited "${4:-$now}" \
    '[{id: 9, user: {id: $user}, created_at: $now, updated_at: $edited, $body, issue_url: "https://api.github.com/repos/us/\($repo)/issues/7"}]' >"$FAKE/comments-karchistrate-$1"
  pull "us/karchistrate-$1" "$COMMIT"
}
pull() { jq -n --arg from "$1" --arg sha "$2" --arg ref "$BRANCH" '{state: "open", head: {repo: {full_name: $from}, $sha, $ref}}' >"$FAKE/pull-7"; }
request() { fresh; comment platform "/live-verify $COMMIT"; }
poll() { "$TMP/work/scripts/live-verify.sh" poll >"$TMP/output" 2>&1; }
expect() { # <description> <exit code> <the last status, "" for none>
  local rc=0; poll || rc=$?
  [[ "$rc" == "$2" ]] || fail "$1 (exit $rc)"
  is "$1" "$3"
}
is() {
  local last=""
  [[ ! -f "$FAKE/posted" ]] || last="$(tail -1 "$FAKE/posted")"
  [[ "${last#*/}" == "${2:+statuses/$COMMIT $2}" ]] || fail "$1: the status is '$last'"
  echo "  ok   $1"
}
untouched() { [[ ! -e "$FAKE/log" ]] || fail "the cluster was changed"; }
on_main() {
  [[ "$(tail -1 "$FAKE/log")" == main && ! -e "$FAKE/job" ]] || fail "Argo CD is not back on main"
  [[ "$(jq -r '.root.metadata.annotations[]' "$FAKE/argocd.json")" == null ]] || fail "still pinned"
  [[ "$(jq -r '.spec.holderIdentity // ""' "$FAKE/lease.json")" == "" ]] || fail "the lock is not released"
  ! grep -q lost "$FAKE/log" || fail "a database lost its setting"
}
change() { write infrastructure/environments/kind/jaeger/values.yaml "$1"; }

# --- the map of this repo -------------------------------------------------
mapfile -t known < <("$REPO/scripts/verify-all.sh" --list)
missing="$(python3 "$REPO/scripts/live-verify/suites.py" --check "$REPO/scripts/live-verify/workloads.map" "$REPO" "${known[@]}")" \
  || { echo "  FAIL no line in scripts/live-verify/workloads.map for: $missing" >&2; exit 1; }
echo "  ok   every file of this repo has a line in the map"

# --- a request ------------------------------------------------------------
branch good change 1
request
expect "a platform commit is pinned, tested and undone" 0 "success live-verify 1 of 1 suites passed"
on_main
diff - "$FAKE/log" <<END || fail "the order"
pin $COMMIT
apply kind-polaris prune=False
apply kind-polaris prune=True
apply kind-jaeger prune=False
apply kind-jaeger prune=True
suites
main
END
[[ "$(cat "$FAKE/verify")" == "--only argocd --quick from=live platform=tested" ]] || fail "verify-all.sh: $(cat "$FAKE/verify")"
[[ "$(head -1 "$FAKE/posted")" == *" pending live-verify Running: argocd" ]] || fail "pending"
grep -q "\"value\": \"live-verify (platform ${COMMIT:0:7}" "$FAKE/guard.yaml" || fail "the guard must know who holds the lock"
rm "$FAKE/verify"; poll; [[ ! -e "$FAKE/verify" ]] || fail "it ran twice"
echo "  ok   a request runs once"
request
LIVE_DRY_RUN=1 expect "a dry run posts nothing" 0 ""

ignored() { expect "$1" 0 ""; untouched; }
fresh; comment platform "/live-verify $COMMIT" 43; ignored "somebody else's comment is ignored"
fresh; comment platform "/live-verify $COMMIT" 42 2030-01-01T00:00:00Z; ignored "so is an edited one"
fresh; comment platform $'please\n'"/live-verify $COMMIT"; ignored "and one with other words"
fresh; comment platform "/live-verify ${COMMIT:0:12}"; ignored "and one without the full commit"
request; pull "stranger/karchistrate-platform" "$COMMIT"; ignored "a fork is ignored"
request; pull "us/karchistrate-platform" "${COMMIT//[0-9]/0}"; ignored "a commit that isn't the head of the pull request is ignored"
request; BRANCH=main pull "us/karchistrate-platform" "$COMMIT"; ignored "and one that this branch of our repo doesn't have, whatever GitHub says"

request; echo 1 >"$FAKE/ci"
expect "while CI runs it waits" 75 ""
echo 0 >"$FAKE/ci"
jq -n '{metadata: {resourceVersion: "1"}, spec: {holderIdentity: "K.8", leaseDurationSeconds: 300, renewTime: (now | strftime("%Y-%m-%dT%H:%M:%S.000000Z"))}}' >"$FAKE/lease.json"
expect "and while somebody uses the cluster" 75 ""; untouched
rm "$FAKE/lease.json"
expect "then it runs" 0 "success live-verify 1 of 1 suites passed"
request; touch "$FAKE/gh-down"; expect "without GitHub it tries again later" 75 ""

# --- what it reports ------------------------------------------------------
request; echo 1 >"$FAKE/rc"
suites '{"name": "argocd", "result": "passed", "failures": []}' '{"name": "04-registry", "result": "failed", "changes": {},
  "stages": [{"name": "verify", "result": "failed"}], "failures": ["verify: bob is refused with 200 hunter2", "verify: Error: Keycloak said alice"]}'
expect "a failure has the names of suite, stage and check, and nothing that the cluster said" 0 \
  "failure live-verify 1 of 2 suites passed. Failed: 04-registry verify bob is refused with …; 04-registry verify stopped with an error"
on_main
request; echo 1 >"$FAKE/rc"
suites "$(jq -nc 'range(9) | {name: "04-registry-\(.)", result: "failed", changes: {}, stages: [{name: "verify", result: "failed"}], failures: ["verify: exit code 1"]}')"
poll || fail "a long result"
text="$(tail -1 "$FAKE/posted" | sed 's/.*live-verify //')"
[[ "$text" == "0 of 9 suites passed. Failed: 04-registry-0 "*… && "${#text}" == 140 ]] || fail "GitHub refuses more than 140 characters"
echo "  ok   a long result is cut to what GitHub takes"

N=0
says() { # <description> <status> <command>...: for a branch of its own
  local description="$1" status="$2"; shift 2
  branch "b$((++N))" "$@"; request; expect "$description" 0 "$status"
}
says "docs need no suite and no cluster" "success live-verify Nothing here changes the kind cluster, so no suite ran." write docs/x.md x; untouched
upgrade="error live-verify Not run: an upgrade of a product with data can't be undone. Back up, merge, then run its suites."
says "a new chart of a product with data is refused" "$upgrade" write infrastructure/charts/polaris/Chart.yaml x; untouched
says "and so is a new version in its values" "$upgrade" write infrastructure/environments/kind/polaris/values.yaml 'tag: "2"'; untouched
images() { # <as one string> <registry> <repository> <tag>: a product with data that writes images both ways
  write infrastructure/environments/kind/polaris/images.yaml "$(printf 'db: "%s/db:%s"\nproxy:\n  registry: "%s"\n  repository: "%s"\n  tag: "%s"' "$1" "$4" "$2" "$3" "$4")"
}
g -C "$TMP/platform" checkout main
(cd "$TMP/platform"; write infrastructure/environments/kind/settings.yaml $'global:\n  settings:\n    registry: ghcr.io/org/images # of all'
  images ghcr.io/org/images ghcr.io org/images/proxy 1; g add -A; g commit -m images)
# shellcheck disable=SC2016  # the setting's name, not its value
setting='${settings.registry}'
says "but not the same image, written with a setting" "success live-verify 1 of 1 suites passed" images "$setting" "$setting" proxy 1; on_main
says "a new version of it is" "$upgrade" images "$setting" "$setting" proxy 2; untouched
says "and another image" "$upgrade" images "$setting" "$setting" other 1; untouched
says "but not another setting" "success live-verify 1 of 1 suites passed" write infrastructure/environments/kind/polaris/other.yaml 'replicas: 2'; on_main
partly="error live-verify 1 of 1 suites passed. Changed paths that this can't test: 1"
says "a database stays on main, and what that leaves out is reported" "$partly" write infrastructure/environments/kind/polaris/kind-polaris-db/db-values.yaml 'size: 2'; on_main
says "so is what a person deploys" "$partly" write kind/x.yaml x
says "and a path that the map doesn't know" "$partly" write new/thing.yaml x
grep -q '^  new/thing.yaml$' "$TMP/output" || fail "the log names it"
grep -q -- '--only argocd,spark-smoke,.*,11-kafka-markets --quick' "$FAKE/verify" || fail "and every suite runs"
says "a branch that removes an Application is refused" \
  "error live-verify Not run: the branch removes an Application, and testing that would delete its data." rm "$SETS/kind-jaeger.yaml"; untouched
branch old change 2; g commit --allow-empty -m newer; request
expect "a branch without the newest main is refused" 0 "error live-verify Not run: the branch doesn't have the newest commit of main. Rebase it first."; untouched

# --- a platform that renders its ApplicationSets (its docs/adr/0013) -------
chart() {
  mkdir -p "$CHART/templates" "$CHART/kind"; g mv "$SETS" "$CHART/kind/appsets"
  printf 'apiVersion: v2\nname: environments\nversion: 0.1.0\n' >"$CHART/Chart.yaml"
  printf 'global: {settings: {domain: default.example, new: yes, revision: main}}\n' >"$CHART/kind/settings.yaml"
  cat >"$CHART/templates/sets.yaml" <<'END'
{{- range $path, $_ := .Files.Glob (printf "%s/appsets/*.yaml" .Values.environment) }}
{{- $set := $.Files.Get $path | fromYaml }}
{{- $_ := set $set.metadata "labels" (dict "settings" (printf "%s %v" $.Values.settings.domain $.Values.settings.new)) }}
{{- range (first $set.spec.generators).list.elements }}
{{- $_ := unset (set . "sources" (list (dict "targetRevision" $.Values.settings.revision "path" .path))) "targetRevision" }}
{{- end }}
---
{{ toJson $set }}
{{- end }}
END
}
settings_are() { [[ "$(jq -r '.sets["kind-jaeger"].metadata.labels.settings' "$FAKE/argocd.json")" == "$1" ]] || fail "the settings: $(jq -c .sets "$FAKE/argocd.json")"; }
CHART=infrastructure/environments
branch chart chart; request
expect "a setting that Argo CD doesn't have yet comes from the commit" 0 "error live-verify 1 of 1 suites passed. Changed paths that this can't test: 1"; on_main
settings_are "platform.example.test yes"
[[ "$(grep -c 'prune=True' "$FAKE/log")" == 2 ]] || fail "each tier once"
request; jq '.root.spec.source.helm.valuesObject = {environment: "kind", settings: {domain: "live.example", revision: "main"}}' "$FAKE/argocd.json" >"$FAKE/new" && mv "$FAKE/new" "$FAKE/argocd.json"
expect "and with the installation's when it has" 0 "error live-verify 1 of 1 suites passed. Changed paths that this can't test: 1"; on_main
settings_are "live.example yes"
request; jq '.root.spec.source.helm = {parameters: [{name: "commit", value: "$ARGOCD_APP_REVISION"}], valuesObject: {environment: "kind", settings: {domain: "live.example", revision: "main"}}}' "$FAKE/argocd.json" >"$FAKE/new" && mv "$FAKE/new" "$FAKE/argocd.json"
expect "and back on main means on its commit, if that is what the root passes on" 0 "error live-verify 1 of 1 suites passed. Changed paths that this can't test: 1"; on_main

# --- and always back to main ----------------------------------------------
confirmed() { jq '.metadata.annotations["argocd.argoproj.io/sync-options"] = "Prune=confirm"' "$1" >"$TMP/set" && mv "$TMP/set" "$1"; }
new_tier() { appset kafka 2 kind-kafka; confirmed "$SETS/kind-kafka.yaml"; confirmed "$SETS/kind-jaeger.yaml"; }
branch new-tier new_tier; request
expect "a new tier goes again without a person who confirms it" 0 "success live-verify 1 of 1 suites passed"; on_main
[[ "$(jq -c '[.sets[].metadata | select(.annotations["argocd.argoproj.io/sync-options"]) | .name]' "$FAKE/argocd.json")" == '["kind-jaeger"]' ]] || fail "only of a new tier"
branch bad change 3
request; touch "$FAKE/dooms"
expect "what would delete data stops before it does" 0 "error live-verify Not run: the branch deletes a volume, namespace, CRD, database or topic."; on_main
[[ "$(grep -c prune=True "$FAKE/log")" == 0 ]] || fail "it pruned"
request; echo hook >"$FAKE/dooms"
expect "so does a hook that wasn't listed before the pin" 0 "error live-verify Not run: the branch deletes a volume, namespace, CRD, database or topic."; on_main
request; touch "$FAKE/sick"
expect "a commit that doesn't become healthy fails" 0 "failure live-verify The Applications didn't become healthy on this commit, so no suite ran."; on_main

hang() {
  request; touch "$FAKE/hang"
  "$TMP/work/scripts/live-verify.sh" poll >"$TMP/output" 2>&1 & pid=$!
  for _ in $(seq 100); do [[ -e "$FAKE/running" ]] && break; sleep 0.1; done
}
hang; kill "$pid"; wait "$pid" || true
is "a stop tears the example down and goes back to main" "error live-verify Stopped before the end."; on_main
grep -q torn-down "$FAKE/log" || fail "torn down"
hang; kill -9 "$pid"; wait "$pid" 2>/dev/null || true; rm "$FAKE/hang"
[[ "$(jq -r '.root.metadata.annotations[]' "$FAKE/argocd.json")" == "$COMMIT" ]] || fail "the test needs a pinned cluster"
expect "after a crash the next poll goes back to main and says so" 0 "error live-verify Stopped before the end."; on_main

# --- this repo ------------------------------------------------------------
cd "$TMP/work"; g checkout -b own; echo x >>examples/04-registry/verify.sh; g commit -am two; COMMIT="$("$GIT" rev-parse HEAD)" BRANCH=own; g checkout main
fresh; comment workloads "/live-verify $COMMIT"
expect "a workloads commit runs its own scripts, without a pin" 0 "success live-verify 1 of 1 suites passed"
[[ "$(cat "$FAKE/verify")" == "--only argocd,04-registry --quick from=tested platform=live" && "$(cat "$FAKE/log")" == suites ]] || fail "verify-all.sh: $(cat "$FAKE/verify")"
