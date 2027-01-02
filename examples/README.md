# Examples

Script-deployed, Argo CD–integrated examples of agents, MCP servers, policies and identity integrations on the kind
platform (platform plan, Phase E). Each one is a portfolio piece: it proves one thing, with positive **and** negative
checks, and tears down to zero leftovers. They run as a tenant of the platform, `examples`, with the rights of a tenant
and no others. None of them runs until its `deploy.sh` asks for it.

## Catalog

| Example | Proves | Layer |
|---|---|---|
| [00-smoke](00-smoke/) | The harness itself: Argo CD deploys a unit of the tenant on demand, and the tenant's AppProject refuses other namespaces, cluster-scoped kinds and Secrets | Argo CD AppProject `tenant-examples`; platform ADR 0014, 0021 |
| [01-hello-agent](01-hello-agent/) | A declarative kagent Agent that Argo CD syncs into its own namespace, runs as Substrate actors there, answers a throwaway Keycloak user, and tears down to zero actors, templates and tags | user → kagent controller (`kagent-users`); platform ADR 0008 |
| [02-mcp-actor-jwt](02-mcp-actor-jwt/) | A Rust MCP server with a read tool and a write tool, which an Agent calls with its own identity. agentgateway checks the actor's JWT and allows only the read tool. The write, another atespace, another audience, a missing token and every way around the gateway are refused | IDENTITIES.md §7.4 layers 2–4, AUTH.md §4.5; platform ADR 0003 |
| [03-per-user-tools](03-per-user-tools/) | One Agent, two users: it forwards each user's own Keycloak token to a Rust MCP server, and agentgateway allows tools by the user's realm roles. A reader sees and calls two tools but not the write tool, a user without a role gets 403, and access follows group membership. Documents why this is token passthrough, not OAuth on-behalf-of | IDENTITIES.md §7.6 (Pattern A) |
| [04-registry](04-registry/) | An MCP server and an agent published to Agent Registry with a person's device-flow token, and a second agent that finds them through the read-only registry MCP server as itself. Readers and actors can't publish; other atespaces and callers without a token can't read; teardown unpublishes | Agent Registry README §5 and §7, AUTH.md §4.5 |
| [05-edge-exposure](05-edge-exposure/) | An MCP server and an Agent for clients outside the cluster, on the platform's edge gateway. kgateway checks the token, its audience and a realm role; users sign in at the command line (device flow). No token, a forged one, one for another application and a user without the role are refused, and so is every way around the gateway. Not on the Internet | AUTH.md §3.7, §3.10 |
| [06-egress-and-secrets](06-egress-and-secrets/) | An Agent calls one outside site with a token it never holds: Substrate's egress gateway puts it in on the way out. The token is in no environment, file or log of the sandbox. Every other site, subdomain and IP address is refused, and so are other atespaces and other Secrets | IDENTITIES.md §7.4 layer 2; platform ADR 0008 |
| [07-ambient-agent](07-ambient-agent/) | An event on a Kafka topic, or a weekly schedule, wakes an agent, at most once. Argo Events and a Rust service call it as a machine identity that may start this one agent and no other, four times a minute. Duplicates start no second run, failing calls are retried and then dead-lettered | AUTH.md §3.4, IDENTITIES.md §7.6; platform ADR 0008 decision 6, ADR 0010 |
| [08-approval-gate](08-approval-gate/) | An agent proposes, a person decides, a workflow acts. The agent's one tool submits one fixed Argo Workflow, which waits for an approver who signs in with Keycloak; silence counts as rejected. An admission policy stops forged approvals, extra parameters and other templates, also in calls that bypass the model and the tool server. The same request never acts twice | actor JWT → agentgateway → admission policy → Argo Workflows SSO (platform ADR 0011, AUTH.md §3.2) |
| [09-private-repo](09-private-repo/) | A unit from a private Git repo. Argo CD reads it with a credential that only this tenant's project can use, the next push arrives, and nobody without the token can read the repo, nor the tenant the token | Argo CD repo credential with a project; platform ADR 0014 |
| [11-kafka-markets](11-kafka-markets/) | A Kafka streaming lab. A deterministic market-data generator feeds Kafka, and a web console shows and controls the lab: messages, consumer groups, deliberate crashes and their evidence. Trades continue into a Parquet lake, Spark and ClickHouse. Every component has its own identity, and the brokers refuse writes outside its ACLs and clients without a valid token. Teardown removes topics, ACLs, Keycloak clients and the RustFS bucket | Kafka OAUTHBEARER + `KafkaUser` ACLs (platform AUTH.md §4.1, §4.7); platform ADR 0010 |

