# Key Vault secrets

Every secret in this stack lives in one Azure Key Vault. External Secrets Operator (ESO) reads them through the
`azure-key-vault` ClusterSecretStore and writes ordinary Kubernetes Secrets. Git holds only the secret **names**.

Create each secret before the app that needs it syncs. A missing secret leaves the ExternalSecret in `SecretSyncError`,
and the pod that mounts it waits in `CreateContainerConfigError`.

## Secrets you create

| Key Vault secret | Used by | Format |
| --- | --- | --- |
| `k8s-DefaultUsername` | Bifrost dashboard, and Bifrost's own `bifrost` MCP client | Plain username |
| `k8s-DefaultPassword` | Same as above | Plain password |
| `k8s-argocd-oidc-github-clientId` | Argo CD Dex GitHub connector | GitHub OAuth app client ID |
| `k8s-argocd-oidc-github-clientSecret` | Argo CD Dex GitHub connector | GitHub OAuth app client secret |
| `k8s-CloudflareApiToken` | cert-manager DNS-01 issuers (`resources/traefik`) | Cloudflare API token, `Zone:DNS:Edit` on your zone |
| `k8s-garage-cnpg-keyid` | CNPG backups (every `charts/cnpg-cluster` release) | S3 access key ID |
| `k8s-garage-cnpg-keysecret` | CNPG backups | S3 secret access key |
| `bifrost-opencode-virtual-key` | Bifrost virtual key `opencode` | `sk-bf-` + a UUID |
| `bifrost-opencode-mem-virtual-key` | Bifrost virtual key `opencode-mem` | `sk-bf-` + a UUID |
| `bifrost-gha-renovate-review-virtual-key` | Bifrost virtual key `gha-renovate-review` | `sk-bf-` + a UUID |
| `bifrost-github-copilot-token` | Bifrost provider `github-copilot` | GitHub OAuth token (`ghu_...`) |
| `azure-mcp-client-secret` | mcp-azure | Client secret of the Azure MCP service principal |
| `context7-token` | Bifrost's `context7` client | Context7 API key |

Generate a virtual key value with `echo "sk-bf-$(uuidgen | tr 'A-Z' 'a-z')"`. Bifrost replaces a value without the
`sk-bf-` prefix with a random key, and it recognizes only `sk-bf-` keys in `Authorization` or `x-api-key`.

Drop the rows for the parts you do not deploy. For example, without Azure MCP you do not need `azure-mcp-client-secret`.

## Secrets the cluster generates

ESO `Password` generators create these in the cluster. No Key Vault secret holds them.

| Kubernetes secret | Purpose | Note |
| --- | --- | --- |
| `bifrost/bifrost-encryption-key` | Bifrost encrypts provider and virtual keys in Postgres with it | `refreshInterval: "0"` and `Prune=false`. Losing it makes the encrypted rows unreadable |
| `bifrost/bifrost-mcp-http-token` | Bearer token between Bifrost and the in-cluster MCP backends | Nothing outside the cluster uses it |
| `bifrost/pgo-bifrost-user` | Postgres role `bifrost` | From `charts/cnpg-cluster` |

Back up `bifrost-encryption-key` somewhere safe if your Postgres backups matter to you. A restored database without
the matching key holds unreadable provider keys.

## The bootstrap secret

`external-secrets/external-secrets-azure-sp` is the only secret you create by hand. It holds the client ID and the
certificate of the service principal that ESO uses to read the vault. See
[`bootstrap/external-secrets-azure-sp.example.yml`](../bootstrap/external-secrets-azure-sp.example.yml).

## Rotation

ESO refreshes every 24 hours (`refreshInterval: 24h`). Bifrost resolves `env.` references and hashes virtual keys only
at startup, so a rotated value does not reach it until the pods restart. After the ExternalSecret reports
`SecretSynced`, use the Argo CD **Restart** action on Deployment `bifrost`.
