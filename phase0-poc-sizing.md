# Phase 0 PoC — Detailed Sizing

**Companion to:** `prd.md` v0.2, §17 (Phased Rollout).
**Status:** Draft v0.1
**Last updated:** 2026-06-16
**Purpose:** Concrete hardware + capacity request the SRE squad can hand to infra to stand up the 8-week PoC.

> All numbers are **planning targets** based on industry rules of thumb. The PoC's job is to replace these with measured values before Phase 1 hardware is ordered.

---

## 1. Scope recap

- **Duration:** 8 weeks.
- **Topology:** 2 small regional planes (call them `poc-eu1` and `poc-eu2`) + 1 global query tier.
- **Cluster count:** 20 representative clusters (see §2.1 for selection criteria).
- **Real dependencies:** real internal PKI, real NetApp StorageGRID, real cluster `remote_write` over MPLS, real Flux onboarding.
- **Out of scope for PoC:** bronze tier, chargeback v1, DR drill, native-histogram exporter migration.

---

## 2. Workload assumptions

### 2.1 Cluster mix (20 clusters, split 10 / 10 across planes)
Pick clusters that span the real production distribution — don't only pick small dev clusters or the PoC will under-size everything.

| Bucket | Count | Profile | Why include |
| --- | --- | --- | --- |
| Large prod | 4 | 3M active series, 500k samples/s | Validates Receive headroom and quota enforcement |
| Medium prod | 8 | 1.5M active series, 250k samples/s | Baseline reference |
| Small prod | 4 | 500k active series, 80k samples/s | Long-tail behavior, hashring skew |
| Preprod / dev | 4 | 1M active series, 150k samples/s | Catches dev-only label churn |

### 2.2 Aggregate workload (PoC totals)

| Metric | PoC total | Per plane (avg) | 700-cluster projection ratio |
| --- | --- | --- | --- |
| Active series | **30 M** | 15 M | 1.05 B / 30 M = **35×** |
| Samples/sec ingest | **5.0 M/s** | 2.5 M/s | 175 M/s / 5 M/s = **35×** |
| Compressed remote_write bandwidth | **~8 MB/s** | ~4 MB/s | ~280 MB/s aggregate (35×) |
| 2-hour block size (per replica, per plane) | **~2.5 GB** | — | ~85 GB / block / plane at full scale |
| Daily raw growth (post-Receive, pre-compaction) | **~90 GB/day** | ~45 GB/day | ~3.1 TB/day at full scale |
| Daily growth post-compaction + downsampling | **~30 GB/day** | ~15 GB/day | ~1 TB/day at full scale |

> **PRD §3 calibration:** the PRD had aggregate compressed ingest of 3.5–7 GB/s. That figure was off by ~25×; corrected here. Real-world snappy on Prom remote_write is ~1–2 bytes/sample. **Action: fix PRD §3 after PoC measurement confirms.**

---

## 3. Per-plane component sizing

All sizes are **per plane** unless stated. PoC runs 2 planes.

### 3.1 Thanos Receive (the heavy tier)

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas | **6 pods** | Hashring stability prefers ≥ 5; 6 gives 2-node maintenance headroom |
| Replication factor | **3** | Per PRD §4.1 |
| Write quorum | **2** | Standard |
| CPU per pod | **8 cores** (request) / 12 (limit) | ~75k samples/s/core × 6 = ~450k headroom vs 2.5M/s ingest × RF3 = 7.5M effective |
| Memory per pod | **32 GB** (request) / 48 (limit) | 15M series × RF3 / 6 pods × ~3 KB/series ≈ 22 GB + WAL + tx buffer |
| Local disk (WAL + buffer) | **200 GB NVMe** | ≥ 2h WAL + headroom for 2h block flush |
| `--receive.replication-factor` | 3 | |
| `--tsdb.retention` | 4h | Just above 2× block period; survives one missed flush |
| Anti-affinity | required | One Receive pod per node (avoid replica colocation) |

