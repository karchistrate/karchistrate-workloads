#!/usr/bin/env bash
# Tests of ex_settings, ex_fill and ex_app_options: an example takes the domain of the platform that is deployed.
# With a stand-in kubectl. No cluster needed.
set -euo pipefail
cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin" "$TMP/manifests" "$TMP/plain"
cat >"$TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "config current-context") cat "$TMP/context" ;;
  "-n argocd get application kind-applicationsets -o json") cat "$TMP/root.json" ;;
  *) echo "the stand-in doesn't know: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$TMP/bin/kubectl"
export TMP PATH="$TMP/bin:$PATH" XDG_STATE_HOME="$TMP/state"
unset EX_DOMAIN EX_OIDC_ISSUER EX_REGISTRY_URL EX_KAFKA_TOKEN_ENDPOINT EX_ALLOWED_CONTEXTS EX_ROOT_APP EX_ARGOCD_NAMESPACE
# shellcheck source=../argocd.sh
source ./argocd.sh

is() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then echo "  ok   $1"; return; fi
  echo "  FAIL $1: '$2' expected, got '$3'" >&2; exit 1
}
refuses() { # <description> <text of the error>
  local message
  if message="$( (ex_settings) 2>&1)"; then echo "  FAIL $1: no error" >&2; exit 1; fi
  [[ "$message" == *"$2"* ]] || { echo "  FAIL $1: $message" >&2; exit 1; }
  echo "  ok   $1"
}

echo '{"spec": {"source": {"helm": {"valuesObject": {"settings": {"domain": "lab.example.test", "namePrefix": "demo"}}}}}}' >"$TMP/root.json"
echo arn:aws:eks:prod >"$TMP/context"
refuses "a context that isn't allowed is not asked" "not in EX_ALLOWED_CONTEXTS"
echo kind-karchistrate >"$TMP/context"

export SETTINGS_FILE=/somebody/elses.yaml
ex_settings
is "the domain is the platform's" lab.example.test "$EX_DOMAIN"
is "and so is the issuer" https://iam.lab.example.test/realms/platform "$EX_OIDC_ISSUER"
is "the platform's scripts get the same settings" "lab.example.test demo" \
  "$(yq -r '.global.settings | .domain + " " + .namePrefix' "$(bash -c 'printf %s "$SETTINGS_FILE"')")"

# shellcheck disable=SC2016 # a placeholder of the platform, not a variable
printf 'url: "https://a.${settings.domain}/$(X)"\n' >"$TMP/file.yaml"
# shellcheck disable=SC2016
is "prereq files are filled in" 'url: "https://a.lab.example.test/$(X)"' "$(ex_fill "$TMP/file.yaml")"

is "an example without the domain gets no patch" "" "$(ex_app_options "$TMP/plain")"
touch "$TMP/manifests/platform-settings.yaml"
is "one with the ConfigMap gets the domain" lab.example.test \
  "$(ex_app_options "$TMP/manifests" | jq -r '.patches[0].patch | fromjson | .data.domain')"
EX_APP_COMPONENTS=(clickhouse connect)
is "optional parts stay" '["clickhouse","connect"]' "$(ex_app_options "$TMP/manifests" | jq -c .components)"
is "also without a patch" '{"components":["clickhouse","connect"]}' "$(ex_app_options "$TMP/plain")"

unset EX_DOMAIN
echo '{"spec": {"source": {"path": "infrastructure"}}}' >"$TMP/root.json"
refuses "a cluster without settings is an error" "cannot read the platform's settings"
: >"$TMP/root.json"
refuses "and so is one without the platform" "Is the platform deployed"
