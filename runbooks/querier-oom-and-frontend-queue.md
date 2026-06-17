# Runbook — Querier OOM & Query Frontend Queue Saturation

**Severity:** SEV2 default. **SEV1** if (a) Ruler alert evaluation is failing because of the read-path outage, (b) multiple tenants are blocked, or (c) the platform's own meta-monitoring is degraded.
**On-call owner:** Observability SRE squad. Tenant on-call engaged if the source is a tenant's dashboard or query.
**Last updated:** 2026-06-16
**Companion docs:** `prd.md` §7 (query path); `phase0-poc-sizing.md` §3.3, §3.4, §3.7 (Querier / QFE / Memcached sizing).

---

## 0. TL;DR (read this first, every time)

1. **These two failures travel together.** A bad query OOMs a Querier → effective capacity drops → Frontend queue backs up → backlogged queries pile onto remaining Queriers → cascade. Treat them as one runbook.
2. **Find the offending query first.** Almost every read-path incident is one query (or one dashboard panel) doing 90% of the damage. Scale-up before identification just gives the bomb more room.
3. **Do not raise Querier memory limits as a first-line fix.** The bad query refills the new limit. Identify, kill, then size.
4. **Do not raise per-query timeouts to "let it finish."** The long query is what's killing you. Lower the cap; let the offender fail fast and surface to its owner.
5. **Cache is not a fix for a query bomb.** A cardinality-explosive query has no useful cache hit; flushing memcached during an incident usually makes things worse.

---

## 1. Scope — when this runbook applies

Read-path saturation events:

| Symptom | Class | Where it lives |
| --- | --- | --- |
| Querier pod OOMKilled / CrashLoopBackOff | Querier OOM | §4.A |
| QFE queue depth > threshold; query latency rising | Frontend queue saturation | §4.B |
| Both at once (the common case) | Cascade | §4.C |
| Slow queries without OOM and without queueing | Cold-cache / Store Gateway hot read | Out of scope — see store-gateway runbook (TBD) |
| Tenant queries returning 401/403 | AuthZ — see tenant-auth runbook (TBD) | Out of scope |
| Receive-side ingest issues | Write path | `receive-hashring-rebalance.md` |

Every action below is scoped to **one plane** (per PRD §4.2). Multi-plane symptoms = multi-plane incident, treat each separately.

---

## 2. Background — how Querier and QFE interact

```
client → Grafana → QFE → Querier(s) → { Receive (hot ≤2h), Store Gateway (cold), Ruler (rules) }
                    ↓
                memcached (index/chunks/results)
```

- **QFE responsibilities:** time-range splitting (24h chunks), results cache, retries, queue, per-tenant limits.
- **Querier responsibilities:** PromQL evaluation, fan-out, dedup of HA replicas, response merge.
- **Stateless tier:** both QFE and Querier are stateless; HPA scales them. The cost of bringing up a new replica is small but non-zero (~30s cold-start, no warm cache).

**Why one bad query hurts a lot:**
- PromQL evaluation is memory-hungry. A `sum by (pod)` over 50M series materializes ~50M float64s.
- Querier fans out to ALL Store Gateway shards for a long-time query. One Querier can saturate the read budget of the whole plane.
- QFE's results cache key includes the full query string. Slightly-different queries (a different `step`) miss cache and hit Querier fresh.

---

## 3. Detection — alerts that page this runbook

| Alert | Condition | Severity |
| --- | --- | --- |
| `ThanosQuerierOOM` | Querier pod OOMKilled in last 10m | SEV2 |
| `ThanosQuerierCrashLoop` | ≥ 2 restarts in 30m on one Querier pod | SEV2 |
| `ThanosQuerierMemoryHigh` | Any Querier > 80% mem limit for 10m | SEV2 (early warning) |
| `ThanosQFEQueueLong` | QFE queue depth > 200 for 5m | SEV2 |
| `ThanosQFEQueueDuration` | P95 queue wait > 5s for 5m | SEV2 |
| `ThanosQueryLatencyDegraded` | P95 instant query > 5s (PRD G3: 2s) for 10m | SEV2 |
| `ThanosQueryErrorRate` | 5xx rate on `/api/v1/query*` > 1% for 5m | SEV2 |
| `ThanosRulerEvalFailing` (correlated) | Ruler rule_evaluation_failures > 0 for 5m | **SEV1** — alerts not firing |
| `MultipleQuerierPodsOOM` | ≥ 2 Querier pods OOMed within 5m | **SEV1** — cascade |

