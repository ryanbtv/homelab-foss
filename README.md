# homelab-foss

A sanitized, working slice of my homelab Kubernetes cluster, **sff**: the [Bifrost](https://github.com/maximhq/bifrost)
LLM and MCP gateway, and the platform services it depends on, deployed with Argo CD from git.

Use it two ways:

- **Read it** to see how the pieces fit: GitOps with Argo CD, secrets from Azure Key Vault through External Secrets,
  per-app Postgres with S3 backups, and Traefik with wildcard TLS.
- **Adapt it** to your own cluster. Your network, domain, and secret store will differ. The
  [Get started](#get-started) section lists what to change.

> **Everything here is normalized.** Domains are `example.com`, IP addresses come from the RFC 5737 documentation
> ranges (`192.0.2.0/24`, `203.0.113.0/24`), and Azure IDs are `00000000-…`-style placeholders.
> No file holds a secret value. Git holds only the **names** of Key Vault secrets.

## What it does

One HTTPS endpoint, `llm.sff.k8s.example.com`, serves two things:

1. **An OpenAI-compatible LLM gateway** (`/v1/...`). It routes `gpu01/<model>` to a local GPU host on the LAN and
   `github-copilot/<model>` to GitHub Copilot. Clients send a Bifrost *virtual key*; no client holds a provider
   credential.
2. **An MCP gateway** (`/mcp`). It relays MCP servers behind the same virtual key: Kubernetes, Azure, and
   markitdown in the cluster; Bifrost's own management API; and hosted servers (GitHub, Context7, Microsoft Learn,
   Apple docs, Talos docs). With [Code Mode](https://docs.getbifrost.ai), `/mcp` exposes four meta-tools instead of
   hundreds of tool definitions, so the model loads tool stubs on demand.

My coding agent (OpenCode) talks to this one endpoint for every model and every tool. The MCP servers that used to run
as `npx`/`uvx`/`docker` processes on a workstation run in the cluster now, with their credentials in Key Vault.

My real cluster also relays MCP servers for my own network gear, observability stack, and home services. Those depend
on infrastructure you will not have, so they are left out. [`resources/bifrost-mcp`](src/argocd/sff/resources/bifrost-mcp/README.md)
shows how to add your own.

```mermaid
flowchart LR
  client["Coding agent<br/>(OpenCode)"] -->|"HTTPS + virtual key"| traefik["Traefik<br/>(MetalLB IP, wildcard TLS)"]
  traefik --> bifrost["Bifrost x3<br/>namespace bifrost"]

  bifrost -->|"/v1"| gpu["gpu01<br/>local GPU host"]
  bifrost -->|"/v1"| copilot["GitHub Copilot"]
  bifrost -->|"/mcp, bearer"| mcpin["In-cluster MCP backends<br/>kubernetes, azure, markitdown"]
  bifrost -->|"/mcp"| mcpremote["Hosted MCP<br/>github, context7, mslearn,<br/>sosumi, siderolabs"]

  bifrost --> pg[("CNPG Postgres<br/>config + request logs")]
  pg -->|"WAL + daily base backup"| s3[("S3")]

  bifrost -. "/metrics (ServiceMonitor)" .-> prom["Your Prometheus-compatible scraper"]

  kv[("Azure Key Vault")] -->|"External Secrets"| bifrost
```

## Why it is built this way

| Decision | Reason |
| --- | --- |
| Argo CD app-of-apps, automated sync, prune, self-heal | Git is the only way anything changes. A rebuilt cluster converges from `main.yml` alone |
| Bifrost config only from git (Helm values → `config.json`) | Three OSS replicas share one Postgres config store. Upstream does not sync config between OSS nodes at runtime, so a UI edit reaches one pod. A git change rolls every pod instead. See [`resources/bifrost/README.md`](src/argocd/sff/resources/bifrost/README.md) |
| Three replicas, `maxSurge: 1`, `maxUnavailable: 0`, PDB `minAvailable: 2`, 600 s drain | Long local-model generations survive node drains and rollouts. Pods never start in parallel, so two pods never reconcile `config.json` into the database at once |
| External Secrets + Azure Key Vault | One store of record for every credential, with audit and rotation outside the cluster. Only one bootstrap secret is created by hand |
| ESO `Password` generators for cluster-internal secrets | The Bifrost encryption key, the MCP backend token, and Postgres passwords never leave the cluster and need no Key Vault entry |
| A local `cnpg-cluster` Helm chart | Every app gets the same CloudNativePG cluster shape: managed roles, generated passwords, Barman Cloud WAL archiving, daily base backups, and optional S3 recovery bootstrap |
| Caddy auth sidecar in front of MCP servers that have no auth | Flannel does not enforce NetworkPolicy. Each backend binds `127.0.0.1`, and only a request with the generated bearer token gets through. This matters most for the cluster-admin Kubernetes MCP server |
| Prometheus Operator CRDs, no bundled monitoring stack | Every chart and app ships `ServiceMonitor`/`PodMonitor` objects. Bring whatever scraper you already run (Prometheus Operator, VictoriaMetrics operator, Grafana Alloy) |
| Traefik `IngressRoute` + cert-manager DNS-01 wildcard | One wildcard certificate for `*.sff.k8s.example.com`, issued without opening any port to the internet |
| MetalLB BGP + one wildcard DNS record | LoadBalancer IPs are announced to the LAN router. A single `*.sff.k8s.example.com` record points every `IngressRoute` host at Traefik |

## Layout

```text
bootstrap/                       One-time, by hand: Argo CD values and secret templates
docs/key-vault-secrets.md        Every Key Vault secret name, its consumer, and its format
src/argocd/sff/
  main.yml                       Root Application (app of apps) -> apps/
  apps/                          One file per Argo CD Application
  resources/<app>/               Plain manifests that an Application references
  charts/cnpg-cluster/           Local Helm chart: one CNPG Postgres cluster per app
```

### Applications and sync order

Argo CD syncs the child Applications in wave order. The `argocd` Application adds a health check for
`Application` objects, so a later wave waits until the earlier waves are healthy.

| Wave | Application | Role |
| --- | --- | --- |
| 0 | `cert-manager` | ACME certificates (DNS-01 through Cloudflare) |
| 0 | `external-secrets` | ESO plus the `azure-key-vault` ClusterSecretStore |
| 0 | `local-path-provisioner` | Default StorageClass `local-path` (node-local disks) |
| 0 | `prometheus-crds`, `traefik-crds` | CRDs that later waves need (`ServiceMonitor`, `PodMonitor`, `IngressRoute`) |
| 10 | `argocd` | Argo CD manages itself after the bootstrap install |
| 10 | `metallb` | LoadBalancer IPs over BGP |
| 10 | `traefik` | Ingress, wildcard TLS store, Let's Encrypt issuers |
| 10 | `postgres-cnpg` | CloudNativePG operator and the Barman Cloud plugin |
| 40 | `bifrost` | Bifrost, its Postgres cluster, and the in-cluster MCP backends |

### The Bifrost app

[`apps/bifrost.yml`](src/argocd/sff/apps/bifrost.yml) is a multi-source Application:

| Source | Content |
| --- | --- |
| `resources/bifrost` | ExternalSecrets (encryption key, admin, virtual keys, Copilot token), `IngressRoute`, PDB, `ServiceMonitor` |
| `resources/bifrost-mcp` | Three MCP backends with Caddy auth sidecars, their secrets, and the Kubernetes MCP ServiceAccount. See its [README](src/argocd/sff/resources/bifrost-mcp/README.md) |
| `charts/cnpg-cluster` + `values/bifrost.yaml` | Postgres cluster `bifrost-cnpg` (2 instances), role and database `bifrost`, S3 backups |
| `maximhq/bifrost` Helm chart | Bifrost itself. Providers, virtual keys, MCP clients, and plugins are all in `valuesObject` |

Virtual keys in this config:

| Key | Allowed | Purpose |
| --- | --- | --- |
| `opencode` | All chat providers, every MCP client | The coding agent |
| `opencode-mem` | One embedding model on `gpu01-embeddings` | A memory plugin's embeddings |
| `gha-renovate-review` | `gpu01` and `github-copilot`, no MCP | A GitHub Actions job that reviews Renovate changelogs |

## Get started

This is a reference, not a turnkey installer. Expect to change hosts, IP ranges, and the parts of the stack you do not
have. Read each file before you sync it.

### 1. Prerequisites

- A Kubernetes cluster (mine runs Talos Linux with Flannel) with at least 3 schedulable nodes. Bifrost uses
  required pod anti-affinity, one replica per node. For a smaller cluster, set `replicaCount: 1` and delete
  `resources/bifrost/pdb.yml`.
- `kubectl`, `helm`, and optionally the `argocd` CLI.
- A domain with DNS at Cloudflare for DNS-01 (or change the cert-manager solver).
- A wildcard DNS record, `*.sff.k8s.example.com`, that resolves to Traefik's LoadBalancer IP (`203.0.113.16`) on your
  LAN. Your router, Pi-hole, or split-horizon DNS can serve it. To create records per host instead, add
  [ExternalDNS](https://github.com/kubernetes-sigs/external-dns) with the `traefik-proxy` source.
- An S3-compatible bucket for Postgres backups (Garage, MinIO, AWS S3, Backblaze B2, …).
- An Azure Key Vault, or another secret manager that External Secrets supports.
- At least one LLM upstream: an OpenAI-compatible server on your LAN (llama.cpp, vLLM, Ollama, LiteLLM) or a hosted
  provider that Bifrost supports.

### 2. Fork and replace the placeholders

Fork this repo, then replace every placeholder with your value:

| Placeholder | Meaning | Where |
| --- | --- | --- |
| `https://github.com/example/homelab` | Your fork's URL | Every `apps/*.yml`, `main.yml` |
| `example.com`, `sff.k8s.example.com` | Your domain, and the subdomain for cluster ingress | Ingress, certificates, Bifrost |
| `admin@example.com` | ACME account email | `resources/traefik/issuers.yml` |
| `example-kv` | Key Vault name | `resources/external-secrets/secretStores.yml` |
| `00000000-0000-0000-0000-000000000000` | Entra tenant ID | Secret store, mcp-azure |
| `11111111-1111-1111-1111-111111111111` | App ID of the service principal for the Azure MCP server | mcp-azure |
| `203.0.113.16/28`, `203.0.113.16` | MetalLB pool, and Traefik's fixed IP from it | `resources/metallb`, `apps/traefik.yml` |
| `192.0.2.2`, ASNs `64512`/`64513` | BGP peer router | `resources/metallb/BGPPeers.yml` |
| `gpu01.lan.example.com` | Local GPU host with an OpenAI-compatible API on `:4000` and embeddings on `:8001` | `apps/bifrost.yml` |
| `s3.example.com`, `s3://cnpg-backups` | S3 endpoint and bucket for CNPG | `charts/cnpg-cluster/values.yaml` |
| `example-org`, `your-github-user` | GitHub org for Argo CD SSO, and the admin user | `apps/argocd.yml` |

To find them all:

```sh
grep -rnE 'example\.com|example-kv|example-org|your-github-user|192\.0\.2\.|198\.51\.100\.|203\.0\.113\.|[0-9]{8}-0000|[13]{8}-[13]{4}' .
```

### 3. Trim what you do not have

Delete an Application file and its `resources/` folder to drop a component. Then remove its references:

| If you do not have… | Remove | Also edit |
| --- | --- | --- |
| BGP-capable router | — | Replace the MetalLB `BGPPeer`/`BGPAdvertisement` with an `L2Advertisement` |
| Azure | The `mcp-azure` Deployment and Service | Bifrost client `azure`. Point the ClusterSecretStore at your secret manager |
| GitHub Copilot | `bifrost-github-copilot` ExternalSecret | Provider `github-copilot`, env `GITHUB_COPILOT_API_KEY`, the virtual-key grants |
| A local GPU host | — | Replace providers `gpu01` and `gpu01-embeddings` with a [hosted provider](https://docs.getbifrost.ai) |

Each MCP client in `apps/bifrost.yml` is also listed by name in the `opencode` virtual key's `mcp_configs`. Remove
both.

### 4. Create the secrets

1. Create the Key Vault (RBAC mode) and a service principal for ESO with a certificate credential. Grant it **Key Vault
   Secrets User** on the vault.
2. Create each secret in [`docs/key-vault-secrets.md`](docs/key-vault-secrets.md) for the components you kept.
3. Fill in [`bootstrap/external-secrets-azure-sp.example.yml`](bootstrap/external-secrets-azure-sp.example.yml)
   outside git.

### 5. Bootstrap the cluster

```sh
# 1. Install Argo CD with the same values it will later manage itself with.
helm repo add argo https://argoproj.github.io/argo-helm
helm install argocd argo/argo-cd --version 9.5.12 \
  --namespace argocd --create-namespace \
  --values bootstrap/argocd-values.yml

# 2. The one hand-made secret: ESO's credential for Key Vault.
kubectl create namespace external-secrets
kubectl apply -f external-secrets-azure-sp.yml     # your filled-in copy, kept outside git

# 3. Only for a private fork: repository credentials for Argo CD.
kubectl apply -f argocd-repo.yml                   # from bootstrap/argocd-repo.example.yml

# 4. Hand the cluster to git.
kubectl apply -f src/argocd/sff/main.yml

# 5. Watch it converge.
kubectl -n argocd get applications -w
```

Until the `argocd` and `traefik` apps are healthy, reach the Argo CD UI with a port-forward:

```sh
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

The first sync takes several retries while CRDs, webhooks, and secrets come up. An app that stays `Degraded` usually
has a missing Key Vault secret: check `kubectl get externalsecret -A`.

### 6. Check Bifrost

```sh
export BIFROST_VK='sk-bf-…'   # the value of bifrost-opencode-virtual-key

curl -s https://llm.sff.k8s.example.com/v1/models -H "Authorization: Bearer $BIFROST_VK" | jq '.data[].id'

curl -s https://llm.sff.k8s.example.com/v1/chat/completions \
  -H "Authorization: Bearer $BIFROST_VK" -H 'Content-Type: application/json' \
  -d '{"model":"gpu01/<a model from the list>","messages":[{"role":"user","content":"ping"}]}'
```

The dashboard at `https://llm.sff.k8s.example.com` uses the `k8s-DefaultUsername`/`k8s-DefaultPassword` login. Use it
to read logs and metrics, not to edit config (see [Rules](src/argocd/sff/resources/bifrost/README.md#rules)).

### 7. Point a client at it

An [OpenCode](https://opencode.ai) config that uses Bifrost for models and tools:

```json
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "bifrost": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Bifrost",
      "options": {
        "baseURL": "https://llm.sff.k8s.example.com/v1",
        "apiKey": "{env:BIFROST_VK}"
      },
      "models": {
        "gpu01/<model>": {}
      }
    }
  },
  "mcp": {
    "bifrost": {
      "type": "remote",
      "url": "https://llm.sff.k8s.example.com/mcp",
      "headers": { "Authorization": "Bearer {env:BIFROST_VK}" }
    }
  }
}
```

Any OpenAI-compatible client works for `/v1`, and any MCP client that speaks streamable HTTP works for `/mcp`.

## Lessons recorded in the comments

The YAML comments keep the reasons behind non-obvious settings. A few worth reading before you change anything:

- **Do not add `RespectIgnoreDifferences=true` to the `bifrost` app.** With the global ExternalSecret `ignoreDifferences`
  rules, Argo CD then applies the live `spec.data` list, and a newly added key is silently dropped
  ([`apps/bifrost.yml`](src/argocd/sff/apps/bifrost.yml)).
- **Never add and remove CNPG objects in one commit.** Automated prune can delete the Cluster and its volumes
  ([`charts/cnpg-cluster/README.md`](src/argocd/sff/charts/cnpg-cluster/README.md)).
- **`local-path` PVC sizes are advisory.** It provisions an unquotaed hostPath, so a PVC request does not bound disk
  use.
- **Bifrost reads secrets at startup only.** After a Key Vault rotation, restart the Deployment.

## Not included

This repo is the Bifrost slice of a larger homelab. It leaves out:

- The other apps (Home Assistant, NetBox, media, and so on) and Kyverno policies.
- The MCP servers tied to my own infrastructure (network gear, home services, a custom Kusto server).
- The observability stack (metrics, logs, traces, Grafana dashboards, alert rules). Only the Prometheus Operator CRDs
  are kept, so the `ServiceMonitor` and `PodMonitor` objects apply.
- Bifrost's OTLP trace export. The `otel` plugin is in `apps/bifrost.yml` but disabled; set `collector_url` to your
  collector to turn it on.

## License

[MIT](LICENSE).
