# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Pin the platform's Applications to one commit, and put them back to main. Sourced by
# live-verify.sh, after run-lib.sh. The caller holds the cluster's lock.
#
#   pin_read                          the live Applications into $PIN_DIR. not_now unless all of
#                                     them are Synced and Healthy on main
#   pin_untested <changed paths>      which of them belong to an Application that stays on main
#   pin_removes <clone> <commit>      the Applications that the commit no longer has
#   pin <clone> <commit>              0: all Applications run it; 1: they didn't become healthy;
#                                     3: it would delete something with data; 4: could not start
#   pin_intact <commit>               nobody has moved the pin
#   unpin                             back to main, and wait until it is healthy
#
# How: the root Application (EX_ROOT_APP) is paused, and the commit's ApplicationSets are applied
# as it would render them, with the commit as targetRevision. Undoing it needs nothing but the root: RESTORE turns its
# auto-sync on again, and SYNC asks for a sync until all is back, because auto-sync can wait for
# minutes before it heals again. unpin does that, or the Job in guard.yaml if we are gone.
#
# Some Applications stay as they are: those with a setting that only the cluster has, because Argo CD
# drops it when their source changes. The databases of a platform from before its ADR 0013 have
# one: where they archive their backups. Without it they would write to another place.
# ---------------------------------------------------------------------------

: "${PIN_TIMEOUT:=2700}" "${RESTORE_TIMEOUT:=2700}" "${PIN_PAUSE:=5}"
PIN_CHART=infrastructure/environments # platform docs/adr/0013
# What a test must not delete: it has data, or everything of its kind goes with it.
PIN_PROTECTED='^(PersistentVolumeClaim|PersistentVolume|StatefulSet|Namespace|CustomResourceDefinition|Cluster|ObjectStore|Kafka|KafkaNodePool|KafkaTopic|KeeperCluster|ClickHouseCluster|OpenSearchCluster|Keycloak)$'
RESTORE="$(jq -cn --arg key "$EX_PIN_ANNOTATION" '{metadata: {annotations: {($key): null}}, spec: {syncPolicy: {automated: {prune: true, selfHeal: true}}}}')"
# From the root Application: the request for a sync, or nothing if it is on main or syncing.
# It names what has to change. Without a list Argo CD goes on with the list of the sync before,
# which can be shorter, and stops after the first wave.
# shellcheck disable=SC2034  # for guard_start and the Job
SYNC='select(.status.sync.status != "Synced" and .operation == null and .status.operationState.phase != "Running")
  | [.status.resources[]? | select(.status != "Synced" or .requiresPruning) | {group, kind, namespace, name}] | select(. != [])
  | {operation: {initiatedBy: {username: "live-verify"}, sync: {prune: true, syncOptions: ["ServerSideApply=true"], resources: .}}}'

_pin_kubectl() { kubectl -n "$EX_ARGOCD_NAMESPACE" --request-timeout=60s "$@"; }

pin_marker() { _pin_kubectl get application "$EX_ROOT_APP" -o json | jq -r --arg key "$EX_PIN_ANNOTATION" '.metadata.annotations[$key] // ""'; }