Look at the **plane label**. Every action is scoped to one plane.

---

## 4. Triage — first 10 minutes

### 4.0 Common opening (do these regardless of class)

```bash
PLANE=poc-eu1

# Querier health snapshot
kubectl -n thanos get pods -l app=thanos-querier,plane=${PLANE} -o wide

# QFE health snapshot
kubectl -n thanos get pods -l app=thanos-query-frontend,plane=${PLANE} -o wide

# Memory usage right now (Querier)
kubectl -n thanos top pods -l app=thanos-querier,plane=${PLANE}

# Queue depth right now (QFE)
kubectl -n thanos exec deploy/thanos-query-frontend-${PLANE} -- \
  curl -s localhost:10902/metrics | grep -E 'query_frontend_queue_length|query_frontend_queue_duration'
```

### 4.A Class: Querier OOM

Run the following PromQL on the meta-monitoring stack (NOT the affected plane — it may be sick):

```promql
# Top in-flight query counts per pod (just before the OOM)
sum by (pod) (thanos_query_concurrent_gate_queries_in_flight{plane="poc-eu1"})

# Long-running queries P99 (catches the slow burner)
histogram_quantile(0.99,
  sum by (le) (rate(prometheus_engine_query_duration_seconds_bucket{job="thanos-querier",plane="poc-eu1"}[5m])))

# Range query step / span (catches subquery bombs)
histogram_quantile(0.99,
  sum by (le) (rate(thanos_query_range_step_size_seconds_bucket{plane="poc-eu1"}[5m])))
```

**Identify the offending query** — three paths:

1. **Querier logs** (preferred, has the query string):
   ```bash
   kubectl -n thanos logs <oomed-querier-pod> --previous --tail=2000 \
     | grep -E 'msg="query.*duration|msg="aborted"|level=warn' \
     | head -50
   ```
   Look for queries with `duration_seconds > 30` or `peak_samples > 5e7`.

2. **QFE access logs** (correlates client → query):
   ```bash
   kubectl -n thanos logs deploy/thanos-query-frontend-${PLANE} --tail=500 \
     | grep -E 'POST /api/v1/query'
   ```
   Match by timestamp window around the OOM.

3. **`/debug/pprof/heap` on a live Querier** (if one is still up):
   ```bash
   kubectl -n thanos port-forward <healthy-querier> 10902 &
   curl http://localhost:10902/debug/pprof/heap > /tmp/heap.pb.gz
   go tool pprof -top /tmp/heap.pb.gz | head -30
   ```
   Look for unusually large allocations in PromQL evaluation paths.

**Classify the bomb:**

| Signature | Class | Mitigation |
| --- | --- | --- |
| Range query `[7d:1m]` or longer subquery | **Subquery explosion** | §5.4 per-query step floor |
| Series matcher `{__name__=~".+"}` or `{job=~".*"}` | **Universal matcher** | §5.5 matcher reject at QFE |
| `sum by (pod, container, namespace)` over millions of series | **High-cardinality aggregation** | §5.6 max-series cap |
| Repeat-every-15s pattern from same client | **Dashboard auto-refresh storm** | §5.3 tenant rate limit |
| Once-only, ad-hoc CLI from `kubectl exec` or curl | **Human query** | §5.2 + tap human |
| Originates from Ruler | **Recording rule bomb** | §5.7 rule disable |

### 4.B Class: QFE queue saturation

