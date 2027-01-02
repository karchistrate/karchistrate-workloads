#!/usr/bin/env bash
# Tests of fresh-run.sh: the real script against stand-ins of docker, kind, kubectl, curl, unshare,
# gh, the platform's quickstart.sh and verify-all.sh. No network, no cluster, no issue.
# The script runs everything without the caller's environment, so the stand-ins have $STATE written in.
# shellcheck disable=SC2015,SC2016  # fail exits; the stand-ins and the report's names are literal
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STATE="$TMP/state"
export HOME="$TMP/home" FRESH_DIR="$TMP/fresh" XDG_STATE_HOME="$TMP/logs" FRESH_PORTS=1
export CLOUDFLARE_API_TOKEN=owner KIND_PUBLIC_TLS=1 KUBECONFIG="$TMP/live-cluster" GHCR_TOKEN=owner
unset FRESH_REF FRESH_KEEP FRESH_DRY_RUN FRESH_WITHOUT FRESH_PRODUCTS FRESH_WAIT ANTHROPIC_API_KEY OPENAI_API_KEY EX_LOCK_HOLDER
RUN="$FRESH_DIR/run"
mkdir -p "$HOME" "$TMP/bin" "$TMP/work/scripts/weekly" "$TMP/platform/kind/scripts" "$TMP/platform/scripts/"{staging,lib} "$FRESH_DIR"
stub() { { printf '#!/usr/bin/env bash\nSTATE=%q RUN=%q\n' "$STATE" "$RUN"; cat; } >"$1"; chmod +x "$1"; }

stub "$TMP/bin/docker" <<'END'
case "$*" in
  info*) [[ ! -e "$STATE/docker-off" ]] ;;
  ps*) cat "$STATE/nodes" 2>/dev/null || true ;;
  *'"volume"'*) echo volume-1 ;;
  inspect*) cat "$STATE/mounts" ;;
  "volume inspect"*) [[ -e "$STATE/volume-stays" ]] ;;
esac
END
stub "$TMP/bin/kind" <<'END'
echo "kind $*" >>"$STATE/calls"
[[ -e "$STATE/cluster-stays" ]] || rm -f "$STATE/nodes"
END
stub "$TMP/bin/unshare" <<'END'
[[ ! -e "$STATE/no-namespaces" ]] || exit 1
shift 2; exec "$@"
END
stub "$TMP/bin/mount" <<<'[[ "$*" == "--bind $RUN/hosts /etc/hosts" ]]'
stub "$TMP/bin/kubectl" <<'END'
case "$*" in
  "config view"*) cat "$STATE/server" ;;
  "config current-context") echo kind-karchistrate ;;
  *"get application kind-applicationsets"*) echo '{"spec": {"source": {"helm": {"valuesObject": {"settings": {"domain": "platform.example.test"}}}}}}' ;;
  *applicationsets*) sed 's#^#applicationset.argoproj.io/kind-#' "$STATE/applicationsets" ;;
  *"get secret keycloak-local-vault"*) printf secret-password | base64 ;;
esac
END
stub "$TMP/bin/curl" <<'END'
case "$*" in
  *auth/login) echo '<form id="f" action="https://iam/login?a=1&amp;b=2">' ;;
  *userinfo) if [[ -e "$STATE/no-session" ]]; then echo '{}'; else echo '{"loggedIn": true}'; fi ;;
esac
END
stub "$TMP/bin/gh" <<'END'
if [[ "$*" == "issue list"* ]]; then echo '[]'; exit; fi
echo "$*" >>"$STATE/gh"; cat "${@: -1}" >>"$STATE/posted"
END
export PATH="$TMP/bin:$PATH"

stub "$TMP/platform/kind/scripts/quickstart.sh" <<'END'
if [[ "$1" == hosts ]]; then
  if [[ -e "$STATE/names-elsewhere" ]]; then echo "iam resolves to 192.0.2.7" >&2; exit 1; fi
  exit 0