### 3.2 Thanos Store Gateway

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas | **3 pods per tier** (gold/silver) → **6 total** | Sharded by tenant hash within tier |
| CPU per pod | **4 cores** / 8 limit | Read-heavy, cache-bound |
| Memory per pod | **24 GB** / 32 limit | Index cache holds ~50–100 bytes/series; 15M × 100 B = 1.5 GB hot + chunks + lazy-loaded |
| Local disk | **50 GB SSD** | Index header cache (persisted) |
| `--index-cache-size` | 8 GB in-pod | Plus memcached as L2 |
| `--max-time` | adjusted per shard | Time-based sharding handled by sharder operator |

### 3.3 Thanos Querier (per plane)

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas | **3 pods** | Stateless; HPA target 60% CPU |
| CPU per pod | **4 cores** / 8 limit | PoC query QPS expected ~5–20/s; production will be 5–30/s/plane |
| Memory per pod | **16 GB** / 24 limit | PromQL working set + dedup buffers |
| `--query.max-concurrent` | 20 | Per pod |
| `--query.timeout` | 2m | |

### 3.4 Thanos Query Frontend (per plane)

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas | **2 pods** | Stateless |
| CPU per pod | **2 cores** / 4 limit | Light; routing + caching only |
| Memory per pod | **8 GB** / 12 limit | Results cache lives in memcached, not in-process |
| `--query-range.split-interval` | 24h | Standard |
| `--query-range.max-retries-per-request` | 3 | |

### 3.5 Thanos Compactor

One process per bucket — **hard rule** (parallel Compactors on the same bucket corrupt data).

For PoC: 2 planes × 2 tiers (gold + silver) = **4 buckets → 4 active Compactors** (+ 4 passive for HA via leader election).

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas per bucket | **2 (1 active, 1 passive)** | Lease-based leader election |
| CPU per pod | **4 cores** / 8 limit | Compaction is bursty; sized for peak compaction window |
| Memory per pod | **32 GB** / 48 limit | Loads block index during compaction — scales with biggest tenant's largest block |
| Local disk | **500 GB NVMe** | Working space for the largest block compaction + 2× safety |
| `--compact.concurrency` | 1 | Hard rule for PoC; revisit at scale |
| `--downsampling.disable` | false | Enable from day one to measure cost |

### 3.6 Thanos Ruler

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas | **2 pods** | Dedup via replica label |
| CPU per pod | **4 cores** / 8 limit | Cross-cluster aggregates can be heavy |
| Memory per pod | **16 GB** / 24 limit | TSDB for rule eval results before upload |
| Local disk | **100 GB SSD** | WAL + rule eval blocks |
| `--eval-interval` | 30s | |

### 3.7 Memcached (per plane)

Three logical caches (index, chunks, results) — can run as one cluster or three pools. For PoC: **one pool, three prefixes**, simpler to operate.

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas | **3 pods** | Min for consistent hashing & fault tolerance |
| CPU per pod | **2 cores** / 4 limit | Network-bound |
| Memory per pod | **24 GB** | Cache budget = ~10% of bucket index footprint; tune in PoC |
| Eviction | LRU | Default |

### 3.8 Alertmanager (per plane)

| Parameter | Value | Reasoning |
| --- | --- | --- |
| Replicas | **3 pods** | Gossip cluster |
| CPU per pod | **2 cores** / 4 limit | |
| Memory per pod | **4 GB** / 8 limit | Light |
| Local disk | **20 GB SSD** | Notification log + silences |

### 3.9 Per-plane footprint summary

