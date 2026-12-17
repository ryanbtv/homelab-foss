# Bifrost

Bifrost runs as three replicas of one Deployment in namespace `bifrost`. The Application is
[`apps/bifrost.yml`](../../apps/bifrost.yml). The MCP backends are in [`../bifrost-mcp`](../bifrost-mcp/README.md).

## Topology

| Item | Value |
| --- | --- |
| Replicas | 3, one per node (required pod anti-affinity on `kubernetes.io/hostname`) |
| Rollout | `RollingUpdate`, `maxSurge: 1`, `maxUnavailable: 0` |
| Disruption budget | `minAvailable: 2` ([`pdb.yml`](pdb.yml)) |
| Drain limit | `terminationGracePeriodSeconds: 600` |
| Config store and logs store | Shared Postgres, CNPG cluster `bifrost-cnpg` |
| Pool per store, per pod | 8 open connections, 2 idle |
| Memory per pod | Request 768Mi (observed p95), limit 1Gi |
| Ingress | Traefik `IngressRoute` to Service `bifrost`, no session affinity |

## Why this works without enterprise clustering

Upstream does not support more than one OSS node on a shared Postgres config store
([multinode guide](https://docs.getbifrost.ai/deployment-guides/how-to/multinode)). Each node loads its config into
memory at startup and does not read it back. A change made through the UI or API on one node does not reach the
others.

This deployment avoids that problem because git is the only source of config:

1. A change to the Helm values changes the rendered `config.json`.
2. The chart's `checksum/config` pod annotation changes with it.
3. The Deployment then replaces the pods one at a time. Each new pod loads the new `config.json` at startup.

Startup reconciles `config.json` into the database without a cross-node lock. The rollout strategy starts one new pod
at a time, so two pods never reconcile a change in parallel.

## What the pods share and what they do not

| State | Where | Effect of three pods |
| --- | --- | --- |
| Providers, virtual keys, MCP clients, client settings | Memory of each pod, loaded at startup | Same on every pod while config comes from git |
| Dashboard login sessions | Postgres | Any pod serves any session |
| MCP OAuth flows and tokens (`github` client) | Postgres, read at each use | An OAuth callback can land on any pod |
| Request logs and retention | Postgres, retention under advisory locks | One log view across pods |
| Schema migrations | Postgres advisory lock | One pod migrates; the others wait |
| MCP gateway sessions on `/mcp` | None (stateless session IDs) | Any pod serves any call |
| Budget and rate-limit counters | Memory of each pod | Not shared. None are configured. A limit added later is enforced per pod, so the effective limit is up to three times the configured value |
| Upstream MCP connections, model catalog | Memory of each pod | Each pod connects and syncs on its own |

## Rules

- Change config only in git. Do not edit providers, virtual keys, MCP clients, or settings in the UI or API. Such an
  edit reaches one pod and the database, and the other pods keep their old config until they restart.
- The `github` MCP client is the one exception. It exists only in the database because its OAuth link was made in the
  UI. After you re-authorize it, restart all pods so each one reconnects with the new token.
- A Key Vault rotation changes a Secret but not `config.json`, so no rollout starts. After the ExternalSecret reports
  `SecretSynced`, restart all pods.
- To restart all pods, use the Argo CD **Restart** action on Deployment `bifrost`. With `maxUnavailable: 0`, three
  pods stay ready during the restart.
- Keep `maxSurge: 1` and `maxUnavailable: 0`. A strategy that starts pods in parallel lets two pods reconcile a config
  change at the same time.
- Keep the pool caps when you add pods. Each extra pod adds up to 16 pooled connections against a `max_connections`
  of 100.

## Rollback

Set `replicaCount: 1` in `apps/bifrost.yml` and delete `pdb.yml`. The database needs no change.
