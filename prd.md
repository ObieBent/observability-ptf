# PRD — Thanos-based Observability Platform for 700 Kubernetes Clusters

**Status:** Draft v0.2 (decisions captured)
**Owner:** TBD
**Last updated:** 2026-06-16

---

## 1. Background & Problem Statement

We will operate ~700 Kubernetes clusters across 3–4 regions, mostly on-prem / private cloud. Today, metrics observability is fragmented, short-lived, and unreliable at this scale. We need a **single global metrics plane** that:

- Aggregates metrics from all 700 clusters with predictable latency.
- Provides 13 months of retention on existing on-prem object storage (NetApp StorageGRID).
- Supports per-team multi-tenancy with hard isolation guarantees.
- Survives partial regional outages and noisy-neighbor tenants.
- Stays within a defensible cost envelope.

Thanos is the chosen foundation: object-storage-native, horizontally scalable, PromQL-compatible, mature OSS.

---

## 2. Goals & Non-Goals

### 2.1 Goals
- **G1.** Unified PromQL endpoint over all 700 clusters (SRE-scoped global; tenant-scoped regional).
- **G2.** Retention: 30d raw / 90d 5m / 13mo 1h on object storage.
- **G3.** P95 instant-query latency < 2s for last-1h; < 10s for last-7d; < 30s for last-90d.
- **G4.** Platform SLO: **99.95% query availability / 99.99% ingest durability** (see §8 for the precise definition).
- **G5.** Per-team quotas: active series, ingest rate, query concurrency/memory, max series per query.
- **G6.** Self-service onboarding for new clusters in < 30 min via GitOps.
- **G7.** Per-team chargeback on active-series steady-state cost.

### 2.2 Non-Goals (initial release)
- Logs and traces (Loki/Tempo are a separate workstream, but edge agent choice must not preclude them).
- Replacing per-cluster Prometheus for short-term scrape and local alerting.
- Synthetic monitoring / RUM / APM / continuous profiling.

---

## 3. Scale & Capacity Assumptions

| Dimension | Assumption | Notes |
| --- | --- | --- |
| Clusters | 700 | Distributed across 3–4 regional planes |
| Avg active series per cluster | 1.5M | To be validated in Phase 0 |
| Total active series | ~1.05B | Drives Store/Querier sizing |
| Avg samples/sec per cluster | 250k | 15s scrape, mix of 30s targets |
| Total ingest | ~175M samples/sec | Drives Receive sizing |
| Compressed ingest bandwidth | ~200–350 MB/s aggregate | Snappy, ~1–2 bytes/sample; revised from earlier 3.5–7 GB/s estimate |
| Object storage growth | ~80–150 TB/month raw, ~25–50 TB/month post-compaction+downsample | StorageGRID sizing input |
| Query QPS (peak) | 200–1000 PromQL/s | Dashboards + Ruler + ad-hoc |
| Regional planes | 3–4 | EMEA / Americas / APAC pattern |

> **All numbers above are placeholder assumptions** and must be re-measured in Phase 0 against ≥ 20 real clusters.

---

## 4. Architecture Decisions

### 4.1 Ingest model: **Thanos Receive (push)**
- Clusters `remote_write` to a regional Receive hashring.
- Outbound-only from clusters — fits bank firewall posture.
- Receive replication factor 3, write quorum 2, per regional plane.
- No cross-DC synchronous Receive replication (see §8 for the durability argument).

### 4.2 Topology: **Regional planes + global query tier**
- 3–4 **regional planes**, each fully self-contained: Receive, object-storage buckets, Compactor(s), Store Gateway, Querier, Ruler, Alertmanager, memcached.
- **Global tier:** Thanos Query Frontend + a global Querier that fans out to per-plane Queriers via StoreAPI. Used by SRE only; tenant traffic stays regional.
- Each plane's object storage is local to that plane (no cross-region replication of buckets in v1).

### 4.3 Component layout per plane

| Component | Role | HA model |
| --- | --- | --- |
| Prometheus (HA pair) | Per-cluster scrape, local alerting, remote_write | 2 replicas per cluster |
| Receive | Stateful ingest hashring, writes blocks to object store | ≥ 3 replicas, RF=3, quorum=2 |
| Compactor | Compaction + downsampling per bucket | Active-passive (leader election); 1 process per bucket |
| Store Gateway | Serves historical blocks from object store | Stateless, sharded by time + tenant |
| Querier | PromQL fan-out across Receive + Store + Ruler | Stateless, HPA |
| Query Frontend | Time-split, cache, queue, per-tenant priority | Stateless, HPA |
| Ruler | Cross-cluster recording + alerting rules | ≥ 2 replicas with dedup |
| Memcached | Index + chunks + results cache | Cluster per plane, ≥ 3 nodes |
| Alertmanager | Routing, dedup, silences | HA cluster ≥ 3 |