## Run one

Prerequisites:
* a kind cluster from the platform's
  [quickstart](https://github.com/karchistrate/karchistrate-platform/blob/main/QUICKSTART.md);
* `kubectl`, `jq` and `git`;
* the karchistrate-platform clone next to this one, because some helpers call its scripts;
* for the examples with an agent (`01` to `08`): kagent with the API key of the platform's default model provider. That is Claude: export
  `ANTHROPIC_API_KEY` before `quickstart.sh up`, or add it later with `scripts/bootstrap/deploy-kagent.sh kind` in the
  platform clone. With the platform's setting `models.default: openai` it is `OPENAI_API_KEY`. The agents' answers cost a
  little on your account there;
* the tenant `examples` on the cluster, for all but `07` and `11` ([The tenant](#the-tenant)).

No GitHub token is needed. An example that needs more says so in its own README.

```bash
export KUBECONFIG=~/.kube/config_kind   # the cluster that quickstart.sh created; for a remote one, see use-cluster.sh
examples/00-smoke/deploy.sh             # idempotent; waits until Synced/Healthy
examples/00-smoke/verify.sh             # positive + negative checks
examples/00-smoke/teardown.sh           # idempotent; ends with the leftover check
```

Argo CD deploys what is **pushed**: the current branch if it exists on `origin`, otherwise `main`
(override with `EX_REVISION=<branch|tag|sha>`).

### The tenant

[`_tenants/kind/examples/tenant.yaml`](_tenants/kind/examples/tenant.yaml) is the document that the platform needs to take
the examples in: their repos, namespaces, images, roles, secrets and hostnames. Whoever runs the platform deploys it, and
so decides whether the examples may run there. Without other tenants:

```bash
cd ../karchistrate-platform
TENANTS_DIR=../karchistrate-workloads/examples/_tenants/kind scripts/bootstrap/deploy-argo-cd.sh kind
```

* **Use the same settings as for your last deployment** (`SETTINGS_FILE`, `BOOTSTRAP_VALUES_EXTRA`).
* **With other tenants,** copy `examples/` into your own folder with tenants and deploy that one. A tenant that isn't in `TENANTS_DIR`
  is taken out of the platform.
* **After a change of the document,** copy and deploy it again. A `deploy.sh` says what is missing.
* **A warning about the repo `git.ex-09-git…` is expected.** [09](09-private-repo/) brings that Git server, and it is only there
  while 09 is deployed.

An example is one or more **units** of the tenant: `examples/<unit>/deploy/envs/kind/`, a Helm chart or plain manifests. Unit `<unit>`
becomes the Application `examples-<unit>` and deploys into the namespace `ex-<unit>`. An agent's namespace has only agents, so
the tool server of an example is a unit of its own, for example [`02-notes-mcp`](02-notes-mcp/) of `02`. The platform makes the namespaces, with
quota, network rules and the worker pool for agents. Argo CD deploys with the tenant's own account.

The platform script `scripts/bootstrap/on-demand.sh` creates and deletes these Applications, and `deploy.sh` and `teardown.sh` call it. By hand:

```bash
scripts/bootstrap/on-demand.sh deploy examples examples/00-smoke --revision main
scripts/bootstrap/on-demand.sh delete examples examples/00-smoke
```

**Where the platform's golden-path charts fit, the units use them** (`platform-agent`, `platform-mcp`, `platform-app`, from
`oci://ghcr.io/karchistrate/charts`, with a pinned version). The others have plain manifests, and a comment in the file says why.

### The platform's domain

No example has a domain in its files. `<domain>` in these pages is the one of your platform: the default of its
quick start, or your own. The scripts read it from the settings that the platform was deployed with, and they need no file for it:

```bash
kubectl -n argocd get application kind-applicationsets -o jsonpath='{.spec.source.helm.valuesObject.settings.domain}'
```

In your own example:

* **Scripts** use `$EX_DOMAIN`, or `$EX_OIDC_ISSUER` and the others that [`_lib/config.sh`](_lib/config.sh) makes of it (`ex_settings`).
  The platform's scripts that they call get the same settings (`SETTINGS_FILE`).
* **A unit that is a chart** gets `.Values.global.platform.domain` from the platform, as in the
  [gateway of 08](08-notice-gate/deploy/envs/kind/templates/gateway.yaml). The golden-path charts use it for hostnames and issuers.
  Plain manifests can't have a domain.
* **`07` and `11`:** a ConfigMap `platform-settings` with the placeholder `unset.invalid`, as in
  [07](07-ambient-agent/manifests/platform-settings.yaml). `ex_app_apply` adds the real domain to the Application as one Kustomize patch.
  A pod reads it as `PLATFORM_DOMAIN` and uses `$(PLATFORM_DOMAIN)` in its other variables.
* **`prereq/`** of `07` and `11`, which the scripts apply: `${settings.domain}`, as in the platform's own files.

CI fails on a hard-coded domain (`scripts/lint.sh`), and on an example that keeps a placeholder when it is rendered for a made-up domain
(`scripts/render.sh`). An Application that nobody created with `deploy.sh` keeps `unset.invalid`, a name that can't exist.

## Run all of them

[`scripts/verify-all.sh`](../scripts/verify-all.sh) runs every check there is, one suite after another: Argo CD's health,
the Spark and Kafka smoke tests, ClickHouse's checks, OpenSearch's two agents, then deploy → verify → teardown of every
example.

```bash
scripts/verify-all.sh --quick                      # without the 30 minutes that 08-approval-gate waits
scripts/verify-all.sh                              # everything
scripts/verify-all.sh --only spark-smoke,04-registry   # names from --list; --skip works the same way
```

* **Expect about an hour and a half** (`--quick`: one hour), and keep the kind host awake for all of it. On a Mac that
  dozes off, controllers lose their leader election and restart, and a restart fails the suite. Keep this machine awake
  too: a laptop on battery freezes the run, and the time limits go on. The result then has the seconds in `asleep`.
* **Needs**, beyond the above: Docker on this machine, `kubectl-ate`, `yq`, `curl` and `openssl`, and the products the
  suites test. It deploys this checkout's commit, so push first.
* **Before and after each suite** it compares the whole cluster. An Application that is worse, a container that
  restarted, and any object that is new or gone fail the suite, even if its own checks passed.
* **An example that is already deployed** is never touched: the run doesn't start. Tear it down or `--skip` it.
* **One user at a time:** the run holds a lock (the Lease `argocd/live-checks`). Meanwhile the scripts of everybody
  else refuse to run. `scripts/cluster-lock.sh` takes the same lock for a session.
* **Nobody has to sign in.** `04-registry` publishes as a throwaway user that exists for a few seconds.
* **Result:** `result.json` with both repos' commits, each suite's result, time, number of checks and failures, and a log
  per script. The last line of the output is its path. Exit code 0: all passed.

### Every week

[`scripts/weekly-run.sh`](../scripts/weekly-run.sh) runs all of it against `main` and reports what failed in a GitHub
issue of this repo. A systemd user timer on Linux or WSL starts it on Sundays at 09:00.

```bash
export KUBECONFIG=~/.kube/config-remote KIND_REMOTE_SSH=<user>@<mac>   # the cluster, and the Mac it runs on
scripts/weekly-run.sh install                                   # clones and units; enables nothing
systemctl --user enable --now karchistrate-weekly-run.timer      # every week
systemctl --user start --no-block karchistrate-weekly-run        # one run, now
journalctl --user -u karchistrate-weekly-run                     # what it did
```

* **A missed run is caught up** the next time the machine is on. If the network or the cluster is away, or somebody holds
  the lock, it tries again every 30 minutes, 12 times.
* **The Mac stays awake** for the run: `caffeinate` runs in an SSH connection and ends with it. One that somebody else
  started goes on. `KIND_REMOTE_SSH` needs a key without a passphrase. Leave it out if the cluster is on this machine.
* **This machine must stay awake too.** WSL also stops when its last window closes, and a run with it. The example that
  was deployed then stays, and the next run can't start until its `teardown.sh` has run. That is reported.
* **It tests its own clones** in `~/.local/state/karchistrate/weekly/`, so your checkouts can be on any branch.
* **The issue is public**, so it names suites, stages and checks, and nothing that the cluster answered. A check appears as
  the script has it, with `…` for a variable. The logs stay on the machine, next to those of the runs by hand.
* **One issue at a time:** later runs comment on the open one, also when they pass. Close it when it is solved.

### On a fresh cluster

[`scripts/fresh-run.sh`](../scripts/fresh-run.sh) builds the platform on a new kind cluster on this machine, from nothing, runs
the suites that fit, and deletes it. It finds what a cluster that exists hides: a wrong order, a missing seed, a deadlock.

```bash
export FRESH_PRODUCTS=kagent                             # what to build, with all that it needs; the default is the profile `light`
scripts/fresh-run.sh run                                 # one run, now, of the platform's main
scripts/fresh-run.sh run <branch>                        # of a branch of the platform that is pushed
scripts/fresh-run.sh install                             # clones and units; enables nothing
systemctl --user enable --now karchistrate-fresh-run.timer   # every week, Saturdays at 09:00
```

* **Needs** Docker, `kind`, `helm` and the tools above, the kernel settings that `quickstart.sh up` makes once, and memory:
  12 GiB for Docker with `FRESH_PRODUCTS=keycloak`, the smallest, or 17 GiB with the default. The platform's
  `kind/scripts/quickstart.sh products` lists the products and profiles.
* **Which suites:** [`scripts/fresh/needs.map`](../scripts/fresh/needs.map) says which products each one needs. The smallest
  cluster is enough for `argocd`, `00-smoke` and `09-private-repo`. The examples with an agent also need the key of the platform's default
  provider, `ANTHROPIC_API_KEY` today, and `opensearch-agents` also needs `OPENAI_API_KEY`. The run says what it leaves out.
* **It checks the bootstrap too:** no step ended with a warning, every product has its ApplicationSet, and the seeded
  administrator can sign in to Argo CD with Keycloak.
* **It never touches another cluster.** If this machine has a kind cluster `karchistrate` that it didn't create, it doesn't start.
  Its commands get no token and no kubeconfig of yours, and no check runs unless the platform's names lead to 127.0.0.1. On
  Linux they do so only for the run: your `/etc/hosts` stays as it is, so the live cluster can be in use meanwhile.
* **Nothing is left:** cluster, clone, data, CA and vaults are deleted, also after a failure or Ctrl-C. The logs stay, with the
  state of the Applications, pods and events if something failed. `FRESH_KEEP=1` keeps the cluster, `fresh-run.sh clean`
  deletes it. Docker keeps the node image.
* **The result** is a `result.json` as above, with the suite `fresh-cluster` for the bootstrap. A failure of `main` goes to an
  issue of its own, in the same way. That of a branch is only printed.

### Before a merge

[`scripts/live-verify.sh`](../scripts/live-verify.sh) tests a branch of this repo or of the platform on the live cluster: the
suites of the paths it changes. It is optional, and not a required check. To ask for it, comment on the pull request, with
its newest commit in full:

```
/live-verify <commit>
```

The result is the commit status `live-verify`. `failure`: a suite failed. `error`: it was not tested, or not all of it.

```bash
scripts/live-verify.sh suites workloads                          # which suites test HEAD, and what they can't
scripts/live-verify.sh suites platform                           # the same for the platform's checkout
scripts/live-verify.sh install                                   # after weekly-run.sh install, whose settings it uses
systemctl --user enable --now karchistrate-live-verify.timer      # looks for requests every 5 minutes
scripts/live-verify.sh run platform <commit>                     # one test, now; posts nothing
scripts/live-verify.sh restore                                   # Argo CD back to main, if a test left it on a branch
```

* **Which suites:** [`platform.map`](../scripts/live-verify/platform.map) and
  [`workloads.map`](../scripts/live-verify/workloads.map) give each path its suites. A path without a line runs every suite,
  and the status is `error` until it has one. `--quick`, unless the change is about `08-approval-gate` or Argo Workflows.
* **Who can ask:** only the account that `gh` is signed in with, in a comment that nobody edited, for the head of an open pull
  request from a branch of the repo itself. The workstation asks GitHub every 5 minutes; nothing connects to it.
* **A platform branch is deployed for the test:** every Application is pinned to the commit, and goes back to `main`
  afterwards. If this machine dies meanwhile, a Job on the cluster puts `main` back when the lock runs out, after 15 minutes.
  A merge during a test is deployed after it.
* **What it refuses:** a branch without the newest `main`; one that removes an Application, a volume, a namespace, a CRD, a
  database or a topic; and an upgrade of a product with data, because going back would be a downgrade. Merge that one after a
  backup, then run its suites (platform: `infrastructure/UPGRADING.md`).
* **What it can't test,** and says so: what Argo CD doesn't deploy (Argo CD itself, kgateway, the Keycloak realm, the kind
  cluster), and the values of the platform's databases. Those stay on `main`: Argo CD would drop the setting for their backups.

## Contract

| Script | Does |
|---|---|
| `deploy.sh` | `ex_guard` and `ex_tenant_ready`, then what only an administrator can make (throwaway users, the value of a secret), then `ex_units_deploy`, which waits for Synced/Healthy |
| `verify.sh` | Positive checks (the allowed path works) and negative checks (the forbidden tool, route, origin or kind is refused with the expected error) |
| `teardown.sh` | Deletes the units with all that they made and any out-of-cluster state (sessions, throwaway users, registry entries), then runs `ex_leftovers` |
| `README.md` | What it proves, which AUTH.md/IDENTITIES.md layer, a diagram, the expected `verify.sh` output |

Rules:
* `_lib/guard.sh` refuses any context outside `EX_ALLOWED_CONTEXTS` (default `kind-karchistrate`) or whose nodes aren't
  kind nodes.
* **What a script makes** carries `examples.platform.karchistrate.dev/name=<NN-name>` (the domain comes from
  [`_lib/config.sh`](_lib/config.sh)). What a unit made has Argo CD's tracking annotation. With both,
  [`_lib/leftovers.sh`](_lib/leftovers.sh) can prove that the teardown is complete.
* Namespaces are `ex-<unit>`. They, the worker pools and the realm roles belong to the platform, so they stay after a teardown.
* No secrets in Git: `deploy.sh` generates them.
* **An agent's sessions go first,** because only their creator can delete them, and a session pins the Agent's Substrate actor template and
  tag. The leftover check includes the Agent's Substrate objects ([`_lib/substrate.sh`](_lib/substrate.sh), [`_lib/kagent.sh`](_lib/kagent.sh)).

**What a tenant's document has no field for** is configuration of the platform: the routes that let clients outside the cluster
reach the agent of `05`, and which actors may read the registry (`04`).

## 07 and 11: not units yet

Until the second part of platform Step E.9 these two have a folder `manifests/`, and an Application `ex-<NN-name>` in the platform's AppProject
`examples`:

* The project allows only this repo as a source and `ex-*` namespaces as destinations, no cluster-scoped kinds, and a fixed list
  of namespaced kinds.
* Everything else is in `prereq/`, which `deploy.sh` applies with your admin credentials and `teardown.sh` removes: Argo CD's Role in the
  namespace, `KeycloakOIDCClient`s, `KafkaTopic`s and `KafkaUser`s. [`_lib/rustfs.sh`](_lib/rustfs.sh) makes RustFS buckets and policies.
* **11 runs in a platform-owned application namespace** (platform ADR 0010): the platform lists the namespace in each data
  tier it uses. Kafka clients run as their own Keycloak client and `KafkaUser` ([`_lib/kafka.sh`](_lib/kafka.sh)).
* **07 runs in a platform-owned agent namespace** (platform ADR 0008), which the kagent tier creates. Its Application owns the
  WorkerPool too.

## kind ↔ EKS

Examples are kind-only: the tenant's document is for `kind`, and the units have only `deploy/envs/kind`. What they use works the same
on EKS, because it is the contract for tenants: `ex_guard` → no examples on EKS at all; `_tenants/kind/` → a document for that
environment; RustFS → S3; the repo credential → public repo or the platform's repo credential.
