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
#   EX_ARGOCD_PROJECT     AppProject for examples (examples)
#   EX_TIMEOUT            seconds to wait for sync/deletion (300)
#   EX_QUICK              1: verify.sh skips what only waits for a long time
#                         (08-approval-gate's 30 minutes) and says so (0)
#   EX_ROOT_APP           the Application that deploys the platform's ApplicationSets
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
: "${EX_ARGOCD_PROJECT:=examples}"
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

# ex_init <example-dir>: sets EX_NAME (NN-name), EX_NAMESPACE and EX_APP (ex-NN-name).
ex_init() {
  EX_DIR="$(cd "$1" && pwd)"
  EX_NAME="$(basename "$EX_DIR")"
  [[ "$EX_NAME" =~ ^[0-9]{2}-[a-z0-9-]+$ ]] || ex_die "example folder '$EX_NAME' must be named <NN>-<name>."
  EX_NAMESPACE="ex-$EX_NAME"
  EX_APP="ex-$EX_NAME"
  EX_SELECTOR="$EX_NAME_LABEL=$EX_NAME"
  export EX_DIR EX_NAME EX_NAMESPACE EX_APP EX_SELECTOR
}

# ex_platform_script <relative path>: absolute path of a platform helper script.
ex_platform_script() {
  local path="$KARCHISTRATE_PLATFORM_DIR/$1"
  [[ -x "$path" ]] || ex_die "platform script not found: $path (clone karchistrate-platform next to this repo or set KARCHISTRATE_PLATFORM_DIR)."
  printf '%s\n' "$path"
}
