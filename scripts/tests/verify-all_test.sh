#!/usr/bin/env bash
# Tests of verify-all.sh and the cluster's lock: the real scripts in a copy of the repo with
# stand-in suites, against a stand-in cluster (fake_kubectl.py). Each stand-in script runs
# $FAKE_CLUSTER/<suite>-<script>, if a test wrote one.
# shellcheck disable=SC2016  # the plans expand their variables themselves
set -euo pipefail
TESTS="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$TESTS/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export FAKE_CLUSTER="$TMP/cluster" CALLS="$TMP/calls"
unset EX_REVISION EX_LOCK_HOLDER EX_QUICK

mkdir -p "$TMP/bin" "$TMP/repo/scripts/suites" "$TMP/repo/examples" "$TMP/platform"
printf '#!/bin/sh\nexec python3 "%s/fake_kubectl.py" "$@"\n' "$TESTS" >"$TMP/bin/kubectl"
chmod +x "$TMP/bin/kubectl"
export XDG_STATE_HOME="$TMP/home-state" PATH="$TMP/bin:$PATH" KARCHISTRATE_PLATFORM_DIR="$TMP/platform" SETTLE=0 SNAPSHOT_PAUSE=0
cp "$REPO"/scripts/{verify-all,cluster-lock}.sh "$TMP/repo/scripts/"
cp -R "$REPO/examples/_lib" "$TMP/repo/examples/"
stand_in() { # <suite> <script> <file>
  mkdir -p "$(dirname "$3")"
  cat >"$3" <<EOF
#!/usr/bin/env bash
echo "$1 $2 quick=\${EX_QUICK:-0} revision=\$EX_REVISION" >>"\$CALLS"
if [[ -f "\$FAKE_CLUSTER/$1-$2" ]]; then source "\$FAKE_CLUSTER/$1-$2"; fi
EOF
  chmod +x "$3"
}
stand_in base check "$TMP/repo/scripts/suites/10-base.sh"
for example in 00-smoke 01-two; do
  for script in deploy verify teardown; do stand_in "$example" "$script" "$TMP/repo/examples/$example/$script.sh"; done
done
git_quiet() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
git_quiet init --bare "$TMP/origin"
for dir in "$TMP/repo" "$TMP/platform"; do
  (cd "$dir" && git_quiet init && git_quiet add -A && git_quiet commit --allow-empty -m one)
done
(cd "$TMP/repo" && git_quiet remote add origin "$TMP/origin" && git_quiet push -u origin HEAD)
HEAD="$(git -C "$TMP/repo" rev-parse HEAD)"

fail() { echo "  FAIL $1" >&2; cat "$TMP/output" >&2; [[ ! -f "$TMP/out/result.json" ]] || cat "$TMP/out/result.json" >&2; exit 1; }
fresh() { # a healthy cluster, no lock, nothing planned
  rm -rf "$FAKE_CLUSTER" "$TMP/out" "$CALLS"; mkdir -p "$FAKE_CLUSTER"; : >"$CALLS"; : >"$TMP/output"
  echo '{"kafka": "Synced/Healthy"}' >"$FAKE_CLUSTER/apps.json"
  echo 'ConfigMap ns/one' >"$FAKE_CLUSTER/objects"
  echo 3 >"$FAKE_CLUSTER/restarts"
}
plan() { cat >"$FAKE_CLUSTER/$1"; } # <suite>-<script>: what it does, from stdin
run() { "$TMP/repo/scripts/verify-all.sh" --output "$TMP/out" "$@" >"$TMP/output" 2>&1; }
expect() { # <description> <exit code> <jq condition on result.json, or "none"> [option...]
  local description="$1" want="$2" condition="$3" rc=0; shift 3
  run "$@" || rc=$?
  [[ "$rc" == "$want" ]] || fail "$description (exit $rc)"
  judge "$description" "$condition"
}
judge() {
  if [[ "$2" == none ]]; then [[ ! -s "$CALLS" ]] || fail "$1 (a suite ran)"
  else jq -e "$2" "$TMP/out/result.json" >/dev/null || fail "$1"; fi
  echo "  ok   $1"
}
called() { cut -d' ' -f1,2 "$CALLS" | paste -sd, -; }
says() { grep -qE "$1" "$TMP/output" || fail "the output doesn't say: $1"; }
lock() { # <holder> <age in seconds>: held for 300 s
  jq -n --arg h "$1" --argjson age "$2" '{metadata: {resourceVersion: "7"}, spec: {holderIdentity: $h, leaseDurationSeconds: 300,
    acquireTime: "2026-01-01T00:00:00.000000Z", renewTime: (now - $age | strftime("%Y-%m-%dT%H:%M:%S.000000Z"))}}' >"$FAKE_CLUSTER/lease.json"
}
free() { [[ "$("$TMP/repo/scripts/cluster-lock.sh" status 2>/dev/null)" == free ]] || fail "the lock is not released"; }

