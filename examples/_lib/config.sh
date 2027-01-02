# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Shared settings and helpers for every example. Sourced by the other _lib
# files; every setting can be overridden from the environment.
#
#   EX_LABEL_DOMAIN       label domain; every example object carries
#                         <domain>/name=<NN-name>   (examples.platform.karchistrate.dev)
#   EX_ALLOWED_CONTEXTS   kube contexts examples may touch, space separated
#                         (kind-karchistrate)
#   EX_REPO_URL           the Git URL Argo CD syncs from
#   EX_REVISION           branch/tag/SHA to sync (default: see ex_revision)
#   EX_ARGOCD_NAMESPACE   argocd
#   EX_TENANT             the platform's tenant that the examples are (examples): tenant.sh
#   EX_ARGOCD_PROJECT     the AppProject: tenant-<tenant>. For an example that isn't a unit of the tenant
#                         yet (07 and 11), the old one (examples)
#   EX_TIMEOUT            seconds to wait for sync/deletion (300)
#   EX_QUICK              1: verify.sh skips what only waits for a long time
#                         (08-approval-gate's 30 minutes) and says so (0)
#   EX_ROOT_APP           the Application that deploys the platform's ApplicationSets. Its settings are
#                         the platform's: see ex_settings
#   EX_DOMAIN             the platform's domain, as in https://iam.<domain>. Read from the cluster by
#                         ex_settings. Only tests without a cluster, and render.sh, set it
#   EX_PIN_ANNOTATION     on EX_ROOT_APP: the commit that scripts/live-verify.sh has pinned
#                         the platform to, only while it tests a branch
#   KARCHISTRATE_PLATFORM_DIR  platform clone, for its helper scripts
#                         (../karchistrate-platform next to this repo)
# ---------------------------------------------------------------------------

[[ -n "${_EX_CONFIG_LOADED:-}" ]] && return 0
_EX_CONFIG_LOADED=1

EX_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EX_REPO_ROOT="$(cd "$EX_LIB_DIR/../.." && pwd)"

: "${EX_LABEL_DOMAIN:=examples.platform.karchistrate.dev}"
EX_NAME_LABEL="$EX_LABEL_DOMAIN/name"
: "${EX_ALLOWED_CONTEXTS:=kind-karchistrate}"
: "${EX_REPO_URL:=https://github.com/karchistrate/karchistrate-workloads.git}"
: "${EX_REVISION:=}"
: "${EX_ARGOCD_NAMESPACE:=argocd}"
: "${EX_TENANT:=examples}"
: "${EX_ROOT_APP:=kind-applicationsets}"
: "${EX_PIN_ANNOTATION:=platform.karchistrate.dev/live-verify}"
: "${EX_DESTINATION_SERVER:=https://kubernetes.default.svc}"
: "${EX_TIMEOUT:=300}"
: "${EX_QUICK:=0}"
: "${KARCHISTRATE_PLATFORM_DIR:=$EX_REPO_ROOT/../karchistrate-platform}"

ex_log()  { printf '==> %s\n' "$*" >&2; }
ex_ok()   { printf '  ok   %s\n' "$*" >&2; }
ex_skip() { printf '  skip %s\n' "$*" >&2; }
ex_warn() { printf 'Warning: %s\n' "$*" >&2; }
ex_die()  { printf 'Error: %s\n' "$*" >&2; exit 1; }

ex_require() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || ex_die "'$cmd' is required but not installed."
  done
}

# ex_context: an error unless the current kube context is in EX_ALLOWED_CONTEXTS.
ex_context() {
  local ctx allowed
  ctx="$(kubectl config current-context 2>/dev/null)" || ex_die "no current kube context (KUBECONFIG=${KUBECONFIG:-~/.kube/config})."
  for allowed in $EX_ALLOWED_CONTEXTS; do
    [[ "$ctx" != "$allowed" ]] || return 0
  done
  ex_die "kube context '$ctx' is not in EX_ALLOWED_CONTEXTS ($EX_ALLOWED_CONTEXTS). Examples run on kind only."
}

