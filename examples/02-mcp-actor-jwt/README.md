# 02-mcp-actor-jwt: an MCP server that authorizes the agent's own identity

An agent reads a small notebook through an MCP server written in Rust. It calls the server **as itself**: Substrate
mints a short-lived JWT for the running actor, and agentgateway decides what that actor may do. There is no secret, no
shared service account, and no authorization code in the server.

**Proves** (platform [AUTH.md §4.5](https://github.com/karchistrate/karchistrate-platform/blob/main/infrastructure/AUTH.md)
and [IDENTITIES.md §7.4](https://github.com/karchistrate/karchistrate-platform/blob/main/infrastructure/IDENTITIES.md)):

| Layer | Where | What it allows | `verify.sh` shows |
|---|---|---|---|
| 1. Agent definition | [the agent's values](deploy/envs/kind/values.yaml) `mcpServers` | offers the model `list_notes` | not a security boundary, so the checks go around it |
| 2. Egress | compiled by kagent, enforced by Substrate | the agentgateway origin, not the server's | the sandbox can't even resolve the server's name |
| 3. Route | [the server's values](../02-notes-mcp/deploy/envs/kind/values.yaml), route | actors of atespace `ex-02-mcp-actor-jwt` with audience `ex-02-notes` | another atespace: 403. Another audience, or no token: 401 |
| 4. Tools | the same values, tools | `list_notes` | `add_note` isn't listed; calling it is refused (400, `-32602`) and never reaches the server |
| Network | the chart's and the platform's NetworkPolicies | the agentgateway proxy | a pod in the agent's namespace times out |

The example is two units of the tenant: `02-mcp-actor-jwt`, the agent, and [`02-notes-mcp`](../02-notes-mcp/), the server. Both are
values for a chart of the platform (`platform-agent`, `platform-mcp`), which makes the route, the policies and the NetworkPolicy from them.

Layer 5 (the data store authorizes the caller) doesn't apply: the notebook is in memory. The platform's OpenSearch
MCP servers show it.

```mermaid
flowchart LR
  user[user] -->|A2A| ctrl[kagent controller]
  ctrl --> actor
  subgraph ns [namespace and atespace ex-02-mcp-actor-jwt]
    actor[notes-agent<br/>session actor, gVisor]
    probe[probe actors<br/>verify.sh only]
  end
  subgraph nss [namespace ex-02-notes-mcp]
    srv[notes-mcp<br/>list_notes, add_note]
  end
  actor -->|placeholder| egress[Substrate egress gateway<br/>layer 2: origins<br/>injects the actor JWT]
  probe -->|placeholder| egress
  egress -->|Bearer actor JWT| gw[agentgateway<br/>layer 3: issuer, audience, atespace<br/>layer 4: list_notes only]
  gw -->|x-caller-sub, no token| srv
  gw -.->|JWKS over TLS| idp[ate-idp-server]
```

## Run

```bash
examples/02-mcp-actor-jwt/deploy.sh     # both units + throwaway user; waits until the Agent is Ready
examples/02-mcp-actor-jwt/verify.sh     # positive + negative checks (about a minute)
examples/02-mcp-actor-jwt/teardown.sh   # sessions first, then everything else; zero leftovers
```

Needs, beyond the [examples prerequisites](../README.md#run-one): `kubectl-ate` (platform
`scripts/prereqs/install-kubectl-ate.sh`) and `curl`. The throwaway user and your own
users work as in [01-hello-agent](../01-hello-agent/README.md#run).

## The server

[`notes-mcp/`](notes-mcp/) uses [rmcp](https://github.com/modelcontextprotocol/rust-sdk), the official Rust SDK, over
stateless Streamable HTTP. The notebook lives in memory and starts with one note that names its pod: `verify.sh` can
look that name up, and a model can only learn it from the tool.

The server trusts one header, `x-caller-sub`. agentgateway sets it to the verified `sub` of the token, overwriting
anything a client sent, and doesn't forward the token itself. The NetworkPolicy makes agentgateway the only client.
Every call is logged with its caller:

```json
{"message":"tool call","tool":"list_notes","caller":"actor/ex-02-mcp-actor-jwt/session-01a2a49d-…","token_received":false}
```

It is its own Cargo workspace, so changing it doesn't rebuild the images of
[11-kafka-markets](../11-kafka-markets/) ([ADR 0002](../../docs/adr/0002-workload-images.md), decision 10).
`cargo test` in `notes-mcp/` runs its tests.

## Why the negative checks use probe actors

* **The model proves nothing about enforcement.** It isn't offered `add_note`, so it won't call it. But kagent's
  runtime also gives the model a `bash` tool, and the egress grant covers every path on the gateway. A confused or
  hijacked agent could call the gateway itself.
* **Nobody can mint an actor JWT by hand.** Substrate issues one only to its egress gateway, for a running actor.

So `verify.sh` starts raw Substrate actors ([probe.sh](probe.sh), no kagent and no model) on the namespace's worker pool.
They run a [curl script](probe/actor.sh) that ignores the tool list. Because their atespace and audience are free to
choose, the route is also tested with genuine tokens that it must refuse. They are deleted after each probe, and
`teardown.sh` removes any that an interrupted run left behind.

The gateway's rule is per **atespace**, not per Agent: every agent in this namespace gets the same tools. To give two
agents different tools, put them in different namespaces.

## Expected `verify.sh` output

```text
==> Positive checks
  ok   both Applications are Synced/Healthy in project tenant-examples
  ok   the server, its route, policies and the Agent are tracked by their Applications
  ok   agentgateway accepted the route, both backends and both policies
  ok   Agent ex-02-mcp-actor-jwt/notes-agent is Ready (golden snapshot taken)
  ok   the agent answers with a fact only the MCP server knows
    list_notes called by actor/ex-02-mcp-actor-jwt/session-01a2a49d-3350-7b6f-b6c8-102035b18a46
  ok   the server saw the agent's own identity (its session's actor)
==> An actor of atespace ex-02-mcp-actor-jwt that ignores the Agent's tool list
  ok   the probe ran with a genuine actor JWT
    read: 200 {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"1. This notebook lives in pod notes-mcp-5689f6bccb-gnwvk.\n"}],"isError":false}}
  ok   it may read: list_notes returns the notebook
  ok   layer 4: tools/list shows it list_notes only
    write: 400 {"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"unknown resource"}}
  ok   layer 4: add_note is refused by the gateway (400, -32602)
  ok   layer 4: no add_note call has ever reached the server
    direct: 000 curl: (6) Could not resolve host: notes-mcp.ex-02-notes-mcp.svc.cluster.local
  ok   layer 2: the server itself is out of the sandbox's reach
  ok   the token stays at the gateway; the server gets only the subject
==> Genuine actor JWTs the route must refuse
  ok   the probe ran as an actor of atespace ex-02-mcp-actor-jwt-other
  ok   layer 3: another atespace is refused (403)
  ok   the probe ran with audience ex-02-other
  ok   layer 3: another audience is refused (401)
==> An ordinary pod in ex-02-mcp-actor-jwt
  ok   the probe pod ran
  ok   layer 3: no token is refused (401)
  ok   NetworkPolicy: a direct call to the server times out
==> All checks passed.
```

(Shortened: some answers, and the platform scripts' sign-in lines.)

## kind ↔ EKS

Nothing here is kind-only except the overlay. On EKS the same charts, actor JWTs, agentgateway policies and NetworkPolicies apply.
