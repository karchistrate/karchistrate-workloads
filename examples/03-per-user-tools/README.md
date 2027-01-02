# 03-per-user-tools: one agent that gives each user their own tools

Two people ask the same agent the same question. Alice gets an answer from the team notebook; Bob is told he has no
access. The agent makes no such decision. It forwards the token of whoever is asking, and agentgateway decides what that
user may do.

**Proves** (platform [IDENTITIES.md §7.6](https://github.com/karchistrate/karchistrate-platform/blob/main/infrastructure/IDENTITIES.md),
Pattern A):

| Where | What it checks | `verify.sh` shows |
|---|---|---|
| [agent.yaml](deploy/envs/kind/agent.yaml) `tokenPassthrough` | the user's token is the only credential | the gateway and the server see Alice or Bob, not the agent |
| Gateway-wide policy `keycloak-jwt` (platform) | a valid token of realm `platform` | no token: 401 |
| [gateway.yaml](../03-team-notes/deploy/envs/kind/gateway.yaml) `team-notes-access` | one of the example's realm roles | Bob: 403 on every request |
| [gateway.yaml](../03-team-notes/deploy/envs/kind/gateway.yaml) `team-notes-tools` | one realm role per capability | Alice, a reader, isn't offered `add_note`, and calling it is refused (400, `-32602`) |
| [team-notes.yaml](../03-team-notes/deploy/envs/kind/team-notes.yaml) NetworkPolicy | only the agentgateway proxy may connect | a pod in the agent's namespace times out |

The example is two units of the tenant: `03-per-user-tools`, the agent, and [`03-team-notes`](../03-team-notes/), the server. Both are plain
manifests, because the platform's charts 0.1.0 have no agent that forwards the user's token, and no MCP route for users.

[02-mcp-actor-jwt](../02-mcp-actor-jwt/) is the counterpart: there the **agent's** identity decides, so every user gets
the same tools.

```mermaid
flowchart LR
  alice[alice<br/>kagent-users, readers] -->|A2A + her token| ctrl[kagent controller]
  bob[bob<br/>kagent-users] -->|A2A + his token| ctrl
  subgraph ns [namespace ex-03-per-user-tools]
    actor[team-notes-agent<br/>one session actor per conversation]
  end
  subgraph nss [namespace ex-03-team-notes]
    srv[team-notes<br/>whoami, list_notes, add_note]
  end
  ctrl --> actor
  actor -->|the same token| gw[agentgateway<br/>1. valid Keycloak token<br/>2. a notebook role, else 403<br/>3. tools of that role]
  gw -->|x-caller-sub, x-caller-name<br/>no token| srv
```

## Run

```bash
examples/03-per-user-tools/deploy.sh     # both units, two throwaway users
examples/03-per-user-tools/verify.sh     # positive + negative checks (a few minutes)
examples/03-per-user-tools/teardown.sh   # sessions first, then everything else; zero leftovers
```

Needs, beyond the [examples prerequisites](../README.md#run-one): `kubectl-ate` (platform
`scripts/prereqs/install-kubectl-ate.sh`, for the teardown) and `curl`.

To try it as yourself in the kagent UI, add your own Keycloak user to the group `ex-03-per-user-tools-readers` or
`-writers`, sign in again and ask `team-notes-agent` about the notes. The groups stay after a teardown.
It can't delete your own sessions with this agent, so delete those in the UI first.

## Roles, groups and the token

| Group | Realm role | Tools |
|---|---|---|
| `ex-03-per-user-tools-readers` (alice) | `ex-03-per-user-tools-reader` | `whoami`, `list_notes` |
| `ex-03-per-user-tools-writers` | `ex-03-per-user-tools-writer` | the same and `add_note` |
| neither (bob) | | none: 403 |

* **The roles and groups come from the tenant's [document](../_tenants/kind/examples/tenant.yaml)** (`grants.keycloak`), and the platform
  makes them. It also maps the tenant's roles to the client `kagent`: without that, a role is missing from the `groups` claim
  of its tokens, because clients that the Keycloak operator makes have `fullScopeAllowed=false`, and everyone gets a 403.
* **A change counts from the next token.** `verify.sh` makes Alice a writer and takes it back, signing her in again each
  time. A token she already has keeps its rights until it expires (Keycloak's default: 5 minutes).

## The server

[`team-notes/`](team-notes/) is a small [rmcp](https://github.com/modelcontextprotocol/rust-sdk) server. Its notebook
is in memory, every note carries its author, and the first note names the pod, so a correct answer must come from the
tool. It trusts two headers that agentgateway sets from the verified token, overwriting anything the client sent.
A call without them is refused. `cargo test` in `team-notes/` runs its tests.

## Passthrough is not OAuth OBO

In OAuth, *on-behalf-of* means that a middle tier **exchanges** the user's token for a new one, meant for the next
service only. Here the agent **forwards the same token**:

* **The token is meant for the gateway, and not for this server.** `aud=agentgateway` is the audience of every route
  there, so the same token also opens the other MCP servers that Alice may use. No other service of the platform takes
  it (platform ADR 0020). `verify.sh` checks the audience.
* **The sandbox holds a live user token.** A hijacked agent could send it to anything it can reach that accepts it, with
  all of the user's roles, until it expires. The example limits what leaks further: agentgateway keeps the token, so the
  MCP server never gets one.
* **The record names only the user.** Nothing in the token says that an agent made the call.

Use this pattern for tools where that is acceptable. The way to real OBO (Keycloak token exchange) is in IDENTITIES.md
§7.6, "Hardening path".

One more limit: kagent rejects an Agent that mixes a passthrough server with a server of another credential mode on the
same origin. This agent therefore can't also use the `actorJwt` servers on agentgateway.

## Expected `verify.sh` output

```text
==> Setup
  ok   Keycloak user ex-03-per-user-tools-alice not in group ex-03-per-user-tools-writers
  ok   both Applications are Synced/Healthy in project tenant-examples
  ok   the server, its route, policies and the Agent are tracked by their Applications
  ok   agentgateway accepted the route, the backend and both policies
  ok   Agent ex-03-per-user-tools/team-notes-agent is Ready (golden snapshot taken)
    {"preferred_username":"ex-03-per-user-tools-alice","aud":"kagent","groups":["kagent-user","ex-03-per-user-tools-r…
    {"preferred_username":"ex-03-per-user-tools-bob","aud":"kagent","groups":["kagent-user"]}
  ok   both users may use kagent; only alice's token has a notebook role
==> Two users, one Agent, the same question
    [ex-03-per-user-tools-alice -> ex-03-per-user-tools/team-notes-agent] TASK_STATE_COMPLETED
    TOOLS SAID: {"output":"You are ex-03-per-user-tools-alice (subject 1db378ab-5ba3-445c-990b-239c55be7c93)."} {"out…
  ok   alice gets an answer only the notebook and her identity can give
  ok   the server saw alice herself, not the agent or a shared account
    [ex-03-per-user-tools-bob -> ex-03-per-user-tools/team-notes-agent] TASK_STATE_COMPLETED
    NO NOTEBOOK TOOL OFFERED: ["read_file", "write_file", "edit_file", "list_files", "grep_file", "bash", "ask_user"]
  ok   bob's answer has nothing from the notebook
    status of the calls with bob as jwt.sub:       2 403
  ok   the agent called the gateway as bob, and got only 403
==> The same users without the Agent: their own tokens at the gateway
    alice tools/list: 200 …{"tools":[{"name":"list_notes","description":"List every note of the team notebook with it…
  ok   alice sees the tools of a reader
    alice tools/call list_notes: 200 …{"content":[{"type":"text","text":"1. [team-notes] This notebook lives in pod t…
  ok   she reads the notebook
    alice tools/call whoami: 200 …{"content":[{"type":"text","text":"You are ex-03-per-user-tools-alice (subject 1db3…
  ok   she can't pose as someone else: the gateway overwrites the user headers
    alice tools/call add_note: 400 …{"code":-32602,"message":"unknown resource"}}
  ok   she can't write: add_note is refused by the gateway (400, -32602)
    bob tools/list: 403 authorization failed
    bob tools/call whoami: 403 authorization failed
    bob tools/call list_notes: 403 authorization failed
    bob tools/call add_note: 403 authorization failed
  ok   bob is refused everything (403)
  ok   no call of bob's has ever reached the server
    nobody tools/list: 401 {"error":"unauthorized","error_description":"JWT token required"}
    nobody tools/call whoami: 401 {"error":"unauthorized","error_description":"JWT token required"}
    nobody tools/call list_notes: 401 {"error":"unauthorized","error_description":"JWT token required"}
    nobody tools/call add_note: 401 {"error":"unauthorized","error_description":"JWT token required"}
  ok   without a token everything is refused (401)
    PROBE server 000 curl exit 28
  ok   NetworkPolicy: a pod in ex-03-per-user-tools can't go around the gateway
==> Access follows the user's groups
  ok   Keycloak user ex-03-per-user-tools-alice in group ex-03-per-user-tools-writers
    alice-writer tools/list: 200 …{"tools":[{"name":"add_note","description":"Add a note to the team notebook, signed…
  ok   alice, now a writer, sees add_note too
    alice-writer tools/call add_note: 200 …{"content":[{"type":"text","text":"Added note 3 by ex-03-per-user-tools-al…
  ok   and her note carries her name
  ok   Keycloak user ex-03-per-user-tools-alice not in group ex-03-per-user-tools-writers
    alice-again tools/call add_note: 400 …{"code":-32602,"message":"unknown resource"}}
  ok   out of the group, her next token can't write any more
==> Passthrough, not OAuth OBO
  ok   the token from the kagent UI is only for the gateway (aud=agentgateway)
  ok   the token stays at the gateway; the server gets only the user
==> All checks passed.
```

(From a run with a scripted model; long answers and the platform scripts' sign-in lines are cut.)

## kind ↔ EKS

Nothing here is kind-only except the overlay and the issuer in the platform's Gateway policy. On EKS, the users and their groups come from the corporate identity provider behind Keycloak.
