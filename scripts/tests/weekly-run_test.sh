#!/usr/bin/env bash
# Tests of weekly-run.sh and its report: the real scripts against stand-ins of ssh, gh,
# kubectl, getent and verify-all.sh. No network, no cluster, no issue.
# shellcheck disable=SC2016  # the stand-ins expand their variables themselves
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export STATE="$TMP/state" HOME="$TMP/home" WEEKLY_DIR="$TMP/weekly" WEEKLY_PAUSE=0 KIND_REMOTE_SSH=me@mac
export XDG_STATE_HOME="$TMP/home/state"
unset EX_LOCK_HOLDER WEEKLY_REF WEEKLY_DRY_RUN
mkdir -p "$HOME" "$TMP/bin" "$TMP/work/scripts/weekly" "$TMP/work/scripts/suites" "$TMP/work/examples/04-two" "$TMP/platform/scripts" "$WEEKLY_DIR"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$1"; chmod +x "$1"; }
stub "$TMP/bin/ssh" '[[ ! -e "$STATE/mac-off" ]] || exit 255
case "$*" in *exec\ caffeinate*) echo "start $$" >>"$STATE/ssh"; exec sleep 60 ;; esac'
stub "$TMP/bin/gh" 'if [[ "$*" == "issue list"* ]]; then [[ ! -e "$STATE/gh-down" ]] || exit 1; cat "$STATE/issues"; exit; fi
echo "$*" >>"$STATE/gh"; cat "${@: -1}" >>"$STATE/posted"'
stub "$TMP/bin/kubectl" 'case "$*" in
  *readyz*) [[ ! -e "$STATE/cluster-down" ]] ;;
  "config current-context") echo kind-karchistrate ;;
  "config view"*) echo https://192.0.2.7:6443 ;;
  *"get lease"*) cat "$STATE/lease" 2>/dev/null || true ;;
  *"get application "*) [[ ! -e "$STATE/pinned" ]] || pin="{\"platform.karchistrate.dev/live-verify\": \"abc\"}"
    echo "{\"metadata\": {\"annotations\": ${pin:-null}}, \"spec\": {\"source\": {\"helm\": {\"valuesObject\": {\"settings\": {\"domain\": \"platform.example.test\"}}}}}}" ;;
esac'
stub "$TMP/bin/getent" '[[ "$2" == 192.0.2.7 || ! -e "$STATE/other-cluster" ]] && echo "192.0.2.7 STREAM" || echo "127.0.0.1 STREAM"'
export PATH="$TMP/bin:$PATH"

cp "$REPO/scripts/"{weekly-run,cluster-lock,run-lib}.sh "$TMP/work/scripts/"
cp "$REPO/scripts/weekly/report.py" "$TMP/work/scripts/weekly/"
cp -R "$REPO/examples/_lib" "$TMP/work/examples/"
stub "$TMP/work/scripts/live-verify.sh" 'echo "live-verify $*" >>"$STATE/verify"; [[ ! -e "$STATE/stays-pinned" ]]'
stub "$TMP/work/scripts/verify-all.sh" 'echo "$*" >>"$STATE/verify"
trap "echo torn-down >>\"$STATE/verify\"; exit 130" TERM
if [[ -e "$STATE/hang" ]]; then touch "$STATE/running"; sleep 30 & wait $!; fi
mkdir -p "$2"; cp "$STATE/result" "$2/result.json"; exit "$(cat "$STATE/rc")"'
# The suite's source: the names the report may use.
cat >"$TMP/work/examples/04-two/verify.sh" <<'END'
check "the user $(name "a b") signs in at $URL" signs_in
check "no | token (401)" refused
fail "$1 (expected '$2', got '$3')"
END
echo 'check="$(ex_platform_script scripts/check.sh)"' >"$TMP/work/scripts/suites/40-db.sh"
echo 'expect "$pod: no error" 0 "$(sql)"' >"$TMP/platform/scripts/check.sh"
git_quiet() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
for repo in work platform; do
  (cd "$TMP/$repo" && git_quiet init && git_quiet add -A && git_quiet commit -m one)
done
git_quiet clone "$TMP/work" "$WEEKLY_DIR/karchistrate-workloads"
git_quiet clone "$TMP/platform" "$WEEKLY_DIR/karchistrate-platform"

fail() { echo "  FAIL $1" >&2; cat "$TMP/output" >&2; [[ ! -f "$STATE/posted" ]] || cat "$STATE/posted" >&2; exit 1; }
suites() { # <suite json>...: the result of the stand-in verify-all.sh
  jq -s '{result: (if all(.result == "passed") then "passed" else "failed" end), started: "2026-01-04T09:00:00Z",
    workloads: {commit: ("a" * 40)}, platform: {commit: ("c" * 40), deployed: ("b" * 40)}, suites: .}' <<<"$*" >"$STATE/result"
}
OK='{"name": "00-one", "result": "passed", "failures": []}'
BAD='{"name": "04-two", "result": "failed", "stages": [{"name": "deploy", "result": "passed"}, {"name": "verify", "result": "failed"}],
  "changes": {"applications": [], "restarts": [], "leftovers": ["Secret ns/token-of-alice"], "gone": []},
  "failures": ["verify: the user alice signs in at https://secret-host", "verify: no | token (401)", "verify: Error: Keycloak said alice",
    "verify: something else: hunter2", "left behind: Secret ns/token-of-alice"]}'
