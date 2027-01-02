#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Render every unit and example for the given environments, then validate the
# output with kubeconform (portability rule 1: kind, dev and prod from the
# first PR, even though only kind is deployed).
#
#   Units:    {apps,agents,mcp,harnesses,services,systems}/<unit>/deploy/
#             A unit with deploy/ must have deploy/envs/<env>/ for EVERY env.
#             envs/<env>/kustomization.yaml -> kubectl kustomize
#             deploy/chart/ + envs/<env>/values.yaml -> helm template
#             otherwise the YAML files in envs/<env>/
#   Examples: examples/<NN-name>/deploy/envs/kind/, a unit of the tenant `examples`: a Helm chart
#             or YAML files. Rendered as the platform does it, and only for kind, where examples run.
#             The two that aren't units yet: examples/<NN-name>/{prereq,manifests}/ (kustomization.yaml if
#             present). Examples are kind-only, so the same files are rendered
#             for every env; manifests/envs/<env>/ wins if an example has it.
#             A kustomize Component below manifests/ (an optional part that
#             deploy.sh adds to the Application) is rendered once more, with it.
#
# Usage: scripts/render.sh [env...]          (default: kind dev prod)
#   CHARTS_DIR=<folder>   take the platform's charts (platform-agent-0.1.0.tgz, ...) from there, and not
#                         from their registry: to test a version before it is published (platform
#                         scripts/golden-path/package.sh)
#
# The platform's domain is a made-up one. No example may have a domain of its own (deploy.sh takes it from the
# cluster), so a placeholder that is left, or a route outside of the made-up domain, is an error.
# Argo CD must have the right to create every object of an example (its Role in prereq/).
# Output: .render/<env>/<path>.yaml (gitignored)
# Needs: kubectl, jq, yq, helm, kubeconform.
# ---------------------------------------------------------------------------
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/.render"
ENVS=("$@")
(( ${#ENVS[@]} )) || ENVS=(kind dev prod)
SCHEMAS=(
  -schema-location default
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
)

for tool in kubectl jq yq helm kubeconform; do command -v "$tool" >/dev/null || { echo "Error: $tool is required." >&2; exit 1; }; done

export EX_DOMAIN=platform.example.test
# shellcheck source=../examples/_lib/argocd.sh
source "$ROOT/examples/_lib/argocd.sh"
ex_settings

render_dir() { # <dir> -> stdout
  local dir="$1" f
  if [[ -f "$dir/kustomization.yaml" ]]; then
    kubectl kustomize "$dir"
  else
    while IFS= read -r f; do printf -- '---\n'; cat "$f"; done \
      < <(find "$dir" -type f \( -name '*.yaml' -o -name '*.yml' \) | sort)
  fi
}

# render_application <example dir> <manifests dir> [component dir name] -> stdout: what Argo CD renders
# with the options that deploy.sh puts into the Application, on a copy.
render_application() {
  local copy options rc=0
  if [[ ! -f "$2/kustomization.yaml" ]]; then render_dir "$2"; return; fi
  EX_APP_COMPONENTS=(${3:+"$3"})
  options="$(ex_app_options "$2")" || return 1
  if [[ -z "$options" ]]; then render_dir "$2"; return; fi
  copy="$(mktemp -d)"
  tar -C "$1" --exclude=./crates --exclude=./console --exclude=./experiments -cf - . | tar -C "$copy" -xf -
  jq -r 'to_entries[] | "\(.key): \(.value | tojson)"' <<<"$options" >>"$copy/${2#"$1"}/kustomization.yaml"
  kubectl kustomize "$copy/${2#"$1"}" || rc=1
  rm -rf "$copy"
  return "$rc"
}

# The platform's charts, each downloaded once.
CHARTS="${CHARTS_DIR:-}"
if [[ -z "$CHARTS" ]]; then CHARTS="$(mktemp -d)"; trap 'rm -rf "$CHARTS"' EXIT; fi

# render_unit <unit of the tenant> <its deploy/envs/kind> -> stdout: what Argo CD renders. The platform gives a chart
# these settings (platform infrastructure/charts/platform-tenant), and Argo CD gets the charts that it names.
render_unit() {
  local copy name version repository rc=0
  if [[ ! -f "$2/Chart.yaml" ]]; then render_dir "$2"; return; fi
  copy="$(mktemp -d)"
  cp -R "$2/." "$copy"
  while read -r name version repository; do
    [[ -n "$name" ]] || continue
    if [[ ! -f "$CHARTS/$name-$version.tgz" ]]; then
      helm pull "$repository/$name" --version "$version" --destination "$CHARTS" >/dev/null || { rc=1; break; }
    fi
    mkdir -p "$copy/charts" && cp "$CHARTS/$name-$version.tgz" "$copy/charts/"
  done < <(yq -N -r '.dependencies[]? | [.name, .version, .repository] | join(" ")' "$2/Chart.yaml")
  (( rc )) || helm template "$EX_TENANT-$1" "$copy" --namespace "ex-$1" --set-json "global=$(jq -nc \
    --arg domain "$EX_DOMAIN" --arg tenant "$EX_TENANT" '{platform: {environment: "kind", tenant: $tenant, domain: $domain,
      registry: "ghcr.io/karchistrate/images", snapshots: "gs://ate-snapshots/"}}')" || rc=1
  rm -rf "$copy"
  return "$rc"
}

# check_domain <rendered file>: the example took the platform's domain, everywhere.
check_domain() {
  local wrong
  wrong="$(grep -nE 'unset\.invalid|PLATFORM_ISSUER|[.]PLATFORM_DOMAIN|\$\{settings\.' "$1" || true)"
  wrong+="$(yq -N 'select(.kind == "HTTPRoute" or .kind == "GRPCRoute") | .spec.hostnames[] | select(test("[.]platform[.]example[.]test$") | not)' "$1")"
  [[ -z "$wrong" ]] || { echo "Error: ${1#"$ROOT"/} doesn't take the platform's domain: $wrong" >&2; return 1; }
}

# check_rights <example> <rendered manifests> <rendered prereq>: Argo CD may create every object. Its rights in the example's
# namespaces are the Roles `argocd-appcontroller-ns` of prereq/; without them the sync fails, which only a cluster would show.
check_rights() {
  local wrong
  wrong="$(jq -rn --arg own "ex-$1" --slurpfile objects <(yq -N -o json -I 0 'select(. != null)' "$2") \
    --slurpfile prereq <(yq -N -o json -I 0 'select(. != null)' "$3") '
    def plurals: ascii_downcase | [., . + "s", . + "es", sub("y$"; "ies")];
    [$prereq[] | select(.kind == "Role" and .metadata.name == "argocd-appcontroller-ns")] as $roles
    | $objects[] | (.metadata.namespace // $own) as $namespace
    | select($namespace == $own or any($roles[]; .metadata.namespace == $namespace))
    | (.apiVersion | if contains("/") then split("/")[0] else "" end) as $group | (.kind | plurals) as $plurals
    | select(any($roles[] | select(.metadata.namespace == $namespace) | .rules[];
        (.apiGroups | index($group) or index("*")) and (.verbs | index("create") or index("*"))
        and any(.resources[]; . == "*" or IN($plurals[]))) | not)
    | "\(.kind) \($namespace)/\(.metadata.name)"')"
  [[ -z "$wrong" ]] || { echo "Error: examples/$1/prereq gives Argo CD no right to create: ${wrong//$'\n'/, }" >&2; return 1; }
}

rendered=0 errors=0
rm -rf "$OUT"
for env in "${ENVS[@]}"; do
  mkdir -p "$OUT/$env"

  for deploy in "$ROOT"/{apps,agents,mcp,harnesses,services,systems}/*/deploy; do
    [[ -d "$deploy" ]] || continue
    unit="${deploy#"$ROOT"/}"; unit="${unit%/deploy}"
    envdir="$deploy/envs/$env"
    target="$OUT/$env/${unit//\//_}.yaml"
    if [[ ! -d "$envdir" ]]; then
      echo "Error: $unit has no deploy/envs/$env/ (every unit ships kind, dev and prod)." >&2
      errors=$((errors + 1)); continue
    fi
    if [[ -f "$envdir/kustomization.yaml" ]]; then
      kubectl kustomize "$envdir" >"$target"
    elif [[ -d "$deploy/chart" ]]; then
      helm template "$(basename "$unit")" "$deploy/chart" -f "$envdir/values.yaml" >"$target"
    else
      render_dir "$envdir" >"$target"
    fi
    rendered=$((rendered + 1))
  done

  for example in "$ROOT"/examples/[0-9][0-9]-*/; do
    [[ -d "$example" ]] || continue
    name="$(basename "$example")"
    if [[ -d "${example}deploy" ]]; then
      [[ "$env" == kind ]] || continue
      target="$OUT/kind/examples_$name.yaml"
      if render_unit "$name" "${example}deploy/envs/kind" >"$target"; then check_domain "$target" || errors=$((errors + 1))
      else echo "Error: examples/$name can't be rendered." >&2; errors=$((errors + 1)); fi
      rendered=$((rendered + 1))
      continue
    fi
    for part in prereq manifests; do
      dir="$example$part"
      [[ "$part" == manifests && -d "$dir/envs/$env" ]] && dir="$dir/envs/$env"
      [[ -d "$dir" ]] || continue
      target="$OUT/$env/examples_${name}_$part.yaml"
      if [[ "$part" == prereq ]]; then ex_prereq_files "$dir" >"$target"; else render_application "$example" "$dir" >"$target"; fi
      check_domain "$target" || errors=$((errors + 1))
      if [[ "$part" == manifests ]]; then check_rights "$name" "$target" "$OUT/$env/examples_${name}_prereq.yaml" || errors=$((errors + 1)); fi
      rendered=$((rendered + 1))
    done
    for component in "$example"manifests/*/kustomization.yaml; do
      grep -qs '^kind: Component$' "$component" || continue
      part="$(basename "$(dirname "$component")")"
      target="$OUT/$env/examples_${name}_manifests_$part.yaml"
      render_application "$example" "${example}manifests" "$part" >"$target"
      check_domain "$target" || errors=$((errors + 1))
      check_rights "$name" "$target" "$OUT/$env/examples_${name}_prereq.yaml" || errors=$((errors + 1))
      rendered=$((rendered + 1))
    done
  done
done

echo "==> Rendered $rendered bundle(s) for: ${ENVS[*]}"
(( errors == 0 )) || { echo "Error: $errors unit(s) or example(s) failed." >&2; exit 1; }
(( rendered > 0 )) || exit 0

echo "==> kubeconform (strict; CRDs without a published schema are skipped and listed)"
kubeconform -strict -summary -ignore-missing-schemas -output text "${SCHEMAS[@]}" "$OUT"
