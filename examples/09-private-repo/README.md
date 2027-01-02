# 09-private-repo: a unit from a private Git repo

Most teams keep what they deploy in a private repo. The platform can read it with a token, and nobody else gets to use
that token: not another tenant, and not the team's own programs.

GitHub can't be used to show this, because nobody else could run the example with our private repo. So it brings a Git host
of its own: a small [server](git-server/server.py) in the namespace `ex-09-git`, with one repo that only opens with a
random token.

**Proves** (platform [ADR 0014](https://github.com/karchistrate/karchistrate-platform/blob/main/docs/adr/0014-workload-tenancy-and-delivery-contract.md)):

| Claim | `verify.sh` shows |
|---|---|
| A tenant's unit can come from a private repo | a ConfigMap has the random value that `deploy.sh` pushed, and the next push arrives too |
| The repo is private | without the token, or with a wrong one: 401 |
| The credential is for one tenant | Argo CD uses it only for Applications of the project `tenant-examples` |
| The tenant doesn't get it | the account that deploys the tenant's units can't read Secrets of Argo CD or of the Git server |

```mermaid
flowchart LR
  you[deploy.sh<br/>admin kubeconfig] -->|pushes a random value| git
  you -->|"token, only for project tenant-examples"| secret[(Secret in argocd)]
  you -->|on-demand.sh deploy| app[Application examples-09-private-repo]
  subgraph host [namespace ex-09-git, stands for an outside Git host]
    git[(private.git<br/>HTTPS + token)]
  end
  app --> argo[Argo CD] -->|token of the Secret| git
  argo -->|as the tenant's account| cm[ConfigMap private<br/>in ex-09-private-repo]
```

## Run

```bash
examples/09-private-repo/deploy.sh     # Git server, credential, then the unit; pushes a new value each time
examples/09-private-repo/verify.sh     # positive + negative checks; pushes once more
examples/09-private-repo/teardown.sh   # the unit, the credential, the server; zero leftovers
```

Needs, beyond the [examples prerequisites](../README.md#run-one): `openssl`, and a cluster that can reach Alpine's package repo.

## With your own private repo

1. Write the repo into your tenant's document, as `https://…` and with its units
   ([example](../_tenants/kind/examples/tenant.yaml), the second source).
2. Make a token that can only read this one repo. On GitHub: a fine-grained one with `Contents: read`.
3. Whoever runs the platform deploys both, once with the token:
   `TENANT_REPO_CREDENTIAL_<TENANT>=<token> TENANTS_DIR=… scripts/bootstrap/deploy-argo-cd.sh kind`.

`deploy.sh` writes the Secret itself instead, because `TENANT_REPO_CREDENTIAL_EXAMPLES` would be for **all** repos of the tenant,
and GitHub refuses a token that it doesn't know, also for a public repo.

The certificate is self-signed, so `deploy.sh` also adds it to Argo CD's list (`argocd-tls-certs-cm`). A host with a public
certificate doesn't need that.

## Expected `verify.sh` output

```text
==> Positive checks
  ok   Application examples-09-private-repo is Synced/Healthy in project tenant-examples
  ok   it deploys apps/09-private-repo from the private repo
  ok   ConfigMap private is tracked by examples-09-private-repo
  ok   it has the value that deploy.sh pushed
  ok   the repo opens with Argo CD's credential
    5d0c1f0a3b7e9c42, then 91be6a0cf2d84e17
  ok   the next push arrives
==> Negative checks (nobody else may read the repo)
    HTTP 401
  ok   without a token the repo is refused (401)
    HTTP 401
  ok   with a wrong token too (401)
  ok   the credential is only for the project tenant-examples
  ok   the tenant's account can't read Argo CD's credentials
  ok   nor the Git server's token
==> All checks passed.
```

## kind ↔ EKS

The Git server is only for kind. On EKS the repo is at your real Git host, and the credential comes the same way.