```promql
# Queue depth + age
max by (pod) (thanos_query_frontend_queue_length{plane="poc-eu1"})
histogram_quantile(0.95,
  sum by (le) (rate(thanos_query_frontend_queue_duration_seconds_bucket{plane="poc-eu1"}[5m])))

# Top tenants by queries-per-second through QFE
topk(10, sum by (tenant) (rate(http_requests_total{job="thanos-query-frontend",code=~"2..|5..",plane="poc-eu1"}[5m])))
```

**Diagnose: is the queue saturated because (a) too much traffic in, or (b) Queriers are too slow to drain?**

```promql
# (a) ingress rate
sum (rate(http_requests_total{job="thanos-query-frontend",plane="poc-eu1"}[5m]))

# (b) Querier drain rate (success+error)
sum (rate(http_requests_total{job="thanos-querier",plane="poc-eu1"}[5m]))
```

| Ingress >> drain | Drain dropped vs. baseline | Diagnosis | Path |
| --- | --- | --- | --- |
| Yes | No | **Traffic burst** | §5.3 tenant rate limit |
| Yes | Yes | **Slow Querier (probably one bad query backing them up)** | §4.A + §5.1 kill |
| No | Yes | **Querier sick** (OOM cascade brewing) | §4.C |
| ~ baseline | ~ baseline, but P95 query latency high | **Store Gateway / cache cold** | Out of scope here |

### 4.C Class: Cascade (both at once)

You'll know it's a cascade when: a Querier OOMs → queue depth jumps → another Querier OOMs within 1–2 min.

**Stop the cascade before identification.** The order is:

1. **Lower QFE's max-concurrent-per-tenant temporarily** (§5.3) — denies the bomb a refill path.
2. **Apply a temporary global max-query-time / max-samples cap at Querier** (§5.6) — denies long queries.
3. *Now* run §4.A identification on the remaining Querier logs.
4. Restore the temporary caps once root cause is killed, **per §7 cleanup**.

This is the only place where blunt instruments come before precision. Cascades cost minutes; precision can cost more.

---

## 5. Mitigation toolkit

### 5.1 Kill the offending query (Querier restart)

When you've identified one query that's currently in flight and it's the only thing on the offending Querier:

```bash
# Find the pod still chewing on it (memory near the limit, queries_in_flight > 0)
kubectl -n thanos delete pod <offending-querier-pod>
```

- Stateless, safe to restart.
- The query returns an error to QFE; QFE may retry (per `--query-range.max-retries-per-request=3` in the bundle).
- **If the bomb is from a periodic source** (dashboard auto-refresh), it will come back. Pair this with §5.3.

### 5.2 Tap the human (ad-hoc query case)

