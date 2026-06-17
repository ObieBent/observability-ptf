# CLAUDE.md — Working notes for the BNP CIB observability project

This repo is a **design / planning workspace** for a Thanos-based metrics observability platform that will serve ~700 Kubernetes clusters across 3–4 regional planes, mostly on-prem at BNP CIB.

There is no application code here yet. The artifacts are PRDs, sizing docs, runbooks, and (later) GitOps manifests.

---

## Key documents

| File | Purpose | Status |
| --- | --- | --- |
| `prd.md` | The locked PRD for the platform. **Source of truth for architectural decisions.** | v0.2 — decisions captured |
| `phase0-poc-sizing.md` | Detailed PoC hardware + capacity request. Companion to `prd.md` §17. | v0.1 — planning targets |
| `runbooks/compactor-halt.md` | On-call runbook for Thanos Compactor halts. Required before Phase 0 entry. | v0.1 |
| `runbooks/receive-hashring-rebalance.md` | Planned + unplanned Receive hashring change procedures. Required before Phase 0 entry. | v0.1 |
| `runbooks/cardinality-bomb.md` | Joint platform/tenant response when a tenant emits high-cardinality labels. Required before Phase 0 entry. | v0.1 |
| `runbooks/querier-oom-and-frontend-queue.md` | Read-path saturation — Querier OOM and QFE queue backup, treated as one cascade-prone failure. Required before Phase 0 entry. | v0.1 |
| `runbooks/meta-monitoring-outage.md` | What to do when the platform that watches the platform is down. Required before Phase 0 entry. | v0.1 |
| `runbooks/mtls-cert-rotation-failure.md` | mTLS cert chain failures: edge client, Receive server, CA, StorageGRID endpoint, reload/SAN/clock errors. Required before Phase 0 entry. | v0.1 |
| `runbooks/active-drops.md` | Registry of all live emergency write-path drops (edge label/metric drops, tenant blocks). Source of truth; updated by cardinality-bomb runbook. | v0.1 |
| `runbooks/active-shields.md` | Registry of all live emergency read-path shields and bridge certs. Source of truth; updated by qfe and cert runbooks. | v0.1 |
| `helm/` | Phase 0 Helm bundle skeleton: four charts (edge / plane / global / meta) deployed via FluxCD app-of-apps. See `helm/README.md`. | v0.1 |
| `chargeback.md` | Chargeback pipeline design — cost model, monthly export, statement archive, dispute resolution. Phase 2 deliverable per PRD §14. | v0.1 |
| `helm/charts/chargeback/` | Chargeback chart: recording rules (mounted by plane Ruler), monthly export CronJob, cost-model + tenant ledger ConfigMaps. `billingApi.enabled: false` until finance sign-off. | v0.1 |

When new artifacts land (runbooks, Helm bundles, capacity models), add them to this table.

---

## Locked decisions — do not re-litigate without an explicit ask

These are decided in `prd.md` v0.2. If the user touches one, treat it as reopening that decision, not as a fresh question.

- **Ingest:** Thanos Receive (push), RF=3, quorum=2. No synchronous cross-DC replication.
- **Topology:** 3–4 regional planes + global Query Frontend + global Querier (SRE-only).
- **Object storage:** NetApp StorageGRID (existing). Bucket layout = **tier-per-plane** (gold/silver/bronze × planes → 9–12 buckets, one Compactor per bucket).
- **Tenant unit:** team / application (multiple `tenant_id`s allowed per team).
- **Cardinality control:** defense in depth — edge drop list + hard Receive quotas + chargeback.
- **Edge agent:** full Prometheus HA pair + `remote_write`. Native histograms mandated for new instrumentation.
- **mTLS:** per-cluster certs via internal PKI + cert-manager, short-lived (≤ 90d).
- **Recording rules:** hybrid — edge for SLI rollups, central Ruler for cross-cluster SLOs.
- **Alerting:** tiered local fallback — gold has local Alertmanager, silver/bronze rely on Ruler.
- **Visualization:** Grafana per regional plane.
- **Retention:** 30d raw / 90d 5m / 13mo 1h. 24mo opt-in for gold regulated tenants.
- **Caching:** memcached cluster per plane.
- **Onboarding:** Flux app-of-apps Helm bundle (HelmRelease + Kustomization); SLO < 30 min PR-to-first-metric.
- **Chargeback v1:** active series per team only.
- **Residency:** tenant queries stay regional; SRE crosses planes via global Querier.
- **Platform SLO:** 99.95% query / 99.99% ingest (ingest defined relative to edge Prometheus WAL window — see `prd.md` §8.1).
- **Team:** dedicated SRE squad, 5–8 FTE, 24×7.

---

## Open questions (active)

Tracked in `prd.md` §20. Summary:

1. Exact DC distribution of the 700 clusters → drives plane count (3 vs 4).
2. StorageGRID per-plane capacity and IOPS budget for Compactor.
3. Vault PKI vs. Venafi as the internal CA.
4. Grafana OSS vs. Enterprise per plane.
5. Global Alertmanager topology (one cluster vs. per-plane federation).
6. Native histogram exporter coverage gap analysis.
7. Jurisdictional retention exceptions beyond 13mo.
8. Whether to switch edge agent to Grafana Alloy when Loki/Tempo workstreams join.

---

## Working conventions for editing these docs

- **PRD changes:** bump the version in the header (`Draft v0.2 → v0.3`) and update `Last updated`. Decisions go in the body; tradeoff reasoning goes in `Why:` lines when non-obvious.
- **Sizing changes:** never edit `phase0-poc-sizing.md` numbers without explaining the basis. Every number in there is a hypothesis; PoC measurements replace them.
- **New decision:** if the user makes one, update the PRD section **and** update the "Locked decisions" list above.
- **Reversal:** if a locked decision is reopened, capture the reason in the PRD section's body — don't silently flip it.
- **Numbers discipline:** any aggregate number (samples/s, bytes/s, series, $) should show its derivation in one line. The PRD already caught one off-by-25× ingest-bandwidth bug; this is why.

---

## Style for working with this user

- They asked for **interview-driven planning** with detailed tradeoffs — keep using `AskUserQuestion` in rounds of 3–4 when a section has multiple open decisions, not in long bursts.
- They prefer **recommendations called out explicitly** (not buried in options) when they ask for one.
- They like the PoC / Phase model from the PRD — when proposing new work, slot it into a phase.
- They want **non-obvious risks flagged in writing**, not just verbally — e.g., the StorageGRID `LIST` throttle, mTLS rotation under load, the 99.99% ingest definition trick.

---

## Things to **not** do

- Don't add application code unless asked — this is a planning workspace.
- Don't generate runbooks, Helm charts, or GitOps manifests proactively; wait for a Phase 1 ask.
- Don't reframe locked decisions as "options" again — they were decided in v0.2.
- Don't pad documents with executive summaries or boilerplate; this team works from the decisions and the numbers.
- Don't invent capacity figures — derive from the assumptions table in `prd.md` §3 and show the math.

---

*Companion memory: see `~/.claude/projects/-Users-borisassogba-Documents-consultancy-bnp-cib/memory/project_thanos_observability.md` for the same decision set with `[[link]]`-style cross-references for future sessions.*
