# bifrost-mcp

The MCP servers that Bifrost serves on its MCP gateway, `https://llm.sff.k8s.example.com/mcp`. The coding agent
(OpenCode) connects to that one endpoint with the `opencode` virtual key and to no other MCP server. The Bifrost client
configs, Code Mode, and the virtual-key grants are in [`apps/bifrost.yml`](../../apps/bifrost.yml). This directory is a
source of the `bifrost` Argo CD app and deploys into namespace `bifrost`.

## Clients

Every client is a Code Mode client. `/mcp` serves four meta-tools: `listToolFiles`, `readToolFile`, `getToolDocs`, and
`executeToolCode`. A script calls a tool as `<client>.<tool>(...)`. Each client's own endpoint, `/mcp/<client>`, serves
its tools directly as `<client>-<tool>` (`serverTypeOnSlug: disabled`).

| Client | Upstream | Auth |
| --- | --- | --- |
| `azure` | `mcp-azure` here: Azure MCP 3.0.1, HTTP mode, every tool namespace | generated bearer, Caddy sidecar |
| `kubernetes` | `mcp-kubernetes` here: kubernetes-mcp-server v0.1.3, ServiceAccount `mcp-kubernetes` (cluster-admin) | generated bearer, Caddy sidecar |
| `markitdown` | `mcp-markitdown` here: markitdown-mcp 0.0.1a8 through `uvx` | generated bearer, Caddy sidecar |
| `bifrost` | Bifrost's own management API, `http://127.0.0.1:8080/v1/mcp` | dashboard admin, `Bearer base64(user:pass)` |
| `github` | GitHub remote MCP, created in the Bifrost UI (not in this config) | GitHub OAuth app, stored in the Bifrost database |
| `context7` | `https://mcp.context7.com/mcp` | Key Vault `context7-token` |
| `mslearn` | `https://learn.microsoft.com/api/mcp` | none |
| `sosumi` | `https://sosumi.ai/mcp` (Apple developer docs) | none |
| `siderolabs` | `https://docs.siderolabs.com/mcp` (Talos and Omni docs) | none |

To add a server of your own, add a Deployment and Service here (copy `mcp-markitdown` for a server without auth), a
client under `bifrost.mcp.clientConfigs` in `apps/bifrost.yml`, and its name under the virtual key's `mcp_configs`.

## Why the sidecar

Flannel does not enforce NetworkPolicy, so any pod can reach any Service. azure-mcp, kubernetes-mcp-server, and
markitdown-mcp have no caller auth in this setup. Each one binds `127.0.0.1`, and a Caddy
sidecar (ConfigMap `mcp-auth-proxy`) on `:8080` lets a request through only with
`Authorization: Bearer <bifrost-mcp-http-token>`. The sidecar rewrites `Host` to the loopback upstream and drops the
`Authorization` header. ESO generates the token once (Password generator `bifrost-mcp-http-token`); no Key Vault
secret holds it.

If your CNI enforces NetworkPolicy (Cilium, Calico), add a policy that admits only Bifrost pods as well. Keep the
sidecar anyway: it is cheap, and it stops a mistake in the policy from exposing cluster-admin.

## Secrets

| Kubernetes secret | Key | Source |
| --- | --- | --- |
| `bifrost-mcp-http-token` | `token`, `authorization` | generated |
| `bifrost-mcp-backends` | `AZURE_CLIENT_SECRET` | Key Vault `azure-mcp-client-secret` |
| `bifrost-mcp-headers` | `context7`, `bifrost` | Key Vault `context7-token`, `k8s-DefaultUsername` and `k8s-DefaultPassword` |

Bifrost resolves `env.` references at start. After a rotation, restart Bifrost.

The `github` client is not declared here. It was created in the Bifrost UI with a GitHub OAuth app, so its OAuth link
lives in the Bifrost database. The `opencode` virtual key in `apps/bifrost.yml` grants it by name.

## Known gaps

- Azure MCP in HTTP mode drops 4 tools that need the local machine: `azuremigrate`, `extension_azqr`,
  `extension_cli_install`, and `speech`.
- markitdown converts URLs and files inside its pod. It cannot read a file on the client's machine.
- The hosted Context7 server names its docs tool `query-docs`. The old `@upstash/context7-mcp` 1.0.31 named it
  `get-library-docs`.

## Check

```sh
kubectl -n bifrost get pods -l app.kubernetes.io/part-of=bifrost-mcp
kubectl -n bifrost logs deploy/bifrost | grep -i 'mcp'
```

Then, with the `opencode` virtual key, call `listToolFiles` on `https://llm.sff.k8s.example.com/mcp`. Every client
above must have a directory under `servers/`.
