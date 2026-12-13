# infra

GitOps repository for pslabs3. A single Argo CD on the **control** cluster (hub) deploys
platform components to itself and workloads to the **staging** and **production** clusters (spokes).
The repo is application-agnostic: applications are onboarded by adding a chart and an
Argo CD `Application` per environment.

```
bootstrap/   one-time install: Argo CD values + root app-of-apps
clusters/    one Argo CD Application per app per cluster (auto-discovered by root)
apps/        Helm wrapper charts: Chart.yaml + values.yaml + values-<env>.yaml
scripts/     local k3d cluster lifecycle and bootstrap
```

## Environments

| Cluster    | Purpose                                   | Argo CD destination | Ingress (local k3d)         | Host pattern                    |
|------------|-------------------------------------------|---------------------|-----------------------------|---------------------------------|
| control    | Argo CD, Crossplane, cert-manager, Kargo | `in-cluster`        | –                           | –                               |
| staging    | Workloads                                 | `staging`           | `:8081` http, `:8444` https | `<app>.staging.pukarsubedi.com` |
| production | Workloads                                 | `production`        | `:8082` http, `:8445` https | `<app>.pukarsubedi.com`         |

Ingress hosts follow `<application>.<environment>.<domain>`, with the environment segment
omitted in production, e.g. `chat.staging.pukarsubedi.com` and `chat.pukarsubedi.com`.

Each environment has a matching Argo CD `AppProject` (`platform`, `staging`, `production`)
that restricts which cluster its applications can deploy to.

## Quick start

Requires `docker`, `k3d`, `kubectl`, `helm`, and `openssl`. If the Kargo admin Secret does not
exist yet, bootstrap also requires the Kargo CLI v1.12.8 on `PATH`.

```sh
./scripts/cluster.sh create      # control, staging, production (idempotent)
./scripts/bootstrap.sh           # install Argo CD, kargo, cert-manager register spokes, apply root app
./scripts/cluster.sh status
```

`bootstrap.sh` can be re-run at any time, e.g. after recreating a workload cluster, to refresh
its credentials in Argo CD. Cluster credentials are stored only as in-cluster Secrets.
It also creates the `kargo-admin` Secret in the control cluster before applying the root
application. If that Secret already exists, its credentials are validated and preserved.
When creating it for the first time, bootstrap requires the Kargo CLI at v1.12.8 and OpenSSL,
generates a random administrator password and signing key, hashes the password with the
matching Kargo CLI, and displays the password once.
Store it securely; neither credential is committed to Git.

## Onboarding a new application

1. Create a wrapper chart in `apps/<app>/`:

   ```yaml
   # apps/<app>/Chart.yaml
   apiVersion: v2
   name: <app>
   version: 0.1.0
   dependencies:            # or put manifests in apps/<app>/templates/
     - name: <chart>
       version: <version>
       repository: <repo-url>   # oci://... also works
   ```

   Add `values.yaml` (shared) and `values-staging.yaml` / `values-production.yaml`
   (per-environment, e.g. image tag, replicas, and ingress host such as
   `<app>.staging.pukarsubedi.com` / `<app>.pukarsubedi.com`). Run `helm dependency build apps/<app>`
   and commit `Chart.lock`.

2. Add `clusters/staging/<app>.yaml` (copy `clusters/staging/traefik.yaml` and replace
   `traefik` with `<app>`, and set the destination namespace).

3. Once validated in staging, promote by adding `clusters/production/<app>.yaml` in the same way.

The root application picks up new files under `clusters/` automatically; no other wiring needed.
Application names must be unique, so prefix them with the environment (`staging-<app>`).
