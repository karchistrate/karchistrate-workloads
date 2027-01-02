# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Workload image helpers (docs/adr/0002-workload-images.md). Every unit or
# example that builds images lists them in an images.yaml:
#   images:
#     - name, repository, context, dockerfile, inputs: [repo paths]
#       pins: [repo paths]          the files that name the image as <repository>@sha256:<digest>. Without
#                                   it, manifests/kustomization.yaml next to images.yaml has the digest
#
#   img_files                         every images.yaml in the repo
#   img_names <images.yaml>           the image names it declares
#   img_field <images.yaml> <name> <field>
#   img_tag <images.yaml> <name> [rev] inputs-<12 hex>: SHA-256 of "<path> <git object id>"
#                                     of every input at <rev> (HEAD), sorted. Squash
#                                     merges keep the trees, so main reuses branch images.
#   img_digest <ref>                  the manifest-list digest of <ref>, empty if absent
#   img_pins <images.yaml> <name>     the files in `pins`, empty if none
#   img_pinned <images.yaml> <name>   the digest that is pinned, empty if none. Several files with different
#                                     ones: all of them
# Needs: git, yq (mikefarah), and crane or docker buildx (with registry login).
# ---------------------------------------------------------------------------

IMG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

img_die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

img_files() {
  git -C "$IMG_ROOT" ls-files --cached --others --exclude-standard '*images.yaml' | sed "s|^|$IMG_ROOT/|"
}

img_names() { yq -r '.images[].name' "$1"; }

img_field() { yq -r ".images[] | select(.name == \"$2\") | .$3" "$1"; }

img_inputs() { yq -r ".images[] | select(.name == \"$2\") | .inputs[]" "$1" | LC_ALL=C sort; }

img_tag() {
  local file="$1" name="$2" rev="${3:-HEAD}" path id lines=""
  while IFS= read -r path; do
    id="$(git -C "$IMG_ROOT" rev-parse --verify --quiet "$rev:$path")" \
      || img_die "$file: input '$path' of image '$name' does not exist at $rev."
    lines+="$path $id"$'\n'
  done < <(img_inputs "$file" "$name")
  [[ -n "$lines" ]] || img_die "$file: image '$name' has no inputs."
  printf 'inputs-%s\n' "$(printf '%s' "$lines" | sha256sum | cut -c1-12)"
}

img_digest() {
  local ref="$1"
  if command -v crane >/dev/null 2>&1; then
    crane digest "$ref" 2>/dev/null || true
  else
    docker buildx imagetools inspect "$ref" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest // empty' || true
  fi
}

img_pins() { yq -r ".images[] | select(.name == \"$2\") | .pins[]?" "$1"; }

img_pinned() {
  local repo kust file pins=()
  kust="$(dirname "$1")/manifests/kustomization.yaml"
  repo="$(img_field "$1" "$2" repository)"
  mapfile -t pins < <(img_pins "$1" "$2")
  if (( ${#pins[@]} )); then
    # A file without the image counts as one that pins nothing.
    for file in "${pins[@]}"; do
      grep -oE "$repo(@sha256:[0-9a-f]{64})?" "$IMG_ROOT/$file" || echo "$file has no $repo"
    done | sed "s|^$repo@||" | sort -u | paste -sd' '
  elif [[ -f "$kust" ]]; then
    REPO="$repo" yq -r '.images[]? | select(.name == strenv(REPO)) | .digest // ""' "$kust"
  fi
}
