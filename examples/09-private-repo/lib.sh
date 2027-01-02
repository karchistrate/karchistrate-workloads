# shellcheck shell=bash
# shellcheck disable=SC2034  # settings read by deploy.sh, verify.sh and teardown.sh
# Shared by deploy.sh, verify.sh and teardown.sh of example 09-private-repo.
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../_lib" && pwd)"
# shellcheck source=../_lib/guard.sh
source "$LIB/guard.sh"
# shellcheck source=../_lib/tenant.sh
source "$LIB/tenant.sh"
# shellcheck source=../_lib/leftovers.sh
source "$LIB/leftovers.sh"

ex_init "$(dirname "${BASH_SOURCE[0]}")"

GIT_NAMESPACE="ex-09-git"
GIT_HOST="git.$GIT_NAMESPACE.svc.cluster.local"
# As in the tenant's document (examples/_tenants/kind/examples/tenant.yaml).
GIT_URL="https://$GIT_HOST:8443/private.git"
GIT_UNIT="apps/$EX_NAME"
# Argo CD's credential for this repo and no other, usable only in the tenant's project.
CREDENTIAL="repo-tenant-$EX_TENANT-09-private"
TENANT_LABEL="platform.karchistrate.dev/tenant"
CERTIFICATES="argocd-tls-certs-cm"

argo() { kubectl -n "$EX_ARGOCD_NAMESPACE" "$@"; }
in_git() { kubectl -n "$GIT_NAMESPACE" exec -i deploy/git -- "$@"; }
secret_value() { # <namespace> <Secret> <key>: empty if it isn't there
  kubectl -n "$1" get secret "$2" -o json 2>/dev/null | jq -r --arg key "$3" '.data[$key] // "" | @base64d' || true
}

# push <value>: a new commit on main of the private repo, whose ConfigMap has this value. Sets EX_REVISION_SHA,
# which ex_app_wait waits for.
push() {
  local dir file
  dir="$(mktemp -d)"
  cp -R "$EX_DIR/repo/." "$dir"
  file="$dir/$GIT_UNIT/deploy/envs/kind/configmap.yaml"
  jq -rn --rawfile file "$file" --arg value "$1" '$file | sub("@VALUE@"; $value)' >"$file.new" && mv "$file.new" "$file"
  git -C "$dir" init -q -b main
  git -C "$dir" add -A
  git -C "$dir" -c user.name=example -c user.email=example@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -q -m "The unit"
  EX_REVISION_SHA="$(git -C "$dir" rev-parse HEAD)"
  # Unpacked beside the repo and then put in its place, so nobody reads half of it.
  git clone -q --bare "$dir" "$dir/private.git"
  # shellcheck disable=SC2016  # for the shell in the pod
  tar -C "$dir" -cf - private.git | in_git sh -c 'rm -rf /repos/new && mkdir /repos/new && tar -C /repos/new -xf - \
    && rm -rf /repos/private.git && mv /repos/new/private.git /repos/ && rmdir /repos/new'
  rm -rf "$dir"
}

# unit_deploy: the unit at main of the private repo, and wait until it has the last push.
unit_deploy() {
  EX_REVISION=main
  ex_log "Deploying $EX_APP (project $EX_ARGOCD_PROJECT, $GIT_UNIT of $GIT_URL)"
  # --plain: only the cluster can read the repo, so the script can't look for a Chart.yaml.
  "$(ex_platform_script "$EX_ON_DEMAND")" deploy "$EX_TENANT" "$GIT_UNIT" --revision main --plain >/dev/null \
    || ex_die "$EX_ON_DEMAND couldn't deploy $GIT_UNIT."
  ex_app_wait "$EX_TIMEOUT"
}

# git_status [password]: the HTTP status that the Git server gives a client that wants to read the repo.
# The password goes through stdin, so no process list shows it.
git_status() {
  local config="silent"
  [[ $# -eq 0 ]] || config="user = \"git:$1\""
  in_git curl --config - -s -o /dev/null -w '%{http_code}' --cacert /tls/tls.crt --resolve "$GIT_HOST:8443:127.0.0.1" \
    "$GIT_URL/info/refs?service=git-upload-pack" <<<"$config"
}

# What is left outside of the example's own namespaces.
ex_extra_leftovers() {
  argo get secret "$CREDENTIAL" --ignore-not-found -o name | sed "s|^|$EX_ARGOCD_NAMESPACE |"
  argo get configmap "$CERTIFICATES" -o json | jq -r --arg host "$GIT_HOST" 'select(.data[$host]) | "certificate of \($host) in \(.metadata.name)"'
  kubectl get namespace "$GIT_NAMESPACE" --ignore-not-found -o name
}
