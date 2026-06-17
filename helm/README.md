# Helm bundle — Phase 0

**Status:** Skeleton v0.1 — not yet deployed.
**Companion docs:** `prd.md`, `phase0-poc-sizing.md`, all runbooks.

This bundle is the *implementation* of the architecture in `prd.md`. Every chart maps to a section of the PRD; every load-bearing template encodes a runbook invariant.

We deliberately do **not** depend on the upstream Bitnami/community Thanos chart. Our requirements diverge enough (tier-per-plane bucket layout, mTLS SAN-vs-tenant validation, dead-man's-switch heartbeat, per-tenant override ConfigMap shapes, hybrid recording-rule placement) that a thin hand-rolled chart is cheaper to operate than a heavily-templated wrapper. The cost is ~300 lines of YAML per chart we'd otherwise inherit; the benefit is no upgrade surprise.

---

## 1. Directory layout

```
helm/
├── README.md                                # this file
├── charts/
│   ├── edge/                                # per-cluster (deployed × 20 in Phase 0, × 700 at full scale)
│   │   ├── Chart.yaml
│   │   ├── values.yaml                      # baseline + tier overrides
│   │   └── templates/
│   │       ├── prometheus-statefulset.yaml  # HA pair, remote_write, drop rules
│   │       ├── prometheus-configmap.yaml    # scrape config + relabel
│   │       ├── prometheus-rules.yaml        # edge recording rules (PRD §7.3)
│   │       ├── certificate.yaml             # cert-manager CR for mTLS client (PRD §11)
│   │       ├── drop-rules-configmap.yaml    # defense-in-depth label drops (PRD §5.3)
│   │       ├── alertmanager-statefulset.yaml  # gold tier only — conditional render
│   │       └── _helpers.tpl                 # labels, naming
│   ├── plane/                               # per regional plane (deployed × 2 in Phase 0, × 3-4 at full scale)
│   │   ├── Chart.yaml
│   │   ├── values.yaml
│   │   └── templates/
│   │       ├── receive-statefulset.yaml     # 6 pods, RF=3
│   │       ├── receive-hashring-configmap.yaml  # the file driven by hashring runbook §4
│   │       ├── receive-server-certificate.yaml  # server cert via cert-manager
│   │       ├── receive-limits-configmap.yaml    # per-tenant quotas (cardinality runbook §5.2)
│   │       ├── compactor-statefulset.yaml   # ONE PER BUCKET, anti-parallel
│   │       ├── store-gateway-statefulset.yaml
│   │       ├── querier-deployment.yaml
│   │       ├── query-frontend-deployment.yaml
│   │       ├── query-frontend-overrides-configmap.yaml  # per-tenant qfe limits (qfe runbook §5.3)
│   │       ├── ruler-statefulset.yaml
│   │       ├── memcached-statefulset.yaml
│   │       ├── alertmanager-statefulset.yaml
│   │       ├── objstore-secret.yaml         # StorageGRID credentials (one per tier)
│   │       └── _helpers.tpl
│   ├── global/                              # global query + alertmanager tier (deployed × 1)
│   │   ├── Chart.yaml
│   │   ├── values.yaml
│   │   └── templates/
│   │       ├── querier-deployment.yaml      # dials per-plane queriers
│   │       ├── query-frontend-deployment.yaml
│   │       ├── memcached-statefulset.yaml
│   │       ├── alertmanager-statefulset.yaml
│   │       └── _helpers.tpl
│   └── meta/                                # meta-monitoring stack (deployed × 2 in Phase 0)
│       ├── Chart.yaml
│       ├── values.yaml
│       └── templates/
│           ├── prometheus-statefulset.yaml
│           ├── prometheus-configmap.yaml    # scrapes own region's primary plane + cross-peer
│           ├── receive-statefulset.yaml     # small, RF=2
│           ├── alertmanager-statefulset.yaml
│           ├── heartbeat-cronjob.yaml       # the dead-man's-switch (meta runbook §4)
│           └── _helpers.tpl
└── apps/                                    # Flux deployment (PRD §13.1)
    ├── README.md                            # onboarding procedure (Flux)
    ├── sources/
    │   ├── gitrepository.yaml               # the GitRepository CR every workload uses
    │   └── helmrepository.yaml              # any upstream chart repos (memcached, etc.)
    ├── infra/                               # platform components (deployed first)
    │   ├── kustomization.yaml               # Kustomize index aggregating below
    │   ├── plane-poc-eu1.yaml               # HelmRelease for plane chart, eu1 values
    │   ├── plane-poc-eu2.yaml
    │   ├── global.yaml
    │   ├── meta-eu1.yaml
    │   └── meta-eu2.yaml
    ├── tenants/
    │   ├── kustomization.yaml
    │   └── _template/                       # template cluster directory
    │       ├── kustomization.yaml
    │       └── helmrelease.yaml             # HelmRelease for edge chart with cluster values
    └── root-kustomization.yaml              # Flux Kustomization that owns apps/infra and apps/tenants
```

---

## 2. Where the decisions are encoded

For reviewers reading the chart for the first time, here's the map from PRD decisions to templates:

| PRD decision | Encoded in |
| --- | --- |
| Receive RF=3, quorum 2 (PRD §4.1) | `charts/plane/values.yaml` + `receive-statefulset.yaml` args |
| Tier-per-plane buckets (PRD §6.2) | `charts/plane/values.yaml: tiers[]` drives one Compactor per tier |
| Mandatory labels (PRD §5.2) | `charts/edge/templates/prometheus-configmap.yaml` external_labels |
| Per-tenant quotas (PRD §5.3) | `charts/plane/templates/receive-limits-configmap.yaml` |
| Per-tenant QFE limits (PRD §7.1) | `charts/plane/templates/query-frontend-overrides-configmap.yaml` |
| Hybrid recording rules (PRD §7.3) | edge rules in `charts/edge/templates/prometheus-rules.yaml`; central in plane Ruler |
| Tiered alerting fallback (PRD §9.1) | `charts/edge/values.yaml: tier` conditionally renders local Alertmanager |
| mTLS client cert (PRD §11.1) | `charts/edge/templates/certificate.yaml` with SAN = cluster ID |
| Native histograms mandate (PRD §10.2) | `charts/edge/templates/prometheus-statefulset.yaml` feature flag + remote_write protobuf |
| StorageGRID per plane (PRD §6.1) | `charts/plane/templates/objstore-secret.yaml` per tier |
| Cross-peer meta scrape (PRD §16) | `charts/meta/templates/prometheus-configmap.yaml` |
| External heartbeat (meta-monitoring runbook §4) | `charts/meta/templates/heartbeat-cronjob.yaml` |

| Runbook invariant | Encoded in |
| --- | --- |
| One Compactor per bucket (compactor runbook §0 rule 2) | `compactor-statefulset.yaml` renders ONE StatefulSet per `tier`, with `replicas: 1` and a lease-based active/passive controlled by leader-election args |
| Hashring ConfigMap matches StatefulSet replicas (hashring runbook §0 rule 4) | `receive-hashring-configmap.yaml` template iterates over the SAME `replicas` value used by `receive-statefulset.yaml` |
| Edge drop rules in git (cardinality runbook §5.1.4) | `charts/edge/templates/drop-rules-configmap.yaml` + Flux HelmRelease `valuesFrom` override |
| Active-shields registry implied by per-tenant overrides (qfe runbook §6) | `query-frontend-overrides-configmap.yaml` is the file that registry entries point at |
| Reloader sidecar on cert paths (cert runbook §5.F) | every StatefulSet/Deployment that mounts a cert Secret has the `reloader.stakater.com/auto: "true"` annotation |
| `maxUnavailable: 1` on Receive (hashring runbook §12 rule 1) | `receive-statefulset.yaml` updateStrategy |

---

## 3. Conventions

- **Image tags pinned to digests, not floating tags.** PoC may relax this; production never.
- **All secrets are sealed-secrets** (the `objstore-secret.yaml` template renders a `SealedSecret`, not a `Secret`). Plaintext secret manifests are forbidden in git.
- **Every component has the `reloader.stakater.com/auto: "true"` annotation** on the workload that consumes a Secret/ConfigMap mounting certs or tenant overrides. Cert runbook §5.F is the reason; don't remove it.
- **External labels on edge Prometheus are mandatory** (`tenant`, `team`, `cluster`, `region`, `plane`, `env`, `cluster_role`). Missing labels = Receive rejects (PRD §5.2).
- **PriorityClass:** all primary-plane components are `priorityClassName: thanos-platform-critical`; edge Prometheus is `cluster-platform-critical`. PriorityClass manifests live outside this chart (cluster baseline).
- **Anti-affinity required:** Receive pods are required (not preferred) anti-affine by hostname (sizing §3.1). Other tiers preferred.
- **Resource requests are the sizing targets from `phase0-poc-sizing.md`** — change them there first, here second.

---

## 4. Bronze tier — wired but disabled

Bronze is **fully wired through every chart**: plane Receive / Store Gateway / Compactor templates iterate enabled tiers; meta-stack scrape config has a commented `bronze:` block per plane; the receive-limits ConfigMap publishes bronze defaults (tighter than silver per cardinality-bomb.md §12).

Enabling bronze on a plane is a Phase 2 decision (PRD §17). The checklist:

1. **Provision the bucket** on StorageGRID: `poc-eu<N>-bronze` with IAM credentials.
2. **Commit the SealedSecret** `poc-eu<N>-bronze-objstore-config` (kubeseal-encrypted, never plaintext).
3. **Flip** `tiers.bronze.enabled: true` in `apps/infra/plane-poc-eu<N>.yaml`.
4. **Uncomment** the bronze block in `apps/infra/meta-eu<N>.yaml` `perTier:` so meta scrapes the new bronze components.
5. **Confirm tier-default tenant overrides** are in scope: the values in `receive.limits.tierDefaults.bronze` are the contract; onboarding PRs for bronze tenants must apply these as explicit overrides (cardinality-bomb.md §12 footgun).
6. **Review** the cardinality-bomb runbook §4.4 collateral-damage path — bronze shares Receive partitions more aggressively; one bronze bomb hits more neighbours.
7. **Run a chaos drill** before promoting the first bronze tenant: cardinality-bomb.md §8.2 scenario 6 specifically on a bronze tenant.

The chart will render and deploy bronze components correctly with steps 1–4 alone. Steps 5–7 are the operational obligations, not chart obligations.

## 5. Not yet in scope (deferred to Phase 1+)

- DR drill automation (PRD §17 Phase 2).
- Cross-region failover for global tier.
- Native-histogram dashboard helpers (Phase 1 polish).
- Phase 2 Flux multi-tenancy via `serviceAccountName` per Kustomization.
- Phase 2+ chargeback dimensions beyond active series (samples ingested, storage GB, query CPU/mem — PRD §14.2).

## 5a. Chargeback chart (Phase 2 — wired but operationally gated)

The chargeback pipeline (`chargeback.md`, `helm/charts/chargeback/`) is wired into the bundle as a separate chart per plane. It depends on the plane being up for 30+ days (recording rules need history) and on finance sign-off of the cost model.

`apps/infra/chargeback-poc-eu*.yaml` HelmReleases ship `billingApi.enabled: false`; the chart deploys recording rules and the monthly CronJob but does NOT push to the billing API until finance confirms the integration. See `helm/charts/chargeback/README.md` for the validation gate.

Documented coupling: the plane chart's Ruler mounts a projected volume that includes `thanos-ruler-rules-chargeback` as an optional source. Editing the plane Ruler's `volumes.rules.projected.sources` is required if a future chart also produces rules.

---

## 6. How to deploy (PoC)

Order matters. Each step has a validation gate before the next.

1. Bootstrap Flux in each cluster (meta, plane, global, tenant) — `flux bootstrap git ...` against this repo, scoped to the right path. Bootstrap itself is out of scope of this chart; cluster baseline owns it.
2. Apply `apps/sources/` first (the `GitRepository` and any `HelmRepository` CRs). Validate Flux reports `Ready=True` on the sources.
3. Apply `apps/infra/kustomization.yaml` to deploy `charts/meta/` to each meta cluster (`meta-eu1`, `meta-eu2`). Validate per `meta-monitoring-outage.md` §8.
4. Apply `apps/infra/` to deploy `charts/plane/` to each plane cluster (`poc-eu1`, `poc-eu2`). Validate per `receive-hashring-rebalance.md` §11 and `compactor-halt.md` §0.
5. Apply `apps/infra/` to deploy `charts/global/` to the global tier cluster. Validate via end-to-end PromQL across both planes.
6. Onboard the 20 PoC clusters via `apps/tenants/` PRs — each clones `_template/` to a new cluster directory. One wave at a time per cluster mix in `phase0-poc-sizing.md` §2.1.

Rollback for each step: revert the PR that added the HelmRelease (or its `valuesFrom` override). Flux observes the GitRepository and uninstalls / reverts within the configured reconciliation interval. **Do not** `helm uninstall` directly — Flux will re-apply and you'll fight your own reconciler.

---

*Skeleton v0.1. Every file under `charts/` is a working starting point, not a finished chart. Iterate against real PoC clusters in week 1.*
