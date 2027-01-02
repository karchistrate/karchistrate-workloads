# 01-hello-agent: a declarative kagent Agent in its own namespace

**Proves:**
* **An agent is a unit of a tenant.** The platform's chart `platform-agent` makes a kagent 1.0 Agent and its Harness from a few
  [values](deploy/envs/kind/values.yaml). Argo CD deploys them with the tenant's rights into `ex-01-hello-agent`, a namespace that the
  platform made for agents (`runs: [agents]`), not into `kagent` (platform
  [ADR 0008](https://github.com/karchistrate/karchistrate-platform/blob/main/docs/adr/0008-kagent-agents-in-application-namespaces.md)).
* **Agent → Substrate actor lifecycle.** The Agent compiles to a Substrate actor template and a golden-snapshot tag in
  atespace `ex-01-hello-agent`; each conversation (kagent session) runs as an actor `session-<id>` there, on the
  namespace's gVisor worker pod, which the platform runs. The model is the platform's shared `kagent/shared-default`, Claude or OpenAI as the
  platform's setting `models.default` says: its API key stays in
  `kagent` and Substrate's egress gateway injects it.
* **Clean teardown.** No actor, actor template, tag, Keycloak user or object of the example survives
  `teardown.sh`.

**Layer:** user → kagent controller (Keycloak access token from the `kagent` client, group `kagent-users`;
[IDENTITIES.md](https://github.com/karchistrate/karchistrate-platform/blob/main/infrastructure/IDENTITIES.md) §3 and
the kagent section). No MCP tools yet (E.2 adds the actor-JWT layers).

```mermaid
flowchart LR
  you[deploy.sh<br/>admin kubeconfig] -->|kcadm| kc[Keycloak user ex-01-hello-agent<br/>group kagent-users]
  you -->|on-demand.sh deploy| argo[Argo CD<br/>Application examples-01-hello-agent<br/>project tenant-examples]
  argo -->|sync| rt[Harness + Agent hello-agent]
  plat[the platform, from the tenant's document] --> ns[Namespace ex-01-hello-agent<br/>with its worker pool]
  rt --> ctrl[kagent controller]
  ctrl -->|actor template + golden tag| ate[(Substrate atespace<br/>ex-01-hello-agent)]
  user[verify.sh as the user<br/>invoke-agent-as.sh] -->|A2A SendMessage| ctrl
  ctrl -->|session actor on the worker pod| ate
  ate -->|egress gateway injects the key<br/>shared-default| llm[Claude or OpenAI]
```

## Run

```bash
examples/01-hello-agent/deploy.sh     # Application + throwaway user; waits until the Agent is Ready (a few minutes)
examples/01-hello-agent/verify.sh     # positive + negative checks; each run starts one session
examples/01-hello-agent/teardown.sh   # sessions first, then the Application and the user; zero leftovers
```

Needs, beyond the [examples prerequisites](../README.md#run-one): `kubectl-ate` (platform
`scripts/prereqs/install-kubectl-ate.sh`) and `curl`.

**The throwaway user.** `deploy.sh` creates the Keycloak user `ex-01-hello-agent` (group `kagent-users` only) with a
random password, stored only in the Secret `ex-01-hello-agent/hello-agent-user` (labelled, not synced by Argo CD).
`teardown.sh` deletes both. To talk to the agent yourself, sign in to `https://kagent.<domain>` as that
user, or with the platform script:

```bash
AGENT_USER_PASSWORD="$(kubectl -n ex-01-hello-agent get secret hello-agent-user -o jsonpath='{.data.password}' | base64 -d)" \
  ../karchistrate-platform/scripts/kagent/invoke-agent-as.sh ex-01-hello-agent/hello-agent ex-01-hello-agent "Hi!"
```

**Your own users (manual option, for demos).** Create people and groups with the platform's
`scripts/local/identities.sh` (any user in `kagent-users` can call any Agent in a watched namespace: kagent 1.0's
authorizer is `NoopAuthorizer`). Later examples point MCP servers at their groups and roles (E.3). Sessions are
creator-scoped, so **delete your own sessions before `teardown.sh`**, in the UI or with
`../karchistrate-platform/scripts/kagent/sessions-as.sh <you> delete ex-01-hello-agent/hello-agent`. A session left
behind pins the Agent's actor template and tag until kagent's idle TTL (3 days on kind) expires it, and the leftover
check fails until then.

## Why teardown deletes sessions first

kagent's runtime-revision GC (a 1-minute sweep) deletes an Agent's actor template and golden tag only when no Agent
**and no session** references them. A session also keeps its suspended actor. Only the session's creator can delete
it, so `teardown.sh` signs in as the user and deletes its sessions (platform `scripts/kagent/sessions-as.sh`, kagent
`delete_session`), then deletes the Application, then the user, and waits for the GC. The namespace, its worker pool and its empty
atespace stay: the platform owns them.

## Expected `verify.sh` output

```text
==> Target: kind context 'kind-karchistrate' (KUBECONFIG=/home/you/.kube/config_kind)
==> Positive checks
  ok   Application examples-01-hello-agent is Synced/Healthy in project tenant-examples
  ok   Harness and Agent are tracked by examples-01-hello-agent
  ok   Agent ex-01-hello-agent/hello-agent is Ready (golden snapshot taken)
  ok   the platform's worker pod runs in ex-01-hello-agent
==> Signing in ex-01-hello-agent via the kagent client (https://iam.<domain>/realms/platform)
==> Port-forwarding kagent-system/kagent-controller:8083 -> 127.0.0.1:26995
==> Sent to ex-01-hello-agent/hello-agent; waiting for the reply (up to 300s, often 1-3 min)...
==> Reply after 2s
    [ex-01-hello-agent -> ex-01-hello-agent/hello-agent] TASK_STATE_COMPLETED
    Hello, nice to meet you!
  ok   ex-01-hello-agent (kagent-users) gets a reply from ex-01-hello-agent/hello-agent
  ok   Substrate actor template hello-agent-* exists in atespace ex-01-hello-agent
  ok   Substrate golden tag of hello-agent exists in atespace ex-01-hello-agent
==> Signing in ex-01-hello-agent via the kagent client (https://iam.<domain>/realms/platform)
==> Port-forwarding kagent-system/kagent-controller:8083 -> 127.0.0.1:34777
    session 01a291bd-238e-775f-9fab-c516307e987b -> actor session-01a291bd-238e-775f-9fab-c516307e987b
  ok   the user's session runs as a Substrate actor in atespace ex-01-hello-agent
==> Negative checks (the controller must refuse calls without a user token)
    POST /agents/ex-01-hello-agent/hello-agent without a token: HTTP 401
  ok   A2A SendMessage without a token is refused (401)
    POST /mcp without a token: HTTP 401
  ok   the session API (/mcp) without a token is refused (401)
==> All checks passed.
```

`teardown.sh` (15 s in this run; kagent's GC sweeps once a minute, so it can take a minute or two):

```text
==> Deleting ex-01-hello-agent's kagent sessions
- 01a291bd-238e-775f-9fab-c516307e987b (ex-01-hello-agent/hello-agent)
==> No sessions left for ex-01-hello-agent
==> Deleting examples-01-hello-agent with all that it made (up to 300s)
  ok   examples-01-hello-agent is gone
  ok   Keycloak user ex-01-hello-agent deleted
  ok   Secret ex-01-hello-agent/hello-agent-user deleted
==> Waiting for kagent's GC to delete hello-agent's Substrate objects (up to 300s)
==> Checking for leftovers (examples.platform.karchistrate.dev/name=01-hello-agent)
  ok   zero leftovers
```