| Component | Pods | CPU req (cores) | Mem req (GB) | Local disk (GB) |
| --- | --- | --- | --- | --- |
| Receive | 6 | 48 | 192 | 1,200 NVMe |
| Store Gateway | 6 | 24 | 144 | 300 SSD |
| Querier | 3 | 12 | 48 | — |
| Query Frontend | 2 | 4 | 16 | — |
| Compactor (2 buckets × 2) | 4 | 16 | 128 | 2,000 NVMe |
| Ruler | 2 | 8 | 32 | 200 SSD |
| Memcached | 3 | 6 | 72 | — |
| Alertmanager | 3 | 6 | 12 | 60 SSD |
| **Per plane total** | **29** | **124** | **644** | **~3.8 TB** |

---

## 4. Global tier (1 instance, sits outside both planes)

| Component | Pods | CPU req | Mem req | Notes |
| --- | --- | --- | --- | --- |
| Global Querier | 3 | 4 cores each | 16 GB each | Dials per-plane Queriers via StoreAPI |
| Global Query Frontend | 2 | 2 cores each | 8 GB each | SRE-only auth at this tier |
| Global Memcached | 3 | 2 cores each | 16 GB each | Results cache for global queries |
| Global Alertmanager | 3 | 2 cores each | 4 GB each | Federates plane Alertmanagers |
| **Global tier total** | **11** | **26** | **108** | |

---

## 5. Edge sizing (per cluster)

### 5.1 Prometheus HA pair (per cluster)

| Parameter | Medium prod (baseline) | Large prod | Small / dev |
| --- | --- | --- | --- |
| Replicas | 2 | 2 | 2 |
| Active series | 1.5 M | 3.0 M | 0.5–1.0 M |
| CPU req / limit | 4 / 8 cores | 8 / 16 cores | 2 / 4 cores |
| Memory req / limit | 12 / 20 GB | 24 / 40 GB | 6 / 12 GB |
| Local disk (TSDB 24h + WAL) | 100 GB SSD | 200 GB SSD | 40 GB SSD |
| `remote_write` queue config | `max_shards: 50`, `capacity: 10000`, `max_samples_per_send: 2000` | `max_shards: 100` | `max_shards: 20` |

### 5.2 Companion edge components (per cluster)
- cert-manager (already in cluster baseline) — issues mTLS client cert.
- Local Alertmanager **gold clusters only**: 2 replicas, 2 cores / 4 GB / 20 GB SSD.

### 5.3 Edge aggregate (20-cluster PoC)
- 40 Prometheus pods total: ~200 cores, ~600 GB RAM, ~3 TB SSD across the fleet (already on cluster hardware, no central infra ask).

---

## 6. StorageGRID sizing

### 6.1 Capacity ask for PoC (8 weeks, 2 planes, gold + silver)

| Tier | Buckets | Block growth/day/plane | Compacted+downsampled retention growth (8w) | Provisioned ask (with 50% headroom) |
| --- | --- | --- | --- | --- |
| Gold | 2 (one per plane) | ~12 GB | ~1.0 TB | **1.5 TB** |
| Silver | 2 (one per plane) | ~33 GB | ~2.7 TB | **4.0 TB** |
| **Total** | **4 buckets** | **~45 GB/day/plane** | **~3.7 TB** | **~5.5 TB** |

### 6.2 Object-count sizing (the part people forget)

Thanos generates **lots of small objects**. StorageGRID's listing perf depends on objects-per-prefix, not bytes.

- Per 2h block: ~6 files (index, meta.json, chunks/000001 …) × ~tenants writing in window.
- PoC: ~20 tenants × 12 blocks/day × 6 files = ~1,440 new objects/day/plane = ~80k objects/plane over 8 weeks.
- **Action:** ask StorageGRID team to confirm `LIST` latency at 100k objects per prefix is < 1 s P95. This is the throttle point that bites at full scale.

### 6.3 IOPS / throughput ask
- Compactor PUT/GET burst: ~50–100 MB/s sustained during compaction windows.
- Store Gateway GET: cache-shielded; expect ~10–30 MB/s steady at PoC scale.
- Ask StorageGRID for **300 MB/s sustained throughput per plane endpoint**, **500 MB/s burst**. Cheap headroom now, painful to renegotiate later.