### 4.4 Global tier
- **Thanos Query Frontend** (global) → splits time ranges, caches results, retries, queues with SRE/tenant priority.
- **Global Querier** dials each plane's Querier via StoreAPI.
- Cross-region read is **restricted to SRE / platform-ops principals** via the Querier middleware; tenant queries are routed to the home plane.

---

## 5. Multi-Tenancy & Isolation

### 5.1 Tenant model
- **Tenant unit = team / application.** A team owns one or more `tenant_id`s.
- Tenant ID injected at remote_write (`THANOS-TENANT` header), enforced at Receive and at Querier.

### 5.2 Mandatory labels (enforced at ingest)
`tenant`, `team`, `cluster`, `region`, `plane`, `env` (prod/preprod/dev), `cluster_role` (gold/silver/bronze).
Writes missing any of these are rejected.

### 5.3 Cardinality control — defense in depth
1. **Edge drop list** in Prometheus relabel rules (UUIDs, request IDs, user IDs, opaque path segments).
2. **Hard per-team active-series quota** at Receive — writes rejected with 429 above limit; team-scoped, not global.
3. **Soft alert + chargeback** at 70/85/95% of quota; weekly cardinality report to team leads.
4. Per-query limits: max series, max samples scanned, max execution time, max memory.

### 5.4 Isolation tiers
| Tier | Receive | Bucket | Compactor | RPO/RTO |
| --- | --- | --- | --- | --- |
| **Gold** | Dedicated hashring partition | `{plane}-gold` | Dedicated | Hot 0–30s / RTO 30 min |
| **Silver** | Shared with priority | `{plane}-silver` | Shared in tier | Hot ≤ 30s / RTO 1 h |
| **Bronze** | Shared | `{plane}-bronze` | Shared in tier | Hot ≤ 2 min / RTO 4 h |

---

## 6. Storage & Retention

### 6.1 Backend: **NetApp StorageGRID** (existing on-prem platform)
- Strong-consistency S3 API; good fit for Thanos block semantics.
- Per-plane endpoints; no cross-plane bucket access in v1.
- Capacity planning: provision for 18 months of growth headroom from day one.

### 6.2 Bucket layout: **tier-per-plane**
- 3–4 planes × 3 tiers = **9–12 buckets total** → **9–12 Compactor processes** (one per bucket, hard constraint).
- Each bucket prefixed by `tenant_id/` for IAM scoping and listing locality.

### 6.3 Retention
- Raw: **30 days**
- 5-minute downsampled: **90 days**
- 1-hour downsampled: **13 months**
- Regulated gold tenants can opt in to **24 months** at 1h (chargeback applies).

### 6.4 Compactor safety
- One Compactor per bucket (parallel Compactors on the same bucket corrupt data — operational hard rule).
- Leader election via shared lease; active-passive HA.
- Compactor halt → on-call runbook; do **not** restart blindly.

---

## 7. Query Path

### 7.1 Components per plane
- **Query Frontend** in front of Querier:
  - Time-range splitting (24h chunks for long queries).
  - Results cache in memcached.
  - Per-tenant queueing and concurrency limits.
  - Retry with backoff.
- **Querier** fans out to Receive (hot, last ~2h) + Store Gateway (cold) + Ruler.
- **Store Gateway** sharded by time (recent vs. historical) and by tenant hash.

### 7.2 Caching tier — **memcached cluster per plane**
- Three logical caches: index cache, chunks cache, query results cache.
- Sized at ~10–20% of bucket index footprint (validated in PoC).
- Redis considered and rejected: worse fit for chunk-cache access pattern.

### 7.3 Recording rules — **hybrid**
- **Edge (per-cluster Prometheus):** per-cluster SLI rollups, kube-state aggregations, high-cardinality reductions that don't need cross-cluster context. Reduces `remote_write` volume.
- **Central (Thanos Ruler):** cross-cluster SLOs, BU-level aggregates, capacity rollups, alerting on global properties.
- Rule taxonomy and naming convention is part of onboarding boilerplate.

