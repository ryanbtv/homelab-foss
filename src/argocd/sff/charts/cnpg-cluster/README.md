# cnpg-cluster

A local Helm chart that renders the per-app CloudNativePG objects:

- `ExternalSecret` `pgo-s3-creds`: S3 keys (any S3-compatible store: Garage, MinIO, AWS) from Key Vault.
- `Password` generators and one `pgo-<role>-user` `ExternalSecret` for each role.
- `Cluster` `<name>-cnpg`, with managed roles, Barman Cloud WAL archiving, and optional S3 recovery bootstrap.
- `Database` objects.
- `ObjectStore` `s3-<name>` and `ScheduledBackup` `<name>-cnpg-backup`.

`values.yaml` documents every option. `values/<app>.yaml` holds the settings for each app. This repo ships only
`values/bifrost.yaml`; the full homelab has one file per database-backed app.

## Use from an Application

To move an app onto the chart, use **two separate merges**. Never add the chart source and remove the objects from
`resources/<app>/` in one commit: the app can sync the new commit before `cluster-apps` updates its Application, so the
objects are gone with no chart source yet, and automated prune deletes the Cluster with its volumes.
This has happened here once.

1. Add the chart source to the Application, and merge. Argo CD renders each object from both sources and applies it
   once. Wait until the app is Synced at that revision with no diff.
2. Remove the matching objects from `resources/<app>/`, and merge.

The CNPG webhook rejects any `spec.bootstrap` change on a live Cluster. Render the bootstrap the live Cluster already
has: for a Cluster created with `initdb`, set `recovery.enabled: false` and leave `cluster.bootstrap` empty. Do not use
`ignoreDifferences` on `/spec/bootstrap` with `RespectIgnoreDifferences=true`: Argo CD merges the live `initdb` into
the rendered `recovery`, and the webhook rejects the result ("Only one bootstrap method can be specified at a time").

The chart source:

```yaml
    - repoURL: https://github.com/example/homelab
      targetRevision: main
      path: src/argocd/sff/charts/cnpg-cluster
      helm:
        releaseName: <app>-cnpg
        valueFiles:
          - values/<app>.yaml
```