### 6.4 IAM ask
- One service account per bucket (4 total).
- Read-only role for Store Gateway / Querier; read-write for Receive + Compactor.
- mTLS endpoint per plane (not shared) — even though same physical StorageGRID, different endpoint cert simplifies revocation.

---

## 7. Network sizing

### 7.1 Cluster → Receive (remote_write)
- Per cluster: ~400 kB/s steady at 1.5M series / 250k samples/s baseline.
- 20 clusters split across 2 planes: **~4 MB/s per plane**, peak ~10 MB/s (label churn, restarts).
- Provision **100 Mbps minimum, 1 Gbps recommended** per plane MPLS endpoint for PoC. Production will need 1 Gbps per plane minimum.

### 7.2 Global Querier ↔ plane Queriers
- Cross-DC fan-out only on SRE queries (low QPS).
- Expect single-digit MB/s sustained; 100 Mbps is plenty for PoC.

### 7.3 Receive ↔ StorageGRID
- ~50 MB/s sustained per plane during compaction windows.
- Plane should be in the same DC as its StorageGRID endpoint — **hard requirement**, validate before PoC.

---

## 8. PoC test plan & success criteria

### 8.1 Measurements to capture (the actual deliverable of Phase 0)

| Measurement | Target | How |
| --- | --- | --- |
| Receive CPU / mem / pod under steady state | < 60% of request | Self-monitor stack |
| Receive samples-per-core | Baseline number | Used to size 700-cluster Receive |
| Active series memory cost (bytes/series) | Baseline number | Replaces my 3 KB/series assumption |
| 2h block size on disk (compressed) | Baseline number | Storage projection |
| Compactor wall time per compaction cycle | < 1h | Critical: compaction must keep up with ingest |
| Compactor peak memory | < 80% of request | Tunes Phase 1 sizing |
| Store Gateway P95 first-query latency (cold cache) | < 5s for 7d query | |
| Store Gateway P95 query latency (warm cache) | < 1s for 1h query | |
| Querier P95 instant query (1h) | < 2s | Matches PRD G3 |
| Querier P95 range query (7d, 1-step-per-min) | < 10s | Matches PRD G3 |
| Memcached hit ratio (chunks) | > 80% steady state | Tunes cache budget |
| StorageGRID `LIST` latency P95 | < 1s | Throttle point at scale |
| StorageGRID `PUT` latency P95 | < 500ms | Receive flush behavior |
| Remote_write success rate | > 99.99% | Edge SLI |
| mTLS rotation roundtrip | Zero ingest gap | cert-manager + Receive cert reload |

### 8.2 Failure scenarios to exercise (chaos)
1. Kill one Receive pod → verify hashring rebalance < 5 min, no data loss (WAL replay).
2. Kill two Receive pods simultaneously → verify quorum still met (RF=3, quorum=2).
3. Halt Compactor → verify alert fires; verify safe restart procedure.
4. StorageGRID endpoint slowdown (inject latency) → verify Receive WAL absorbs without OOM.
5. Cert near-expiry → verify auto-rotation under load.
6. Noisy-neighbor cardinality bomb → verify hard quota rejects writes with 429; other tenants unaffected.
7. Network partition between cluster and plane Receive → verify edge Prom WAL holds 2h, then catches up.
8. Plane Querier total outage → verify global Querier reports partial results, not silent data loss.

### 8.3 Go/no-go criteria for Phase 1
- All eight failure scenarios handled within runbook.
- All §8.1 measurements within 2× of target (allows for tuning headroom).
- StorageGRID team signs off on full-scale projections derived from PoC.
- At least 2 of the 20 PoC clusters are gold-tier with local Alertmanager fallback validated.
- Onboarding a new cluster end-to-end via Flux takes < 30 min, demonstrated 3 times.

---

## 9. Extrapolation to 700 clusters