---

## 8. Reliability, HA, DR

### 8.1 Targets

| SLO | Target | Definition |
| --- | --- | --- |
| Query availability | **99.95%** | Successful PromQL response within P99 latency budget, per tenant, per plane |
| Ingest durability | **99.99%** | Fraction of samples emitted by Prometheus that land in object storage within the local `remote_write` retry window (default 2h WAL) |
| Hot RPO | ≤ 30 s | Receive replication factor 3 |
| Cold RPO | ≤ 2 h | Block upload cadence |
| RTO (gold) | ≤ 30 min | Failover Querier + Receive within plane |
| RTO (silver) | ≤ 1 h | Standard plane recovery |
| RTO (bronze) | ≤ 4 h | Best-effort |

> **On the 99.99% ingest figure:** synchronous cross-DC replication would be prohibitively expensive. Instead we define ingest availability as **the probability that a sample emitted at the edge is durably stored in object storage before the cluster's local Prometheus WAL retention window expires (default 2h).** This makes short Receive outages absorbable by edge retries and is the only way the SLO is achievable without doubling the data plane.

### 8.2 HA design
- **Receive:** ≥ 3 replicas per plane, RF=3, quorum=2. Hashring config via ConfigMap reconciled by an operator.
- **Querier / Store Gateway / Frontend:** stateless, multi-AZ within plane, HPA.
- **Compactor:** active-passive per bucket. RTO in hours is acceptable; no data path dependency.
- **Object storage:** StorageGRID handles its own durability (erasure coding); no Thanos-level replication across planes in v1.

### 8.3 DR
- **In-plane DR:** another AZ in the same DC. Standard.
- **Cross-plane DR:** explicit non-goal for v1. If a whole plane is lost, that plane's recent (≤ 2h) data is lost; historical blocks are durable in StorageGRID.
- DR drills quarterly per plane in Phase 3.

---

## 9. Alerting & Rules

### 9.1 Tiered local alerting fallback
- **Gold / SEV1-capable clusters:** full local Prometheus HA + local Alertmanager. Critical alerts survive a full Thanos plane outage.
- **Silver clusters:** local Prometheus, no local Alertmanager — alerts via Thanos Ruler.
- **Bronze (dev/test):** local Prometheus optional; alerts via Thanos Ruler only.

### 9.2 Alert routing
- Local Alertmanagers federate to a central Alertmanager cluster for deduplication and ticketing integration.
- Per-team routing trees with PagerDuty / ServiceNow integration.

---

## 10. Edge Agent

### 10.1 Choice: **Full Prometheus HA pair + remote_write per cluster**
- Two Prometheus replicas per cluster with replica labels for Thanos dedup.
- Local TSDB (24h) for fast local queries during Thanos issues.
- `remote_write` to plane Receive, with edge relabel/drop rules from §5.3.

### 10.2 Native histograms — **mandate for new instrumentation, classic tolerated for legacy**
- 10–100× cardinality reduction on latency metrics. Greenfield is the moment to enforce.
- Edge agent and Thanos versions pinned to native-histogram-stable releases.
- Dashboard helpers ship as part of onboarding bundle.
- Classic histograms allowed only for unmodifiable third-party exporters; tracked in a registry with sunset dates.

---

## 11. Security & Network

### 11.1 mTLS — per-cluster certificates
- Internal CA (Vault PKI or Venafi — already in place) issues per-cluster client certs.
- **cert-manager** in each cluster pulls short-lived (≤ 90 day) certs and rotates automatically.
- Receive validates client cert SAN against tenant header on every write.
- Cert lifecycle is monitored as a first-class SLI (rotation lag, expiry alerts).

### 11.2 Network posture
- Clusters egress to plane Receive over internal MPLS / backbone.
- No public endpoints for Receive or Querier.
- SRE access via bastion + OIDC.

### 11.3 AuthZ
- Tenant-scoped query enforcement via Querier middleware (label injection on read).
- SRE / platform-ops role can cross planes; tenant roles cannot.

---

## 12. Visualization

### 12.1 Grafana — **per regional plane**
- One Grafana cluster per plane, tenant-aware datasources (per-team OIDC).
- Plane-scoped dashboards are the norm; truly global dashboards are SRE-only and built on Ruler-computed cross-cluster aggregates.
- Dashboards-as-code (JSON in Git) shipped via the onboarding bundle.

---

## 13. Onboarding

