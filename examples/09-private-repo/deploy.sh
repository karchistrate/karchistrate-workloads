#!/usr/bin/env bash
# Deploy example 09-private-repo: a Git server with a private repo, Argo CD's credential for it, and the
# unit in it, as the tenant's. Idempotent; each run pushes a new value.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

ex_guard
ex_tenant_ready
ex_require git openssl tar
argo get configmap "$CERTIFICATES" >/dev/null || ex_die "Argo CD has no ConfigMap $CERTIFICATES."
umask 077
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

ex_log "The Git server $GIT_HOST, which stands for a team's own Git host"
secret_value "$GIT_NAMESPACE" git-server token | tr -d '\n' >"$WORK/token"
secret_value "$GIT_NAMESPACE" git-server tls.crt >"$WORK/tls.crt"
if [[ ! -s "$WORK/token" ]] || ! openssl x509 -in "$WORK/tls.crt" -noout -checkend 86400 >/dev/null 2>&1; then
  openssl rand -hex 20 | tr -d '\n' >"$WORK/token"
  openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=git.$GIT_NAMESPACE.svc" -addext "subjectAltName=DNS:$GIT_HOST" \
    -keyout "$WORK/tls.key" -out "$WORK/tls.crt" 2>/dev/null
  kubectl delete namespace "$GIT_NAMESPACE" --ignore-not-found >/dev/null # its pod has the old ones
  new=1
fi
kubectl apply -f "$EX_DIR/git-server/server.yaml" >/dev/null
if [[ -n "${new:-}" ]]; then
  kubectl -n "$GIT_NAMESPACE" create secret generic git-server --from-file="$WORK/token" --from-file="$WORK/tls.crt" \
    --from-file="$WORK/tls.key" --dry-run=client -o yaml | kubectl label --local -f - "$EX_SELECTOR" -o yaml | kubectl apply -f - >/dev/null
fi
kubectl -n "$GIT_NAMESPACE" create configmap git-server --from-file="$EX_DIR/git-server/server.py" --dry-run=client -o yaml \
  | kubectl label --local -f - "$EX_SELECTOR" -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$GIT_NAMESPACE" rollout status deployment/git --timeout=180s >/dev/null \
  || ex_die "the Git server doesn't start (kubectl -n $GIT_NAMESPACE logs deploy/git)."
push "$(openssl rand -hex 8)"
ex_ok "it serves $GIT_URL, for whoever has its token"

# What the owner of a platform does for a tenant with a private repo. There, TENANT_REPO_CREDENTIAL_<TENANT> and
# deploy-argo-cd.sh write the same Secret. Here not, because that credential is for all repos of the tenant.
ex_log "Argo CD's credential for it, only for the project $EX_ARGOCD_PROJECT"
argo patch configmap "$CERTIFICATES" --type merge \
  -p "$(jq -n --arg host "$GIT_HOST" --rawfile certificate "$WORK/tls.crt" '{data: {($host): $certificate}}')" >/dev/null
jq -Rs --arg name "$CREDENTIAL" --arg namespace "$EX_ARGOCD_NAMESPACE" --arg url "$GIT_URL" --arg project "$EX_ARGOCD_PROJECT" \
  --arg key "$TENANT_LABEL" --arg tenant "$EX_TENANT" --arg example "$EX_NAME_LABEL" --arg name_of_example "$EX_NAME" '
  {apiVersion: "v1", kind: "Secret", type: "Opaque", metadata: {name: $name, namespace: $namespace,
     labels: {"argocd.argoproj.io/secret-type": "repository", ($key): $tenant, ($example): $name_of_example}},
   stringData: {type: "git", url: $url, project: $project, username: "git", password: .}}' <"$WORK/token" \
  | kubectl apply --server-side --force-conflicts -f - >/dev/null
# The kubelet brings a changed ConfigMap into a running pod after a minute or so.
deadline=$((SECONDS + 180))
until argo exec deploy/argocd-repo-server -c repo-server -- cat "/app/config/tls/$GIT_HOST" 2>/dev/null | cmp -s - "$WORK/tls.crt"; do
  (( SECONDS < deadline )) || ex_die "Argo CD's repo server doesn't have the certificate of $GIT_HOST after 180s."
  sleep 5
done
ex_ok "Argo CD trusts the server's certificate"

unit_deploy
ex_log "Deployed $EX_NAME. Next: $(dirname "$0")/verify.sh"
