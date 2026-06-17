# Flux app-of-apps

This directory drives Flux deployment of the chart bundle. Flux watches the `GitRepository` defined in `sources/`, then reconciles each `HelmRelease` in `infra/` (platform) and `tenants/` (per-cluster edge bundle).

---

## Layout

```
apps/
├── sources/
│   ├── gitrepository.yaml          # Flux source pointing at this repo
│   └── helmrepository.yaml         # Upstream chart repos (memcached if used)
├── infra/
│   ├── kustomization.yaml          # Flux Kustomization watching infra/
│   ├── plane-poc-eu1.yaml          # HelmRelease for charts/plane with eu1 values
│   ├── plane-poc-eu2.yaml
│   ├── global.yaml                 # HelmRelease for charts/global
│   ├── meta-eu1.yaml               # HelmRelease for charts/meta on meta-eu1
│   └── meta-eu2.yaml
├── tenants/
│   ├── kustomization.yaml          # Flux Kustomization watching tenants/
│   ├── _template/                  # cloned per cluster — DO NOT deploy directly
│   │   ├── kustomization.yaml
│   │   └── helmrelease.yaml
│   └── (one directory per onboarded cluster)
└── root-kustomization.yaml         # Flux Kustomization that aggregates infra/ + tenants/
```

---

## Order of apply

Flux dependencies (`spec.dependsOn` on Kustomizations) enforce this:

1. `sources/` — `GitRepository` and `HelmRepository` CRs.
2. `infra/meta-*` — meta-stacks first (we want visibility before deploying primary planes).
3. `infra/plane-*` — primary planes.
4. `infra/global` — global query tier (depends on planes being up).
5. `tenants/*` — edge bundles in each onboarded cluster.

Each step gates the next via `dependsOn` + `wait: true`. A failed plane apply blocks tenant onboarding — intentional.

---

## Onboarding a new cluster (PRD §13.1)

1. Copy `tenants/_template/` to `tenants/<cluster-id>/`.
2. Edit `tenants/<cluster-id>/helmrelease.yaml`:
   - Set `cluster.id`, `cluster.region`, `cluster.plane`, `cluster.env`, `cluster.role`, `cluster.tenant`, `cluster.team`.
   - Set `prometheus.remoteWrite.url` and `prometheus.remoteWrite.tlsConfig.serverName` based on `cluster.plane`.
3. Open PR. After merge, Flux in the target cluster picks up the new directory on next reconciliation (default 5 min).
4. Validate first metric within 30 min per PRD §13.2 SLO.

The PR template (`tenants/_template/helmrelease.yaml`) fails fast at chart-render time if any required field is missing (see `charts/edge/templates/_helpers.tpl: edge.requireClusterIdentity`).

---

## Rollback

Revert the PR. Flux reconciles the deletion on next sync. Do **not** `helm uninstall` directly — Flux will re-apply and you'll fight your own reconciler.

For partial rollback (e.g., revert a tenant-override values change without removing the HelmRelease): revert the override commit; Flux re-applies the previous state.

---

## What Flux does not do here

- **Image automation:** disabled. We pin digests in values; Renovate or a similar tool opens PRs to bump.
- **Notifications:** Flux's notification controller posts reconciliation outcomes to the SRE channel. Configured at the cluster baseline level, not here.
- **Multi-tenancy via `serviceAccountName`:** Phase 2. For Phase 0, all reconciliation runs as cluster-admin in each cluster (acceptable for a single platform team).