### 13.1 GitOps via FluxCD — **app-of-apps Helm bundle**
Each cluster onboarded by one PR that ships:

- Prometheus HA pair (with cluster-specific labels and tenant ID).
- cert-manager `Certificate` resource for the mTLS client cert.
- `remote_write` config to plane Receive.
- Edge relabel/drop rules.
- Edge recording rules (SLI rollups).
- Per-cluster Alertmanager (gold/silver only).
- Default dashboards.

### 13.2 SLO: onboarding a new cluster in ≤ 30 minutes from PR merge to first metric in Grafana.

---

## 14. Cost & Chargeback

### 14.1 Chargeback dimension v1: **active series (per team)**
- Cleanest proxy for steady-state cost (Receive memory + storage + Store Gateway index).
- Measured by per-tenant gauge exported by Receive.
- Monthly report per team; quotas + chargeback paired (you pay for what you reserved + overage).

### 14.2 Future (Phase 2+):
- Samples ingested (peak ingest cost).
- Storage GB (long-tail retention cost).
- Query CPU/memory (Querier cost attribution).

### 14.3 Cost transparency
- Public per-plane dashboard: cost per million active series, P95 query cost, top 20 teams by series.

---

## 15. Data Residency

- **Default:** raw series stay in their home plane.
- **Cross-plane reads:** allowed only for SRE / platform-ops via the global Querier; enforced at the Query Frontend.
- **Global SLO dashboards** rely on Ruler-computed low-cardinality aggregates; raw cross-plane fan-out is forbidden for tenant queries.

---

## 16. Meta-monitoring

- A **separate, smaller Prometheus + Thanos stack** monitors the platform itself.
- Hard rule: the primary plane never monitors itself in a way that creates a circular failure mode.
- Meta-stack runs in a dedicated cluster per region.

---

## 17. Phased Rollout

| Phase | Weeks | Scope | Exit criteria |
| --- | --- | --- | --- |
| **Phase 0 — PoC** | 1–8 | 2 small planes + global Querier, 20 clusters, real `remote_write`, real StorageGRID | Sizing data validated; query latency targets met on real workloads; Compactor stable on real bucket |
| **Phase 1 — Single-plane GA** | 9–20 | One full plane, 100 clusters, gold tier enabled, chargeback v1 | SLOs met for 4 weeks; tenant onboarding < 30 min |
| **Phase 2 — Multi-plane** | 21–36 | All 3–4 planes, 350 clusters, silver tier enabled, DR drill #1 | Cross-plane query path validated; per-plane Grafana live |
| **Phase 3 — Full scale** | 37–52 | 700 clusters, bronze tier, long-term retention enabled, legacy decommission | All clusters onboarded; legacy federation retired |

---

## 18. Team & Operations

- **Dedicated SRE squad: 5–8 FTE.** Owns Thanos, Receive sizing, Compactor, on-call, tenant support, capacity planning, runbooks.
- 24×7 on-call rotation with documented playbooks for Compactor halt, Receive hashring rebalance, Querier OOM, cache fleet failure, cert rotation failure.
- Quarterly DR drills (per plane).
- Monthly capacity review against `active_series_per_team` and bucket growth.

---

## 19. Success Metrics

- 100% of clusters onboarded by end of Phase 3.
- P95 query latency targets met for 4 consecutive weeks per plane.
- 99.95% query / 99.99% ingest SLOs met per published definition.
- < 1 platform-induced data-loss incident / quarter.
- Per-team active-series chargeback report published monthly from Phase 1.
- ≥ 80% of legacy federation / long-term-storage workflows decommissioned by end of Phase 3.

---

## 20. Remaining Open Questions

1. Exact DC distribution of the 700 clusters → drives plane count (3 vs 4).
2. StorageGRID per-plane capacity headroom and IOPS budget for Compactor → validate in Phase 0.
3. Vault PKI vs. Venafi as the internal CA for cluster certs (operator preference).
4. Whether Grafana is Grafana OSS or Grafana Enterprise per plane (licensing decision).
5. Global Alertmanager topology — one cluster or per-plane with federation.
6. Native histogram exporter coverage gap analysis (which legacy exporters block the mandate).
7. Compliance scope per jurisdiction: any tenant where 13-month retention is insufficient?
8. Whether logs (Loki) and traces (Tempo) workstreams should share the edge agent — if so, switch from Prometheus to Grafana Alloy in Phase 2.

---

*End of PRD v0.2.*
