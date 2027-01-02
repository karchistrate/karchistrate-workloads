# 00-smoke: the examples harness round-trip

**Proves:** an example in this repo reaches the cluster as a unit of the tenant `examples`, when it is asked for, and the tenant's
AppProject refuses what a tenant must never do. It is the base for every other example.

**Layer:** Argo CD AppProject `tenant-examples`, which the platform makes from the tenant's
[document](../_tenants/kind/examples/tenant.yaml) (platform ADR 0014 and 0021). No identity layer is involved.

```mermaid
flowchart LR
  you[deploy.sh<br/>admin kubeconfig] -->|on-demand.sh deploy| app[Application examples-00-smoke<br/>project tenant-examples]
  app --> argo[Argo CD<br/>as the tenant's account]
  argo -->|git: examples/00-smoke/deploy/envs/kind| repo[(karchistrate-workloads)]
  argo -->|sync| cm[ConfigMap smoke<br/>in ex-00-smoke]
  argo -.->|refused by the AppProject| neg[other namespaces<br/>ClusterRole<br/>Secret]
```

## Run

```bash
examples/00-smoke/deploy.sh
examples/00-smoke/verify.sh
examples/00-smoke/teardown.sh
```

## Expected `verify.sh` output

```text
==> Target: kind context 'kind-karchistrate' (KUBECONFIG=/home/you/.kube/config_kind)
==> Positive checks
  ok   Application examples-00-smoke is Synced/Healthy in project tenant-examples
  ok   ConfigMap ex-00-smoke/smoke has the message from Git
  ok   ConfigMap is tracked by examples-00-smoke
==> Negative checks (the tenant's AppProject must refuse these)
    argo cd: application destination server 'https://kubernetes.default.svc' and namespace 'default' do not match any of the allowed destinations in project 'tenant-examples'
  ok   a namespace that isn't the tenant's is refused
    argo cd: … resource rbac.authorization.k8s.io:ClusterRole is not permitted in project tenant-examples. …
  ok   cluster-scoped kind (ClusterRole) is refused
    argo cd: … resource :Secret is not permitted in project tenant-examples. …
  ok   a kind that no tenant may deploy (Secret) is refused
  ok   no forbidden object was created
==> All checks passed.
```

`teardown.sh` ends with `ok   zero leftovers`.