pin_read() {
  local bad
  _pin_kubectl get applications -o json >"$PIN_DIR/apps.json" || not_now "cannot read the Applications."
  _pin_kubectl get applicationsets -o json >"$PIN_DIR/sets.json" || not_now "cannot read the ApplicationSets."
  jq -e --arg root "$EX_ROOT_APP" '.items[] | select(.metadata.name == $root) | .spec.syncPolicy.automated != null and .spec.source.targetRevision == "main"
      and .status.operationState.phase != "Running"' \
    "$PIN_DIR/apps.json" >/dev/null || not_now "$EX_ROOT_APP is paused, syncing or not on main: somebody is working on the cluster."
  bad="$(jq -r '.items[] | select(.status.sync.status != "Synced" or .status.health.status != "Healthy") | .metadata.name' "$PIN_DIR/apps.json")"
  [[ -z "$bad" ]] || not_now "not Synced and Healthy before the test: $(paste -sd' ' <<<"$bad")"
  # {application: its first source}, if a field is set there that its ApplicationSet leaves alone.
  jq -n --slurpfile sets "$PIN_DIR/sets.json" --slurpfile apps "$PIN_DIR/apps.json" '
    [$sets[0].items[].spec.ignoreApplicationDifferences[]? | .name as $name | .jsonPointers[]? | {$name, path: (split("/")[1:] | map(tonumber? // .))}] as $ignored
    | [$apps[0].items[] | . as $app | select(any($ignored[]; .name == $app.metadata.name and (.path as $path | ($app | getpath($path)) != null)))
       | {key: .metadata.name, value: .spec.sources}] | from_entries' >"$PIN_DIR/kept.json"
}

pin_untested() { # stdin: paths
  jq -Rr --slurpfile kept "$PIN_DIR/kept.json" '. as $path | [$kept[0][][]
    | ((.path // empty) as $folder | $path | startswith($folder + "/")), ((.helm.valueFiles // [])[] | ltrimstr("$values/") == $path)]
    | select(any) | $path'
}

# _pin_sets <clone> <commit>: the ApplicationSets that the root Application would have at this
# commit, one JSON object per line
_pin_sets() {
  local tree="$PIN_DIR/tree"
  rm -rf "$tree"; mkdir -p "$tree" || return 1
  git -C "$1" archive "$2" "$PIN_CHART" | tar -x -C "$tree" || return 1
  if [[ -f "$tree/$PIN_CHART/Chart.yaml" ]]; then
    # Its values: what this installation has, with the commit as the revision. A setting that the
    # commit adds comes from its own file. A root Application from before the chart has only a list.
    jq --arg root "$EX_ROOT_APP" --arg commit "$2" --argjson defaults "$(yq -o json .global.settings "$tree/$PIN_CHART/kind/settings.yaml")" '
      .items[] | select(.metadata.name == $root) | .spec.source
      | (.helm.valuesObject // {environment: "kind", include: (.directory.include // "")})
      | .settings = $defaults * (.settings // {}) * {revision: $commit}' "$PIN_DIR/apps.json" >"$PIN_DIR/values.json" || return 1
    helm template applicationsets "$tree/$PIN_CHART" --namespace "$EX_ARGOCD_NAMESPACE" -f "$PIN_DIR/values.json" >"$PIN_DIR/rendered.yaml" || return 1
  else _pin_files "$tree/$PIN_CHART/kind/applicationsets" >"$PIN_DIR/rendered.yaml" || return 1; fi
  yq -o json -I 0 'select(. != null)' "$PIN_DIR/rendered.yaml" >"$PIN_DIR/rendered" || return 1
  [[ -s "$PIN_DIR/rendered" ]] || { ex_warn "$2 has no ApplicationSets."; return 1; }
  cat "$PIN_DIR/rendered"
}

# _pin_files <folder>: the same of a commit from before the chart, which has them as plain files
_pin_files() {
  local only file
  only="$(jq -r --arg root "$EX_ROOT_APP" '.items[] | select(.metadata.name == $root) | .spec.source.directory.include // ""' "$PIN_DIR/apps.json")" || return 1
  for file in "$1"/*.yaml; do
    [[ -z "$only" ]] || grep -qxF "$(basename "$file")" <<<"$(tr -d '{} ' <<<"$only" | tr ',' '\n')" || continue
    echo ---; cat "$file"
  done
}

pin_removes() {
  local commit
  for commit in origin/main "$2"; do
    _pin_sets "$1" "$commit" >"$PIN_DIR/names" || return 1
    jq -r '.metadata.name, .spec.generators[].list.elements[].name' "$PIN_DIR/names" | sort >"$PIN_DIR/names-${commit//\//-}" || return 1
  done
  comm -23 "$PIN_DIR/names-origin-main" "$PIN_DIR/names-$2"
}

# _pin_apply <file with ApplicationSets> <commit> <prune>
_pin_apply() {
  jq -c --arg commit "$2" --argjson prune "$3" --arg root "$EX_ROOT_APP" --slurpfile kept "$PIN_DIR/kept.json" --slurpfile live "$PIN_DIR/sets.json" '
      .spec.generators[].list.elements[] |= (
        if .name | in($kept[0]) | not then .targetRevision = $commit
        elif has("sources") then .sources = $kept[0][.name] else . end)
      | .spec.template.spec.syncPolicy.automated.prune = $prune
      # Argo CD deletes an ApplicationSet only after a person has confirmed it (platform docs/adr/0013). One that
      # is not on the cluster yet is ours: nobody has data in it, and nobody is there to confirm.
      | if .metadata.name | IN($live[0].items[].metadata.name) then . else del(.metadata.annotations["argocd.argoproj.io/sync-options"]) end
      # Argo CD knows its own objects by this, and so removes a new ApplicationSet when it is back on main.
      | .metadata.annotations["argocd.argoproj.io/tracking-id"] = "\($root):argoproj.io/ApplicationSet:\(.metadata.namespace)/\(.metadata.name)"' "$1" \
    | _pin_kubectl apply --server-side --force-conflicts --field-manager=live-verify -f - >/dev/null
}

# _pin_state <commit> <prune>: stdin has names. Prints those that are not there yet:
# "<name> compare" until Argo CD has compared it with the commit, then "<name> <sync>/<health>".
_pin_state() {
  _pin_kubectl get applications -o json >"$PIN_DIR/now.json" || { echo "? no answer"; return 0; }
  jq -Rr --arg commit "$1" --argjson prune "$2" --slurpfile now "$PIN_DIR/now.json" --slurpfile kept "$PIN_DIR/kept.json" '
    . as $name | ($kept[0][$name][0].targetRevision // $commit) as $want
    | ([$now[0].items[] | select(.metadata.name == $name)] | first) as $app
    | if $app == null or ([$app.status.sync.comparedTo.sources[]?.targetRevision] | (length == 0 or any(. != $want)))
         or $app.spec.syncPolicy.automated.prune != $prune then "\($name) compare"
      elif $app.status.sync.status != "Synced" or $app.status.health.status != "Healthy" or $app.status.operationState.phase == "Running"
      then "\($name) \($app.status.sync.status)/\($app.status.health.status)" else empty end'
}

pin() { # <clone> <commit>
  local wave deadline=$((SECONDS + PIN_TIMEOUT)) waiting doomed
  _pin_sets "$1" "$2" >"$PIN_DIR/branch-sets" || return 4
  PINNED=1 # from here on unpin has something to do
  guard_start || return 4
  _pin_kubectl patch application "$EX_ROOT_APP" --type merge \
    -p "$(jq -cn --arg key "$EX_PIN_ANNOTATION" --arg commit "$2" '{metadata: {annotations: {($key): $commit}}, spec: {syncPolicy: {automated: null}}}')" >/dev/null || return 4
  # In the order of their waves, each one after the last is healthy: as after a merge.
  for wave in $(jq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "$PIN_DIR/branch-sets" | sort -nu); do
    jq -c --arg wave "$wave" 'select((.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0") == $wave)' "$PIN_DIR/branch-sets" >"$PIN_DIR/wave"
    jq -r '.spec.generators[].list.elements[].name' "$PIN_DIR/wave" >"$PIN_DIR/wave-names"
    # First without pruning: Argo CD then says what it would delete, and deletes nothing.
    # It always says so of hooks, such as the databases' ObjectStores, but never prunes them. So
    # a hook that it listed before the pin is not the commit's doing. Any other one stops the run.
    _pin_apply "$PIN_DIR/wave" "$2" false || return 1
    while :; do
      waiting="$(_pin_state "$2" false <"$PIN_DIR/wave-names" | grep -E ' compare$|no answer' || true)"
      [[ -n "$waiting" ]] || break
      _pin_wait "$waiting" "$deadline" || return 1
    done
    doomed="$(jq -r --rawfile names "$PIN_DIR/wave-names" --arg protected "$PIN_PROTECTED" --slurpfile before "$PIN_DIR/apps.json" '
      def doomed: .metadata.name as $app | .status.resources[]? | select(.requiresPruning and (.kind | test($protected))) | . + {$app};
      def id: [.app, .group, .kind, .namespace, .name];
      ([$before[0].items[] | doomed | select(.hook) | id]) as $hooks
      | .items[] | select(.metadata.name | IN($names | split("\n")[])) | doomed | select((.hook and (id | IN($hooks[]))) | not) | "\(.app): \(.kind) \(.namespace // "")/\(.name)"' "$PIN_DIR/now.json")"
    if [[ -n "$doomed" ]]; then ex_warn "the commit deletes, with its data:"$'\n'"$doomed"; return 3; fi
    # Without pruning, a deleted object would keep its tier from going on.
    _pin_apply "$PIN_DIR/wave" "$2" true || return 1
    while :; do
      waiting="$(_pin_state "$2" true <"$PIN_DIR/wave-names")"
      [[ -n "$waiting" ]] || break
      _pin_wait "$waiting" "$deadline" || return 1
    done
    ex_log "wave $wave runs ${2:0:7}: $(jq -r .metadata.name "$PIN_DIR/wave" | paste -sd' ')"
  done
}

_pin_wait() { # <who is not ready> <deadline>
  [[ -z "$STOP" ]] || return 1
  if (( SECONDS >= $2 )); then ex_warn "not ready after $PIN_TIMEOUT s:"$'\n'"$1"; return 1; fi
  sleep "$PIN_PAUSE" & wait $! || true # a signal ends it early
}

pin_intact() {
  _pin_kubectl get application "$EX_ROOT_APP" -o json \
    | jq -e --arg key "$EX_PIN_ANNOTATION" --arg commit "$1" '.metadata.annotations[$key] == $commit and .spec.syncPolicy.automated == null' >/dev/null
}

unpin() {
  local deadline=$((SECONDS + RESTORE_TIMEOUT)) left sync i
  for i in {1..10}; do
    ! _pin_kubectl patch application "$EX_ROOT_APP" --type merge -p "$RESTORE" >/dev/null || break
    (( i < 10 )) || { ex_warn "could not put Argo CD back to main. The guard does it when our lock expires."; return 1; }
    sleep "$WEEKLY_PAUSE"
  done
  ex_log "Argo CD goes back to main"
  while :; do
    # Nothing on another commit, all healthy, and the root has compared itself with main since. Its
    # Applications are then on main, or on the commit of main that it renders (platform docs/adr/0013).
    left="$(_pin_kubectl get applications -o json | tee "$PIN_DIR/after.json" | jq -r --arg root "$EX_ROOT_APP" '
      (.items[] | select(.metadata.name == $root)
        | if any(.spec.source.helm.parameters[]?; .name == "commit") then .status.sync.revision else "main" end) as $main
      | .items[]
      | (if .metadata.name == $root then "main" elif .metadata.labels["argocd.argoproj.io/environment"] != null then $main else null end) as $want
      | select(.status.sync.status != "Synced" or .status.health.status != "Healthy" or .status.operationState.phase == "Running"
          or ($want != null and ([(.spec.sources // [.spec.source])[].targetRevision, (.status.sync.comparedTo.sources // [.status.sync.comparedTo.source])[].targetRevision] | any(. != $want))))
      | .metadata.name')" || left="? no answer"
    [[ -n "$left" ]] || break
    sync="$(jq -c --arg root "$EX_ROOT_APP" ".items[] | select(.metadata.name == \$root) | $SYNC" "$PIN_DIR/after.json" 2>/dev/null)" || sync=""
    [[ -z "$sync" ]] || _pin_kubectl patch application "$EX_ROOT_APP" --type merge -p "$sync" >/dev/null || true
    if (( SECONDS >= deadline )); then ex_warn "back on main, but not healthy after $RESTORE_TIMEOUT s: $(paste -sd' ' <<<"$left")"; return 1; fi
    sleep "$PIN_PAUSE" & wait $! || true
  done
  if [[ -s "$PIN_DIR/kept.json" ]] && ! jq -en --slurpfile kept "$PIN_DIR/kept.json" --slurpfile now "$PIN_DIR/after.json" \
    '[$now[0].items[] | select(.metadata.name | in($kept[0])) | {key: .metadata.name, value: .spec.sources}] | from_entries == $kept[0]' >/dev/null; then
    ex_warn "an Application lost a setting that only the cluster had: $(jq -r 'keys | join(" ")' "$PIN_DIR/kept.json")"
    return 1
  fi
  guard_stop || return 1
  # shellcheck disable=SC2034  # read by live-verify.sh
  PINNED=0
  ex_log "Argo CD is on main again, and everything is healthy"
}

# --- the Job that puts main back if we can't --------------------------------
guard_start() {
  guard_stop || return 1
  HOLDER="$EX_LOCK_HOLDER" RESTORE="$RESTORE" SYNC="$SYNC" \
    jq '(select(.kind == "Job") | .spec.template.spec.containers[0].env[] | select(.value == "")) |= (.value = $ENV[.name])' \
      < <(yq -o json "$ROOT/scripts/live-verify/guard.yaml") \
    | _pin_kubectl apply -f - >/dev/null || return 1
  # Without it a crash would leave the cluster pinned, so nothing starts before it runs.
  _pin_kubectl wait pod -l job-name=live-verify-guard --for=condition=Ready --timeout=50s >/dev/null \
    || _pin_kubectl wait pod -l job-name=live-verify-guard --for=condition=Ready --timeout=50s >/dev/null \
    || { ex_warn "the guard Job doesn't start."; return 1; }
}
guard_stop() { _pin_kubectl delete -f "$ROOT/scripts/live-verify/guard.yaml" --ignore-not-found --cascade=foreground >/dev/null; }