fresh() {
  rm -rf "$STATE"; mkdir -p "$STATE"; : >"$TMP/output"
  echo '[]' >"$STATE/issues"; echo 0 >"$STATE/rc"; suites "$OK"
}
run() { "$TMP/work/scripts/weekly-run.sh" run "$@" >"$TMP/output" 2>&1; }
expect_exit() { # <exit code> <description> [option...]
  local want="$1" description="$2" rc=0; shift 2
  run "$@" || rc=$?
  [[ "$rc" == "$want" ]] || fail "$description (exit $rc)"
  echo "  ok   $description"
}
# shellcheck disable=SC2053  # a pattern
posted() { [[ "$(cat "$STATE/gh" 2>/dev/null)" == $1 ]] || fail "gh was called with: $(cat "$STATE/gh" 2>/dev/null)"; }
no_caffeinate_left() {
  local pid
  sleep 0.3
  while read -r _ pid; do ! kill -0 "$pid" 2>/dev/null || fail "our connection is still open"; done <"$STATE/ssh"
}

fresh
expect_exit 0 "a run that passes posts nothing, and options reach verify-all.sh" --only 00-one
posted ""
grep -q -- '--only 00-one' "$STATE/verify" || fail "options"
[[ "$(wc -l <"$STATE/ssh")" == 1 ]] || fail "the Mac is kept awake once"
no_caffeinate_left

fresh; suites "$OK" "$BAD"; echo 1 >"$STATE/rc"
expect_exit 1 "a failure opens an issue"
posted "issue create*The weekly run failed*"
diff - <(sed '/^$/,$!d' "$STATE/posted") <<'END' || fail "the text of the issue"

| Suite | Stage | Failed |
|---|---|---|
| 04-two | verify | `the user … signs in at …` |
| 04-two | verify | `no \| token (401)` |
| 04-two | verify | stopped with an error |
| 04-two | verify | `a check without a public name` |
| 04-two | afterwards | `nothing is left behind` |

The logs are on the machine that ran it. Later runs are in the comments.
END
! grep -qE 'alice|secret-host|hunter2|token-of|Keycloak' "$STATE/posted" || fail "the issue quotes the cluster"
grep -q '^1 of 2 suites passed · 2026-01-04 · workloads a* · platform b*$' "$STATE/posted" || fail "the first line"
echo "  ok   the issue has names from the source, and nothing that the cluster said"

suites '{"name": "db", "result": "failed", "stages": [{"name": "check", "result": "failed"}], "changes": {},
  "failures": ["check: pod-0: no error (expected '"'0', got 'password hunter2'"')", "check: pod-1: no error (expected '"'0', got '7'"')"]}'
rm "$STATE/posted"
expect_exit 1 "a platform script's checks are named too, without what they observed"
grep -qF '| db | check | `…: no error` (×2) |' "$STATE/posted" || fail "the platform's name"

fresh; suites "$BAD"; echo 1 >"$STATE/rc"
echo '[{"number": 9, "title": "The weekly run failed"}, {"number": 7, "title": "Another"}]' >"$STATE/issues"
expect_exit 1 "while the issue is open, a failure is a comment on it"
posted "issue comment 9 *"
fresh; echo '[{"number": 9, "title": "The weekly run failed"}]' >"$STATE/issues"
expect_exit 0 "and so is the run that passes again"
posted "issue comment 9 *"

fresh; touch "$STATE/gh-down"; suites "$BAD"; echo 1 >"$STATE/rc"
expect_exit 1 "without GitHub it says how to report later"
grep -q 'weekly-run.sh report .*/result.json' "$TMP/output" || fail "the command"

for reason in mac-off cluster-down other-cluster; do
  fresh; touch "$STATE/$reason"
  expect_exit 75 "not now: $reason"
  [[ ! -e "$STATE/verify" && ! -e "$STATE/gh" ]] || fail "$reason: it must not run or post"
done
fresh
jq -n '{spec: {holderIdentity: "K.8", leaseDurationSeconds: 300, renewTime: (now | strftime("%Y-%m-%dT%H:%M:%S.000000Z"))}}' >"$STATE/lease"
expect_exit 75 "not now: somebody uses the cluster"
[[ ! -e "$STATE/verify" ]] || fail "it ran"
fresh; exec 8>"$WEEKLY_DIR/lock"; flock 8
expect_exit 75 "not now: another weekly run"
exec 8>&-

fresh; touch "$STATE/pinned"
expect_exit 0 "after a branch test that ended badly, Argo CD goes back to main first"
[[ "$(head -1 "$STATE/verify")" == "live-verify restore" && "$(wc -l <"$STATE/verify")" == 2 ]] || fail "the order"
fresh; touch "$STATE/pinned" "$STATE/stays-pinned"
expect_exit 75 "and if it can't, nothing runs"
[[ "$(wc -l <"$STATE/verify")" == 1 ]] || fail "it ran"

fresh; echo 2 >"$STATE/rc"
expect_exit 2 "a run that can't start is reported, without the reason"
grep -q '^The weekly run could not start' "$STATE/posted" || fail "the text"

fresh; touch "$STATE/hang"
"$TMP/work/scripts/weekly-run.sh" run >"$TMP/output" 2>&1 & pid=$!
for _ in $(seq 100); do [[ -e "$STATE/running" ]] && break; sleep 0.1; done
kill "$pid"; rc=0; wait "$pid" || rc=$?
[[ "$rc" == 130 && "$(tail -1 "$STATE/verify")" == torn-down && ! -e "$STATE/gh" ]] || fail "stopped (exit $rc)"
no_caffeinate_left
echo "  ok   a stop reaches verify-all.sh, ends our caffeinate and posts nothing"

(cd "$TMP/work" && sed -i 's/^TITLE=.*/TITLE="Changed"/' scripts/weekly-run.sh && git_quiet commit -am two && git_quiet checkout -b other)
fresh; suites "$BAD"; echo 1 >"$STATE/rc"
expect_exit 1 "it updates its clone first, and runs the new version"
posted "issue create*Changed*"
fresh
WEEKLY_REF=none expect_exit 2 "a branch that doesn't exist is refused"