If logs show the query originates from a single user agent (`kubectl exec`, `curl/`, a dev's laptop):

1. Identify the user from access logs (`X-Forwarded-User` OIDC header).
2. Page the user directly. "Your query at HH:MM:SS is OOMing the Querier. Cancel it."
3. If unreachable in 5 min: §5.1 kill.

**Do not** apply a per-tenant rate limit for an individual human-source query. The tenant's automated traffic is unrelated; throttling it hurts the wrong people.

### 5.3 Per-tenant QFE concurrency / rate limit

For tenant-source bursts (dashboards, alert rules, automated reports):

```bash
# Edit per-tenant overrides ConfigMap
kubectl -n thanos edit cm thanos-query-frontend-overrides-${PLANE}
# Set or add:
# tenants:
#   <tenant-id>:
#     max_queries_per_tenant: <current * 0.3>   # 70% reduction
#     max_query_parallelism: 4                   # default 14
```

> **Caveat:** Thanos QFE's per-tenant queueing is less mature than Cortex/Mimir's. Our bundle uses a `prom-label-proxy`-style sidecar in front of QFE to enforce per-tenant limits. If that sidecar is misconfigured, this override has no effect. See §13 footgun.

Apply, watch queue depth fall, wait 5 min. If queue is still saturated, the source isn't this tenant.

### 5.4 Per-query step floor (subquery explosion)

Subqueries `[range:step]` with too-small `step` materialize too many points.

```bash
kubectl -n thanos edit cm thanos-query-frontend-config-${PLANE}
# Set:
# query_range:
#   min_step: 10s    # rejects step < 10s on range queries
```

This is a **breaking config change** — applies globally on the plane. Use as an in-incident shield; revert once the bomb is contained, and propose the change as a planned policy.

### 5.5 Universal-matcher reject at QFE

`{__name__=~".+"}` and similar matchers scan everything. They are almost never legitimate.

QFE has no native matcher reject. Apply at the proxy sidecar (or a temporary middleware):

```yaml
# Sidecar config snippet
reject_query_patterns:
  - 'pattern: ''\{__name__=~"\.\*"\}'''
  - 'pattern: ''\{__name__=~"\.\+"\}'''
  - 'pattern: ''\{job=~"\.\*"\}'''
```

Commit to git (the proxy is Flux-managed). Sunset date applies per §6.

### 5.6 Per-query Querier caps (`max-samples`, `max-series`, timeout)

At the Querier layer:

```bash
kubectl -n thanos edit statefulset thanos-querier-${PLANE}
# Args:
# --query.max-samples=50000000      # default 50M; lower to 20M in-incident
# --query.timeout=2m                 # default 2m; lower to 30s in-incident
# --query.max-concurrent=20          # per pod
```

> **Warning:** lowering `max-samples` will **break** legitimate big-window queries from SRE dashboards. Communicate before applying. Restore promptly.

### 5.7 Disable a runaway recording rule

If §4.A traces back to Ruler:

```bash
# Identify the rule group
kubectl -n thanos exec deploy/thanos-ruler-${PLANE} -- \
  curl -s localhost:10902/api/v1/rules | jq '.data.groups[] | select(.evaluationTime > 30)'

# Disable by removing the rule from the ConfigMap (Git-managed)
# DO NOT edit the live ConfigMap; revert via PR/Flux.
# In a true emergency: scale the Ruler to 0 to stop ALL rules — coordinate with on-call first.
```

**Hard rule:** never edit a rule ConfigMap live. The on-call rotation has caught more than one "fix" that became a bigger incident.

### 5.8 Scale Querier — last, not first

```bash
kubectl -n thanos scale deployment thanos-querier-${PLANE} --replicas=<current+2>
```

- HPA may already be trying. If it isn't catching up, the pod startup is the bottleneck (cold cache).
- **Scaling without containing the bomb gives the bomb more victims.** Always pair with §5.1–§5.7.
- After incident, leave the higher replica count for 24h, then let HPA drain — sudden scale-down can re-trigger the queue if traffic patterns are post-incident-elevated.

### 5.9 Cache management — usually leave it alone

- **Do not flush memcached during a query incident.** A cold cache makes everything worse.
- **Do not raise cache size during an incident.** New memory takes hours to fill usefully.
- The one exception: if memcached itself is OOM-evicting, scale memcached replicas (§3.7 in PoC sizing). This is a planned change; in-incident scaling of cache is a SEV2-trending-SEV1 decision — engage L3.

---

## 6. Per-incident shield removal (cleanup)

Every in-incident change from §5 is temporary. Each must have:

- A ticket reference in the live config comment (`# INC-XXXX, applied 2026-06-16T10:23Z, expires 2026-06-17T10:23Z`).
- An entry in `/runbooks/active-shields.md` (TODO: create — parallel to the active-drops registry from `cardinality-bomb.md`).
- A revert PR opened before the incident is closed (not after).

Default sunset:
- §5.3 tenant rate limit: 24h after tenant fix verified.
- §5.4 step floor / §5.5 matcher reject: same incident; revert at close.
- §5.6 Querier caps: revert as soon as bomb is gone (these break legitimate queries).
- §5.8 extra replicas: 24h, then let HPA drain.

A shield in production for > 7 days without an L3 review is treated as a hidden policy change — review it monthly in operations review.

---

## 7. Tenant communication

### 7.1 Bomb sourced from tenant traffic

```
Tenant: <team>
Incident: Read-path saturation on plane <plane>, traced to tenant <id>
Detected: <UTC>
Suspected query: <query string or dashboard URL>
Platform action: <killed query | applied temporary rate limit | reduced query parallelism>
Required from you:
  1. Identify the dashboard/alert/job submitting <query>.
  2. Fix at source (smaller time range, native histograms, drop high-cardinality grouping).
  3. ETA?
Sunset on platform-side shields: <date>
```

### 7.2 Bomb sourced from SRE / platform-internal

If the bomb came from an SRE dashboard or a platform recording rule:

- **Don't blame a tenant in comms.** The fix is on us.
- File the post-incident on the platform team's backlog with the same `seriesCountByMetricName` evidence.

### 7.3 Read-path degradation visible to tenants

If P95 query latency was degraded:

```
Incident: Query latency degraded on plane <plane>
Window: <start> – <end>
Impact: PromQL P95 latency reached <Xs> (target 2s) for instant queries.
        Alerting via Ruler was <unaffected | delayed by Ys>.
Mitigation: <summary>
Root cause: <one-liner; full RCA in 48h>
```

Tenant-visible if §3 SEV1 conditions were hit. Otherwise internal.

---

## 8. Hard rules — never do these

1. **Never raise Querier memory limit as a first-line fix.** Identify the bomb first; sizing changes come from PoC measurement, not incident reflex.
2. **Never raise `--query.timeout` to "let the query finish."** The long query is the problem.
3. **Never disable per-tenant limits during an incident.** They are part of the defense; in-incident disablement is the path to a SEV1.
4. **Never flush memcached during a query incident.** Cold cache amplifies the problem.
5. **Never live-edit a rule ConfigMap.** All rule changes via Git/Flux.
6. **Never scale Querier without containing the bomb.** Scale-up gives the bomb more victims.
7. **Never close an incident with a §5 shield still in place beyond its sunset date** without L3 review.
8. **Never silently throttle a tenant.** Comms within 10 min of applying any §5.3 limit.
9. **Never tap human-source queries with §5.3 tenant limits.** Page the human (§5.2).
10. **Never apply read-path shields and a Receive hashring change in the same window.** Cross-runbook conflict — see §13.

---

## 9. Tools cheat sheet

```bash
# Querier health
kubectl -n thanos top pods -l app=thanos-querier,plane=<plane>
kubectl -n thanos logs <pod> --previous --tail=2000 | grep -E 'duration_seconds|aborted|peak_samples'
kubectl -n thanos port-forward <pod> 10902 &
curl http://localhost:10902/debug/pprof/heap > /tmp/heap.pb.gz
go tool pprof -top /tmp/heap.pb.gz | head -30
curl http://localhost:10902/metrics | grep -E 'thanos_query_|prometheus_engine_query'

# QFE queue
kubectl -n thanos exec deploy/thanos-query-frontend-<plane> -- \
  curl -s localhost:10902/metrics | grep -E 'queue_length|queue_duration'

# Identify hot tenants
# (Querier PromQL on meta-monitoring)
topk(10, sum by (tenant) (rate(http_requests_total{job="thanos-query-frontend"}[5m])))

# Apply shield (always via Git)
git checkout -b inc-XXXX-shield
# edit overrides ConfigMap in repo, PR, Flux reconciles

# Emergency scale
kubectl -n thanos scale deployment thanos-querier-<plane> --replicas=<N>
kubectl -n thanos scale deployment thanos-query-frontend-<plane> --replicas=<N>
```

---

## 10. Escalation

**Escalate to L3 (observability platform lead) if:**
- The §5.3 tenant rate limit doesn't help (proxy sidecar may be misconfigured — see §13).
- Querier OOMs on two different pods with two different query signatures within one window (suggests platform regression, not one bomb).
- Memcached is OOM-evicting (§5.9 exception).
- Any §5 shield is required for > 24h.

**Escalate to incident commander (SEV1) if:**
- Ruler rule evaluation failing → alerts not firing.
- Meta-monitoring stack degraded → we're flying blind on the platform itself.
- ≥ 2 Querier pods OOM in 5 min (cascade) and the cascade is not yet contained.
- ≥ 2 tenants impacted via the same QFE.
- Read-path P95 degraded for > 15 min.

---

## 11. Post-incident

Required artifacts:

- The query string (with parameters) of the offending PromQL.
- Source identification: tenant + dashboard URL / alert rule / human user.
- Heap profile from `/debug/pprof/heap` if Querier OOMed.
- Timeline: bomb start → QFE queue depth crossed 200 → first OOM → first §5 shield → containment.
- All §5 shields applied with their sunset PRs.

Required follow-ups:

- **Tenant:** dashboard panel / alert rule / job fixed at source. Verify with replay against pre-incident traffic.
- **Platform:**
  - If §5.4 step floor / §5.5 matcher reject was applied: propose as a permanent platform policy (most "in-incident" shields are good defaults).
  - If recording rule was the source: review rule taxonomy — was this rule at the wrong tier (edge vs central per PRD §7.3)?
  - If per-tenant limits were the right defense but weren't tuned right: re-baseline per-tenant defaults.
  - If proxy sidecar was misconfigured (§13): file a defect; it's a silent control plane failure.
- **Detection:** if the alert fired late, propose tighter thresholds. Cascade scenarios need 2-min detection, not 10-min.

---

## 12. Visualization — useful PromQL for dashboards

These belong on the platform self-monitoring dashboard, but they're worth pasting into the incident channel during triage.

```promql
# Queue depth per plane
max by (plane) (thanos_query_frontend_queue_length)

# Query P95 by plane and tenant
histogram_quantile(0.95,
  sum by (plane, tenant, le) (rate(http_request_duration_seconds_bucket{job="thanos-query-frontend"}[5m])))

# Querier in-flight per pod
sum by (plane, pod) (thanos_query_concurrent_gate_queries_in_flight)

# Memcached hit ratio (chunks)
sum by (plane) (rate(memcached_get_hits[5m])) / sum by (plane) (rate(memcached_get_total[5m]))

# Querier OOM rate (across the fleet)
sum by (plane) (changes(kube_pod_container_status_restarts_total{container="thanos-querier",reason="OOMKilled"}[1h]))
```

---

## 13. Known footguns specific to our deployment

- **Thanos QFE per-tenant queueing is thinner than Mimir's.** Our bundle adds a `prom-label-proxy`-style sidecar in front of QFE for per-tenant enforcement (label injection + concurrency caps). If the sidecar is broken, §5.3 overrides silently do nothing. Always verify by tailing the proxy access log alongside the QFE log.
- **Grafana per plane (PRD §12)** means dashboard auto-refresh storms are scoped to one plane — but a global SLO dashboard on the global Querier (PRD §4.4) can hit multiple planes' QFEs simultaneously. The global QFE is SRE-only and lightly loaded; don't assume it's safe.
- **Greenfield + native histograms** (PRD §10.2) change query memory profile. Native-histogram aggregations are much cheaper than classic-histogram bucket sums. If a query bomb hits a tenant mid-migration (both classic + native emitted), memory cost can double transiently. Don't size against the migration window.
- **A `tenant=""` query bypasses per-tenant limits**, mirror of the issue in `cardinality-bomb.md` §12. Audit `X-Tenant`-less queries on the QFE access log.
- **Querier and QFE share K8s nodes with Receive in the PoC sizing** (`receive-hashring-rebalance.md` §17). A Querier OOM can K8s-evict a Receive pod via memory pressure on the node. Production must split read and write tiers onto separate node pools — track as an open work item before Phase 1.
- **Cross-runbook conflict:** never apply §5 read-path shields while `receive-hashring-rebalance.md` §4–§9 procedures are in flight on the same plane. The shields confuse the validation gates in that runbook; the hashring change confuses the source identification here. One at a time, full validation between.

---

*End of runbook v0.1. The single best protection for the read path is a small number of well-tuned per-tenant limits, set in advance — most of §5 is recovery from those limits being missing or wrong.*