fi
echo "quickstart $*" >>"$STATE/calls"; env >"$STATE/env"
echo node-1 >"$STATE/nodes"; echo "$RUN/karchistrate-platform/local_mount" >"$STATE/mounts"
mkdir -p "$HOME/.local/state/karchistrate/tls" "$(dirname "$0")/../../local_mount/data"
echo ca >"$HOME/.local/state/karchistrate/tls/ca.crt"
echo 'applicationSets: {products: [light]}' >"$HOME/.local/state/karchistrate/quickstart-values.yaml"
if [[ -e "$STATE/hang" ]]; then touch "$STATE/running"; sleep 30; fi
cat "$STATE/warnings" 2>/dev/null
exit "$(cat "$STATE/up-rc")"
END
# The platform's chart: what is deployed with these values.
stub "$TMP/platform/scripts/staging/render-apps.sh" <<'END'
[[ ! -e "$STATE/no-render" ]] || { echo "Error: no such product" >&2; exit 1; }
[[ "$1 $2" == "sets kind" && "$(yq '.applicationSets.products[0]' "$3")" == light ]] || exit 1
printf -- '---\nmetadata: {name: kind-%s}\n' keycloak kagent
END
stub "$TMP/platform/scripts/lib/settings.sh" <<'END'
[[ "$*" == "setting models.default" ]] && cat "$STATE/provider"
END
cp "$REPO/scripts/"{fresh-run,run-lib}.sh "$TMP/work/scripts/"
cp "$REPO/scripts/weekly/report.py" "$TMP/work/scripts/weekly/"
cp -R "$REPO/scripts/fresh" "$TMP/work/scripts/"
mkdir "$TMP/work/examples"; cp -R "$REPO/examples/_lib" "$TMP/work/examples/"
stub "$TMP/work/scripts/verify-all.sh" <<'END'
echo "verify-all ${*:3}" >>"$STATE/calls"
[[ "$(cat "$STATE/verify-rc")" != 2 ]] || exit 2
jq -n --argjson rc "$(cat "$STATE/verify-rc")" '{result: (if $rc == 0 then "passed" else "failed" end), workloads: {commit: ("a" * 40)},
  platform: {deployed: ("b" * 40)}, suites: [{name: "argocd", result: (if $rc == 0 then "passed" else "failed" end), stages: [], failures: []}]}' >"$2/result.json"
exit "$(cat "$STATE/verify-rc")"
END
git_quiet() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
for repo in work platform; do
  (cd "$TMP/$repo" && git_quiet init && git_quiet add -A && git_quiet commit -m one && git_quiet branch topic)
done
git_quiet clone "$TMP/work" "$FRESH_DIR/karchistrate-workloads"
git_quiet clone "$TMP/platform" "$FRESH_DIR/karchistrate-platform"

fail() { echo "  FAIL $1" >&2; cat "$TMP/output" >&2; cat "$STATE/calls" "$STATE/posted" 2>/dev/null >&2 || true; exit 1; }
fresh() {
  rm -rf "$STATE" "$RUN" "$XDG_STATE_HOME"; mkdir -p "$STATE"; : >"$TMP/output"; : >"$STATE/calls"
  echo https://0.0.0.0:6443 >"$STATE/server"; echo 0 >"$STATE/up-rc"; echo 0 >"$STATE/verify-rc"
  printf 'keycloak\nkagent\n' >"$STATE/applicationsets"; echo anthropic >"$STATE/provider"
}
expect_exit() { # <exit code> <description> [argument...]
  local want="$1" description="$2" rc=0; shift 2
  "$TMP/work/scripts/fresh-run.sh" "${@:-run}" >"$TMP/output" 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || fail "$description (exit $rc)"
  echo "  ok   $description"
}
result() { jq -e "$1" "$(find "$XDG_STATE_HOME" -name result.json)" >/dev/null || fail "result.json: $1"; }
nothing_left() { [[ ! -e "$RUN" && ! -e "$STATE/nodes" ]] || fail "something is left"; }
posted() { grep -qF "$1" "$STATE/posted" || fail "the issue doesn't say: $1"; }
says() { grep -qF "$1" "$TMP/output" || fail "the output doesn't say: $1"; }