fresh
plan 00-smoke-verify <<<'echo "  ok   a"; echo "  ok   b"; echo "  skip c"'
expect "every suite runs, and the result names both commits" 0 \
  ".result == \"passed\" and .workloads.commit == \"$HEAD\" and .platform.deployed == \"deployed-commit\"
   and [.suites[].result] == [\"passed\", \"passed\", \"passed\"] and .suites[1].checks == {ok: 2, failed: 0, skipped: 1}"
[[ "$(called)" == "base check,00-smoke deploy,00-smoke verify,00-smoke teardown,01-two deploy,01-two verify,01-two teardown" ]] || fail "order: $(called)"
grep -q "00-smoke deploy quick=0 revision=$HEAD" "$CALLS" || fail "Argo CD must deploy the commit under test"
free

fresh
plan 00-smoke-verify <<<'echo "  FAIL a grant is missing"; exit 1'
expect "a failed check fails its suite only, and its example is torn down" 1 \
  '.result == "failed" and [.suites[].result] == ["passed", "failed", "passed"] and .suites[1].failures == ["verify: a grant is missing"]'
[[ "$(called)" == *"00-smoke teardown,01-two deploy"* ]] || fail "teardown: $(called)"

fresh
plan 00-smoke-verify <<<'echo "  FAIL a grant is missing"'
expect "a failed check counts even if the script ends well" 1 '.suites[1].result == "failed"'

fresh
plan 00-smoke-deploy <<<'echo "Error: not Healthy" >&2; exit 1'
expect "after a failed deploy it doesn't verify, but tears down" 1 '.suites[1].failures == ["deploy: Error: not Healthy"]'
[[ "$(called)" == *"00-smoke deploy,00-smoke teardown,"* ]] || fail "calls: $(called)"

fresh
plan 00-smoke-verify <<<'sleep 30'
LIMIT_VERIFY=1 expect "a script that hangs is stopped" 1 '.suites[1].failures == ["verify: stopped after the limit of 1 s"]'

fresh
plan base-check <<'EOF'
echo '{"kafka": "Synced/Degraded", "ex-new": "Synced/Healthy"}' >"$FAKE_CLUSTER/apps.json"
echo 'Secret ns/two' >"$FAKE_CLUSTER/objects"
echo 5 >"$FAKE_CLUSTER/restarts"
EOF
expect "damage to the cluster fails the suite that did it, once" 1 '.suites[0].failures == [
  "Application kafka: Synced/Healthy -> Synced/Degraded", "Application ex-new: new",
  "restarted: ns/pod/main: 2 (last: OOMKilled, exit code 137, now)", "left behind: Secret ns/two", "gone: ConfigMap ns/one"]
  and [.suites[1:][].result] == ["passed", "passed"]'

fresh
seq -f 'ConfigMap ns/some-object-with-a-long-name-%g' 9000 >"$FAKE_CLUSTER/objects"
plan base-check <<<'echo "ConfigMap ns/one" >"$FAKE_CLUSTER/objects"'
expect "a result with thousands of changes is written" 1 '.suites[0].changes.gone | length == 9000'

fresh
plan base-check <<<'touch "$FAKE_CLUSTER/down"'
expect "without a cluster the other suites don't run" 1 '[.suites[].result] == ["failed", "not run", "not run"]'

