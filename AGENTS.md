# AGENTS.md: guide for coding agents

Karchistrate Workloads holds what runs on [Karchistrate Platform](https://github.com/karchistrate/karchistrate-platform):
agents, MCP servers, apps, services, workflows and the Phase E examples. Read [README.md](README.md) for the layout.
This file is the operating manual.

## Rules

1. **Never commit, push or merge unless the user asks.** Work on a branch named `se3/<step-or-topic>-<slug>`. `main`
   only changes through a PR that passes the `ci-ok` check ([.github/rulesets/](.github/rulesets/README.md)).
2. **Never write a secret into the repo.** No placeholder passwords either: `deploy.sh` generates
   what an example needs.
3. **Every unit ships `kind`, `dev` and `prod` overlays** from its first PR (`deploy/envs/<env>/`). Those in `examples/` are only for kind. Never hard-code
   kind-only values (`rustfs`, `ghcr.io`) outside an env overlay, and no domain anywhere: also examples take it from the
   deployed platform ([examples/README.md](examples/README.md#the-platforms-domain)), and `scripts/lint.sh` fails on one. A kind-only mechanism
   needs a named EKS analog in its README.
4. **Multi-arch images only** (amd64 + arm64). The kind host is an arm64 Mac mini.
5. **Charters are governance.** `agents/*/charter.yaml` changes need the owner's review (CODEOWNERS).
6. **Platform changes go to the platform repo.** Grants, AppProjects, Keycloak realm roles and gateway allow-lists
   live there. Don't work around them here.
7. **Docs travel with the change.** A new decision gets an ADR in `docs/adr/`.

## Examples (`examples/`)

The examples are the tenant `examples` of the platform ([The tenant](examples/README.md#the-tenant)). Each
`examples/<NN-name>/` has `deploy.sh`, `verify.sh`, `teardown.sh` and `README.md`. What Argo CD deploys is a unit,
`examples/<unit>/deploy/envs/kind/` (Application `examples-<unit>`, namespace `ex-<unit>`). The example itself is one, and its tool
server is another, in a folder without scripts. Only `07` and `11` still have `prereq/` (admin-applied) and `manifests/`, until
platform Step E.9b.

**A new example or unit** needs its namespace, and what else it may do, in
[`examples/_tenants/kind/examples/tenant.yaml`](examples/_tenants/kind/examples/tenant.yaml). Use the platform's golden-path charts where
they fit. The scripts source `examples/_lib/`:

| File | Provides |
|---|---|
| `config.sh` | settings (label domain, repo URL, revision, allowed contexts), logging, `ex_init` |
| `guard.sh` | `ex_guard`: refuse unless the kube context is an allow-listed kind cluster |
| `lock.sh` | the cluster's lock: a Lease that one session or one `verify-all.sh` run holds; `ex_guard` refuses everybody else |
| `tenant.sh` | the example's units: `ex_tenant_ready`, `ex_units_deploy` / `ex_units_synced` / `ex_units_delete` |
| `argocd.sh` | the revision to deploy, `ex_app_wait`, `ex_app_expect_refused`; for `07` and `11` also `ex_app_apply` / `ex_app_delete` |
| `keycloak.sh` | kcadm in the Keycloak pod, realm roles (and their way into tokens), groups, a client's device flow and audience, service-account grants, throwaway users, the platform's realm sync |
| `oidc.sh` | sign in as a user: the browser path through an oauth2-proxy, the device flow (for a person or scripted), client credentials |
| `registry.sh` | Agent Registry publish and unpublish (checks every entry's status, not only HTTP 200), leftover check |
| `kafka.sh` | wait for `KafkaTopic`/`KafkaUser` readiness, copy the Strimzi CA, run a Kafka client Job as a given identity |
| `rustfs.sh` | an example's RustFS bucket and per-ServiceAccount policies (create, delete, leftovers) via an `rc` pod |
| `kagent.sh` | invoke an Agent, list/delete sessions and get a token as a user (platform `scripts/kagent/`), unauthenticated probe |
| `substrate.sh` | read-only `kubectl ate` as `substrate-admin` (short-lived token); an Agent's actors, templates and tags |
| `leftovers.sh` | `ex_leftovers`: no labelled object may survive teardown |

Rules: what a script makes carries the label `examples.platform.karchistrate.dev/name=<NN-name>` (the domain comes from `config.sh`);
with `pipefail`, the last command of a pipe reads all of its input (`sed -n 1p`, not `head -1`; `grep … >/dev/null`, not `grep -q`),
or the script can end with 141; `deploy.sh` and `teardown.sh` are idempotent; `verify.sh` has positive **and**
negative checks; `teardown.sh` ends with the leftover check.

## Validate before you hand back

```bash
scripts/lint.sh                    # shellcheck + yamllint
scripts/render.sh kind dev prod    # render units and examples per env, then kubeconform
scripts/test.sh                    # shell tests: {examples/*,scripts}/tests/*_test.sh (no cluster)
scripts/rust.sh                    # every Cargo workspace: fmt, clippy, tests, license allow-list (deny.toml)
```

Images ([ADR 0002](docs/adr/0002-workload-images.md)): a unit's `images.yaml` lists each image's input paths. A push
builds them (`.github/workflows/images.yml`, native amd64 + arm64, tag `inputs-<hash>`); then
`scripts/images/pin.sh <dir>` writes the digest into the files that `pins` in `images.yaml` lists, or else into
`<dir>/manifests/kustomization.yaml`. Commit the pin: CI's
`images` job (`scripts/images/check.sh`) fails until it matches the inputs, and when a Dockerfile `COPY`s a path
that isn't an input.

## Live clusters

* Examples run only on kind. They respect `KUBECONFIG` (the owner uses `~/.kube/config-remote`).
* Argo CD deploys what is **pushed**: `deploy.sh` uses the current branch if it exists on `origin`, else `main`
  (override with `EX_REVISION`).
* Ask before you run a `deploy.sh`, `teardown.sh` or `scripts/verify-all.sh`, or otherwise mutate the cluster.
* **Take the lock before you change the cluster** for longer than one script: `scripts/cluster-lock.sh take "<step>"`,
  run the `export` line it prints, and `release` at the end. While somebody has it, the example scripts of everybody
  else refuse to run.
* **`scripts/verify-all.sh` runs everything** ([examples/README.md](examples/README.md#run-all-of-them)). A new example
  is in it by its folder name. A check of the platform is a new file `scripts/suites/<NN>-<name>.sh`: exit code 0 or not,
  a line `  ok   …` or `  FAIL …` per check, and nothing left behind.
* **A new path needs a line in `scripts/live-verify/workloads.map`** (one for a new example is there already): which suites
  test it. `scripts/test.sh` fails without it. `scripts/live-verify.sh suites workloads` prints the suites of your branch: put
  them and their result into the handoff.
* **A new suite or example needs a line in `scripts/fresh/needs.map`:** the platform's products that it needs. `scripts/fresh-run.sh`
  builds the platform on a new cluster on this machine and runs the suites that fit. `scripts/test.sh` fails without the line.
* **`scripts/weekly-run.sh` and `scripts/fresh-run.sh` post failed checks to a public issue.** They publish a name only as the source has it in
  `check "<name>"` (or `expect`, `expect_error`, `xp_check`, `fail`). Write the name there, and what was observed after it:
  `  FAIL <name>: <observed>`.
