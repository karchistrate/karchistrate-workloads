#!/usr/bin/env bash
# Lint the whole repo with shellcheck and yamllint, and look for hard-coded domains (the same checks CI runs).
set -euo pipefail
cd "$(dirname "$0")/.."

for tool in shellcheck yamllint; do
  command -v "$tool" >/dev/null || { echo "Error: $tool is required." >&2; exit 1; }
done

mapfile -t scripts < <(git ls-files --cached --others --exclude-standard '*.sh')
echo "==> shellcheck (${#scripts[@]} files)"
(( ${#scripts[@]} == 0 )) || shellcheck -x "${scripts[@]}"

echo "==> yamllint"
yamllint --strict .

# Nobody's domain in here, also not the platform's default one, and also not in the docs: examples take it from the
# platform on the cluster (ex_settings in examples/_lib/config.sh). Labels (*.platform.karchistrate.dev) are no domains.
echo "==> no hard-coded domain"
if git grep -nIE --untracked '(kind|dev|prod)\.karchistrate\.(dev|test)\b' -- . ':!scripts/lint.sh'; then
  echo "Error: a domain of an installation, see above. Scripts: \$EX_DOMAIN. Charts: .Values.global.platform.domain. Manifests: ConfigMap platform-settings. prereq/: \${settings.domain}. Docs: <domain>." >&2
  exit 1
fi