fresh
expect_exit 0 "a run that passes creates, tests and deletes the cluster, and posts nothing"
[[ "$(cat "$STATE/calls")" == "quickstart up light --skip-host-setup
verify-all --only argocd,tokens,00-smoke,09-private-repo
kind delete cluster --name karchistrate --kubeconfig $RUN/home/.kube/config_kind" && ! -e "$STATE/gh" ]] || fail "the calls"
result '.result == "passed" and [.suites[].name] == ["fresh-cluster", "argocd"] and .suites[0].checks == {ok: 5, failed: 0, skipped: 0}
  and [.suites[0].stages[].name] == ["create", "delete"]'
nothing_left
! grep -qE 'owner|live-cluster|^ARGOCD_TARGET_REVISION' "$STATE/env" || fail "the caller's environment got through"
grep -qx "HOME=$RUN/home" "$STATE/env" && grep -qx "KUBECONFIG=$RUN/home/.kube/config_kind" "$STATE/env" || fail "its own HOME"
echo "  ok   it gets no token, no kubeconfig and no HOME of the caller"
says "01-hello-agent: no model-key"
says "07-ambient-agent: no kafka argo-workflows model-key"

fresh
ANTHROPIC_API_KEY=key expect_exit 0 "with the key of the default provider, the examples with an agent run too"
agents_ran() { grep -qx 'verify-all --only argocd,tokens,00-smoke,01-hello-agent,02-mcp-actor-jwt,03-per-user-tools,05-edge-exposure,06-egress-and-secrets,09-private-repo' "$STATE/calls"; }
agents_ran || fail "the suites"
says "opensearch-agents: no opensearch openai-key" # its embeddings are always OpenAI's
grep -qx ANTHROPIC_API_KEY=key "$STATE/env" || fail "the platform doesn't get the key"
fresh
OPENAI_API_KEY=key expect_exit 0 "with only the key of another provider, they don't"
! agents_ran || fail "the suites"
fresh; echo openai >"$STATE/provider"
OPENAI_API_KEY=key expect_exit 0 "unless the platform's default is that provider"
agents_ran || fail "the suites"

fresh; echo '==> WARNING: seeding '"'keycloak'"' failed; secret-host' >"$STATE/warnings"
expect_exit 1 "a step of the bootstrap that only warned fails the run"
posted '| fresh-cluster | create | `no step of the bootstrap gave a warning: …` |'
grep -q 'issue create.*The weekly run on a fresh cluster failed' "$STATE/gh" && ! grep -q secret-host "$STATE/posted" || fail "the issue"
nothing_left
fresh; echo 'WARNING: below the recommended memory; the first sync may be slow.' >"$STATE/warnings"
expect_exit 0 "a warning about this machine's size doesn't"

fresh; echo 1 >"$STATE/up-rc"
expect_exit 1 "a bootstrap that ends with an error fails, no suite runs, and the cluster is deleted"
! grep -q verify-all "$STATE/calls" || fail "a suite ran"
posted '`the bootstrap ends without an error: exit code …`'; nothing_left
fresh; echo keycloak >"$STATE/applicationsets"
expect_exit 1 "a product without its ApplicationSet fails"
posted '`every product has its ApplicationSet: not …`'; says "not kagent"
fresh; touch "$STATE/no-render"
expect_exit 1 "a platform that can't say what it deploys fails"
fresh; FRESH_WITHOUT=kafka expect_exit 2 "the old variable is refused, not ignored"
[[ ! -s "$STATE/calls" ]] || fail "something ran"
fresh; touch "$STATE/no-session"
expect_exit 1 "a sign-in that gives no session fails"
posted '`the seeded administrator signs in to Argo CD with Keycloak: …`'
fresh; echo 1 >"$STATE/verify-rc"
expect_exit 1 "a failed suite fails the run"
result '.suites[0].result == "passed" and .suites[1].result == "failed"'; nothing_left
fresh; echo 2 >"$STATE/verify-rc"
expect_exit 1 "suites that can't start fail the run"
posted '| fresh-cluster | check | `the suites can start: exit code …` |'
fresh; touch "$STATE/volume-stays"
expect_exit 1 "something that is left of the cluster fails the run"
posted '| fresh-cluster | delete | `nothing is left of the cluster: …` |'

fresh; echo somebodys >"$STATE/nodes"; echo /home/somebody/karchistrate-platform/local_mount >"$STATE/mounts"
expect_exit 75 "refused: a cluster of the same name that it didn't create"
[[ ! -s "$STATE/calls" && "$(cat "$STATE/nodes")" == somebodys ]] || fail "it was touched"
expect_exit 2 "and 'clean' doesn't delete that one either" clean
[[ ! -s "$STATE/calls" ]] || fail "it was touched"
fresh; touch "$STATE/names-elsewhere"
expect_exit 2 "refused: names that lead to another cluster"
[[ ! -s "$STATE/calls" ]] || fail "something was created"; nothing_left
fresh; echo https://192.0.2.7:6443 >"$STATE/server"
expect_exit 1 "no check runs if kubectl has another cluster"
! grep -q verify-all "$STATE/calls" || fail "a suite ran"
posted '`kubectl and the platform'"'"'s names lead to the new cluster`'
fresh; touch "$STATE/docker-off"
expect_exit 75 "not now: Docker is off"
fresh
python3 -c 'import socket, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(); print(s.getsockname()[1], flush=True); time.sleep(30)' >"$TMP/port" & listener=$!
for _ in {1..50}; do [[ -s "$TMP/port" ]] && break; sleep 0.1; done
FRESH_PORTS="$(cat "$TMP/port")" expect_exit 75 "not now: a port is in use"
kill "$listener"
mkdir -p "$TMP/weekly"; exec 7>"$TMP/weekly/lock"; flock 7
expect_exit 75 "not now: the weekly run is under way"
exec 7>&-; rm -r "$TMP/weekly"

fresh
FRESH_KEEP=1 expect_exit 0 "FRESH_KEEP=1 keeps the cluster"
[[ -e "$RUN" && -e "$STATE/nodes" ]] || fail "it is gone"
expect_exit 0 "and the next run deletes it first"
[[ "$(grep -c '^kind delete' "$STATE/calls")" == 2 ]] || fail "the calls"
FRESH_KEEP=1 expect_exit 0 "another one that is kept"
expect_exit 0 "is deleted by 'clean'" clean
nothing_left

fresh; echo 1 >"$STATE/verify-rc"
expect_exit 1 "a branch of the platform is deployed, and its failure is printed, not posted" run topic
grep -qx ARGOCD_TARGET_REVISION=topic "$STATE/env" && [[ ! -e "$STATE/gh" ]] || fail "the branch"
says "Would post"
fresh
expect_exit 2 "a branch that doesn't exist is refused" run none

fresh; touch "$STATE/hang"
"$TMP/work/scripts/fresh-run.sh" run >"$TMP/output" 2>&1 & pid=$!
for _ in {1..100}; do [[ -e "$STATE/running" ]] && break; sleep 0.1; done
kill "$pid"; rc=0; wait "$pid" || rc=$?
[[ "$rc" == 130 && ! -e "$STATE/gh" ]] || fail "stopped (exit $rc)"
result '.result == "stopped"'; nothing_left
echo "  ok   a stop deletes the cluster and posts nothing"

# Every suite needs a line, and only known suites have one.
diff <(sed -E '/^(#|$)/d; s/ .*//' "$REPO/scripts/fresh/needs.map" | sort) <("$REPO/scripts/verify-all.sh" --list | sort) \
  || { echo "  FAIL scripts/fresh/needs.map has a line for every suite" >&2; exit 1; }
echo "  ok   scripts/fresh/needs.map has a line for every suite"