Linear projection from PoC measurements. Where the projection is **superlinear**, called out explicitly.

| Dimension | PoC | 700-cluster projection | Linearity |
| --- | --- | --- | --- |
| Active series | 30 M | 1.05 B | Linear |
| Receive pods (across 4 planes) | 12 | ~420 | Linear |
| Compactor processes | 4 | 9–12 | **Sublinear** — bucket count grows with tier × plane, not cluster count |
| StorageGRID capacity (13mo retention) | ~6 TB | ~1.5–2 PB | Linear in series + retention |
| Memcached memory (per plane) | 72 GB | ~700 GB / plane | Linear-ish; depends on hot-set ratio |
| Cross-plane query fan-out cost | trivial | **superlinear in plane count** | Reason to keep planes ≤ 4 |
| Hashring rebalance time | seconds | minutes | **Superlinear** — needs operator-driven gradual rebalance at scale |
| mTLS cert ops | 20 certs | 700 certs | Linear; needs cert-manager + monitoring |

> **Big watchouts these numbers don't capture:** label-set churn during rolling deploys can spike series count 2–5× transiently; cardinality bombs are not theoretical; StorageGRID listing performance is the most likely silent killer.

---

## 10. Infra hardware request (the bottom line)

Per plane (× 2 planes for PoC):

- **3 worker nodes**, 48 cores / 256 GB RAM / 4 TB local NVMe each, dedicated to Thanos data plane.
- 1 GB/s sustained MPLS endpoint to in-DC StorageGRID.
- StorageGRID buckets: 2 per plane (gold + silver), 5.5 TB provisioned per plane, 300 MB/s sustained.
- Network: 1 Gbps to cluster fleet, 100 Mbps to global Querier.

For the global tier:

- **2 worker nodes**, 16 cores / 64 GB RAM / 200 GB SSD each, in a tertiary location (or shared cluster ops infra).

For the edge (no central ask, but infra capacity teams should know):

- 40 Prom pods across 20 clusters, ~200 cores / ~600 GB RAM / ~3 TB SSD pulled from the existing cluster pools.

**Total central PoC ask:** 8 nodes, ~32 TB local NVMe/SSD, 11 TB StorageGRID, 2 × 1 Gbps MPLS endpoints, 4 IAM-scoped buckets.

---

## 11. Risks specific to PoC

1. **The 20 clusters chosen don't represent the long tail.** If real prod has a few clusters at 10M series, our Receive sizing is wrong by 3×. Mitigation: include at least one cluster known to be on the cardinality high end.
2. **StorageGRID `LIST` throttling not exposed at PoC scale.** Won't bite until ~10M objects per prefix. Mitigation: load test StorageGRID separately, don't rely on PoC to surface this.
3. **mTLS cert rotation under load is rarely exercised in PoCs.** Mitigation: force a rotation in week 6 as a planned test, not a side effect.
4. **Memcached eviction storms** when working set exceeds cache. PoC may never see this if cache is over-provisioned relative to scale. Mitigation: deliberately under-size memcached for the last 2 weeks of PoC and measure degradation.
5. **Compactor halts** mid-PoC, blocking compaction. Mitigation: runbook required before week 2; don't enter the PoC without it.
6. **Edge `remote_write` queue tuning is per-cluster.** Default config will drop samples under burst. Mitigation: ship a tuned default in the onboarding bundle and validate on the largest-prod PoC cluster.

---

## 12. Out of scope for Phase 0 (explicit)

- Bronze tier (added Phase 2).
- Chargeback metering pipeline (added Phase 1+).
- DR drill (added Phase 2).
- Cross-region failover testing (Phase 3).
- Native histogram migration of legacy exporters (parallel workstream).
- Logs / traces integration (separate workstream).

---

*End of Phase 0 sizing v0.1. Every number in this document is a hypothesis. The PoC's deliverable is to replace these with measurements.*