fresh
expect "--quick, --only and --skip" 0 '.mode == "quick" and [.suites[].name] == ["01-two"]' --quick --only 00-smoke,01-two --skip 00-smoke
grep -q "01-two verify quick=1" "$CALLS" || fail "EX_QUICK is not passed on"
fresh
expect "an unknown suite is refused" 2 none --only 99-none

fresh
echo 'ConfigMap ex-01-two/x 01-two' >>"$FAKE_CLUSTER/objects"
expect "a deployed example is not touched" 2 none
says 'example 01-two is deployed'
expect "but the others can run" 0 '.result == "passed"' --skip 01-two

fresh
lock "K.8 verify" 10
expect "it doesn't start while somebody else has the lock" 2 none
says 'in use by K.8 verify until'
guard() { bash -c 'source "$1/examples/_lib/guard.sh"; ex_guard' _ "$TMP/repo" >"$TMP/output" 2>&1; }
! guard || fail "ex_guard must refuse the example scripts too"
EX_LOCK_HOLDER="K.8 verify" guard || fail "ex_guard must let the holder pass"
echo "  ok   ex_guard refuses everybody but the holder"
EX_LOCK_HOLDER="K.8 verify" expect "a session that has the lock can run it" 0 '.result == "passed"'
[[ "$("$TMP/repo/scripts/cluster-lock.sh" status 2>/dev/null)" == "K.8 verify until"* ]] || fail "the session must keep its lock"
fresh
lock "crashed run" 301
expect "an expired lock is taken over" 0 '.result == "passed"'
free

fresh
export_line="$("$TMP/repo/scripts/cluster-lock.sh" take "it's me" 1 2>/dev/null)"
! "$TMP/repo/scripts/cluster-lock.sh" take other >"$TMP/output" 2>&1 || fail "a second session must not get the lock"
bash -c "$export_line; '$TMP/repo/scripts/cluster-lock.sh' release" 2>/dev/null
free
echo "  ok   a session takes the lock and gives it back"

# The clock of a machine that slept for 500 s while 00-smoke's verify.sh ran.
fresh
printf '#!/bin/sh\n[ "$1" = +%%s ] && [ -e "$FAKE_CLUSTER/slept" ] && exec %s -d "+500 seconds" +%%s\nexec %s "$@"\n' \
  "$(command -v date)" "$(command -v date)" >"$TMP/bin/date"
chmod +x "$TMP/bin/date"
plan 00-smoke-verify <<<'sleep 1; touch "$FAKE_CLUSTER/slept"; sleep 6'
expect "the result says if this machine slept" 0 '[.suites[] | .asleep >= 500] == [false, true, false]' --only base,00-smoke,01-two
says 'slept for 5[0-9][0-9] s during 00-smoke'
rm "$TMP/bin/date"

# interrupted <signal>: stops the run in the middle of 00-smoke's verify.sh.
interrupted() {
  fresh
  plan 00-smoke-verify <<<'touch "$FAKE_CLUSTER/verifying"; sleep 30'
  run & local pid=$! rc=0
  for _ in $(seq 100); do [[ -e "$FAKE_CLUSTER/verifying" ]] && break; sleep 0.1; done
  # The run itself: `run &` is a subshell around it.
  kill "-$1" "$(pgrep -P "$pid" -f verify-all.sh || echo "$pid")"
  wait "$pid" || rc=$?
  [[ "$rc" == 130 ]] || fail "stopped by $1 (exit $rc)"
}
interrupted TERM
judge "a stopped run tears its example down and says what didn't run" '.result == "stopped" and [.suites[].result] == ["passed", "stopped", "not run"]'
[[ "$(called)" == *"00-smoke verify,00-smoke teardown" ]] || fail "calls: $(called)"
free
interrupted USR1
judge "a run that lost the lock stops" '.result == "stopped"'
[[ "$(called)" == *"00-smoke verify" ]] || fail "it must not touch the cluster any more: $(called)"

(cd "$TMP/repo" && git_quiet commit --allow-empty -m two)
fresh
expect "a commit that isn't pushed is refused" 2 none
says 'is not pushed'