# ex_settings: whose platform this is. No example knows a domain. It comes from the settings that the
# platform on the cluster was deployed with, which are in its root Application. Sets
#   EX_DOMAIN and the addresses made of it: EX_OIDC_ISSUER, EX_KAFKA_TOKEN_ENDPOINT, EX_REGISTRY_URL
#   SETTINGS_FILE   the same settings as a file, for the platform's own scripts. Whatever the caller had
#                   there is about another platform, or the same
# ex_init and ex_guard call it. A script that uses neither calls it before the first address.
ex_settings() {
  local settings dir file
  if [[ -z "${EX_DOMAIN:-}" ]]; then
    ex_require kubectl jq
    ex_context
    settings="$(kubectl -n "$EX_ARGOCD_NAMESPACE" get application "$EX_ROOT_APP" -o json 2>/dev/null \
      | jq -ce '.spec.source.helm.valuesObject.settings | select(.domain // "" != "")')" && [[ -n "$settings" ]] \
      || ex_die "cannot read the platform's settings from Application $EX_ARGOCD_NAMESPACE/$EX_ROOT_APP. Is the platform deployed on this cluster?"
    EX_DOMAIN="$(jq -r .domain <<<"$settings")"
    dir="${XDG_STATE_HOME:-$HOME/.local/state}/karchistrate/examples"
    # Named by its content, so runs against two clusters don't overwrite each other's file.
    file="$dir/settings-$(cksum <<<"$settings" | cut -d' ' -f1).yaml"
    mkdir -p "$dir"
    jq '{global: {settings: .}}' <<<"$settings" >"$file.$$" && mv "$file.$$" "$file"
    export SETTINGS_FILE="$file"
  fi
  : "${EX_OIDC_ISSUER:=https://iam.$EX_DOMAIN/realms/platform}"
  : "${EX_KAFKA_TOKEN_ENDPOINT:=$EX_OIDC_ISSUER/protocol/openid-connect/token}"
  : "${EX_REGISTRY_URL:=https://agentregistry.$EX_DOMAIN}"
}

# ex_fill <file>: the file with ${settings.domain} filled in, as the platform does with its own files.
# For what kubectl applies. What Argo CD deploys gets the domain from ex_app_options (argocd.sh).
ex_fill() { sed "s|\${settings\.domain}|$EX_DOMAIN|g" "$1"; }

# ex_init <example-dir>: sets EX_NAME (NN-name), EX_NAMESPACE (ex-NN-name), EX_APP (its Argo CD
# Application), and the platform's settings (ex_settings). Names outside of Argo CD, like those of
# its users in Keycloak, begin with EX_NAMESPACE.
ex_init() {
  EX_DIR="$(cd "$1" && pwd)"
  EX_NAME="$(basename "$EX_DIR")"
  [[ "$EX_NAME" =~ ^[0-9]{2}-[a-z0-9-]+$ ]] || ex_die "example folder '$EX_NAME' must be named <NN>-<name>."
  EX_NAMESPACE="ex-$EX_NAME"
  # An example without a folder manifests/ is the tenant's (tenant.sh).
  # shellcheck disable=SC2034 # tenant.sh uses EX_UNITS
  if [[ ! -d "$EX_DIR/manifests" ]]; then
    EX_APP="$EX_TENANT-$EX_NAME"
    : "${EX_ARGOCD_PROJECT:=tenant-$EX_TENANT}"
    EX_UNITS=("$EX_NAME")
  else
    EX_APP="ex-$EX_NAME"
    : "${EX_ARGOCD_PROJECT:=examples}"
    EX_UNITS=()
  fi
  EX_SELECTOR="$EX_NAME_LABEL=$EX_NAME"
  export EX_DIR EX_NAME EX_NAMESPACE EX_APP EX_SELECTOR
  ex_settings
}

# ex_platform_script <relative path>: absolute path of a platform helper script.
ex_platform_script() {
  local path="$KARCHISTRATE_PLATFORM_DIR/$1"
  [[ -x "$path" ]] || ex_die "platform script not found: $path (clone karchistrate-platform next to this repo or set KARCHISTRATE_PLATFORM_DIR)."
  printf '%s\n' "$path"
}
