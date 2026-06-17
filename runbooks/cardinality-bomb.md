# Runbook — Cardinality Bomb Response

**Severity:** SEV2 default if quota is holding. **SEV1** if a Receive pod is OOMing, an edge Prometheus is OOMing in a gold cluster, or > 1 tenant is affected by collateral damage.
**On-call owner:** Observability SRE squad (platform side) + tenant on-call (application side). **This is a joint incident.**
**Last updated:** 2026-06-16
**Companion docs:** `prd.md` §5.3 (defense in depth); `phase0-poc-sizing.md` §8.2 (chaos scenario 6); `runbooks/receive-hashring-rebalance.md` §9.1.

---

## 0. TL;DR (read this first, every time)

1. **A cardinality bomb is an application bug, not a platform bug.** The platform's job is to contain blast radius; the fix is in the tenant's code.
2. **Don't raise the tenant's quota to "make the 429s stop."** That makes you complicit in the outage. The quota is doing its job.
3. **Edge Prometheus dies first.** A tenant emitting 10M series will OOM their local Prometheus before Receive sees the impact. Check edge before assuming Receive is the victim.
4. **Containment > root cause.** Apply an edge drop rule for the offending metric *before* you finish diagnosing why. The metric is on fire; turn off the gas first.
5. **Never silently drop data without telling the tenant.** Even an emergency edge drop must be paired with a tenant ticket and a sunset date.

---

## 1. Scope — what counts as a cardinality bomb

A sudden or sustained spike in active series for a single tenant that puts the platform — or the tenant's own Prometheus — under memory pressure.

| Pattern | Example | Likely class |
| --- | --- | --- |
| Spike on deploy | New release ships a metric labeled by `user_id` | **Spike** (most common) |
| Slow leak | Counter labeled by `request_path` with embedded UUIDs | **Leak** |
| Churn | Label value includes a timestamp; series count "stable" but head churns every scrape | **Churn** |
| Per-request | `trace_id` or `session_id` as a label | **Per-request** |
| Third-party | Service mesh, sidecar, kube-state with a high-cardinality default | **Exporter default** |

**Not a cardinality bomb** (these have different runbooks):
- Receive OOM with stable head-series → Receive sizing / hashring (`receive-hashring-rebalance.md` §9.1).
- Compactor OOM with stable bucket → `compactor-halt.md` §4.5.
- Query OOM → query-quota runbook (TBD).

---

## 2. Detection — alerts that page this runbook

| Alert | Condition | Severity |
| --- | --- | --- |
| `TenantSeriesQuotaApproaching` | `thanos_receive_head_series{tenant="X"} > 0.85 * quota` for 15m | SEV3 (tenant ticket) |
| `TenantSeriesQuotaExceeded` | Receive returning 429 for tenant for 5m | SEV2 |
| `TenantSeriesGrowthSpike` | `delta(thanos_receive_head_series{tenant="X"}[15m]) > 100k` | SEV2 |
| `ReceiveMemoryHigh` (correlated) | Receive pod > 80% mem limit | SEV2 → SEV1 if multiple pods |
| `EdgePrometheusOOM` (correlated) | Prom pod restart in a gold cluster + head_series spike | **SEV1** |
| `MultipleTenantsImpacted` | ≥ 2 tenants on same Receive pod showing growth spike | **SEV1** (noisy-neighbor blast radius) |

Look at **the tenant label**. Every action below is scoped to one `tenant=<id>` and one `cluster=<id>`. Never act on "the platform" — always on the offending source.

---

## 3. Triage — first 10 minutes

### 3.1 Identify the offending tenant

If the alert already names a tenant, skip to §3.2. Otherwise:

```promql
# Top 10 tenants by current head series
topk(10, sum by (tenant) (thanos_receive_head_series))

# Top 10 tenants by growth rate (last 15 min)
topk(10, delta(sum by (tenant) (thanos_receive_head_series)[15m:]))
```

### 3.2 Identify the offending metric + label

Two paths depending on whether edge Prom is still alive.

**Path A — edge Prom alive (preferred, more accurate):**

```bash
# Find the cluster sending the offending tenant. Then on that cluster's Prometheus:
kubectl -n monitoring exec prometheus-0 -- \
  wget -qO- localhost:9090/api/v1/status/tsdb | jq '.data.seriesCountByMetricName' | head -20

# Top label values by series
kubectl -n monitoring exec prometheus-0 -- \
  wget -qO- localhost:9090/api/v1/status/tsdb | jq '.data.seriesCountByLabelValuePair' | head -20
```

The Prom TSDB status endpoint gives you the offending `__name__` and likely the bad label in one shot.

**Path B — edge Prom is OOMing (can't query it):**

Query the same data on the Receive side:

```promql
# Series count by metric name for the tenant (last 5 min)
topk(20, count by (__name__) ({tenant="<id>"}))

# Labels with the most distinct values for the suspected metric
# (Run from a Querier with raw-data access — this is an SRE-only query.)
count by (label_name) (
  count by (label_name, label_value) (
    {__name__="<suspected_metric>",tenant="<id>"}
  )
)
```

> **Path B is expensive on a struggling platform.** Run it once, not in a loop.

### 3.3 Classify the bomb

| Signal | Class | Implication |
| --- | --- | --- |
| Started within 10 min of a tenant deploy | **Spike** | Fastest fix = tenant rollback |
| Linear growth over hours/days | **Leak** | No quick tenant fix; edge drop is required |
| Head series flat but `prometheus_tsdb_head_chunks_created_total` rate elevated | **Churn** | Hardest to detect; check label values for timestamps/UUIDs |
| Series count ~= request count over the same window | **Per-request** | Almost certainly `trace_id`/`user_id`/`request_id` in labels |
| Same metric on multiple tenants spiking together | **Exporter default** | Third-party chart or operator upgrade — check release notes |

### 3.4 Assess defense state — is the quota holding?

This is the single most important question. It determines whether this is a tenant incident or a platform incident.

```promql
# Quota enforcement working?
sum by (tenant) (rate(thanos_receive_write_samples_failed_total{reason="exceeded_quota"}[5m]))

# Receive memory healthy?
max by (pod) (container_memory_usage_bytes{namespace="thanos",pod=~"thanos-receive-.*"}) /
  max by (pod) (container_spec_memory_limit_bytes{namespace="thanos",pod=~"thanos-receive-.*"})
```

| Quota rejecting? | Receive mem | Edge Prom | Classification |
| --- | --- | --- | --- |
| Yes | < 70% | Healthy | **§4.1 — tenant-only incident (SEV2)** |
| Yes | < 70% | Crashlooping | **§4.2 — edge OOM (SEV1 if gold)** |
| No | rising | Either | **§4.3 — platform at risk (SEV1)** |
| Yes | > 80% on multiple pods | Either | **§4.4 — collateral (SEV1)** |

---

## 4. Mitigation by scenario

### 4.1 Quota holding, edge healthy (tenant-only)

The defense in depth is working as designed. The platform is safe; the tenant's metric writes are being rejected with 429.

1. **Open a P2 ticket on the tenant on-call.** Provide:
   - Offending metric name + suspected label (from §3.2).
   - Series count vs quota.
   - Suggested fix patterns (drop label, switch to native histogram, add to allow-list of expected high-cardinality metrics if legitimate).
2. **Do not raise the quota.** If the tenant claims the spike is legitimate, the quota raise goes through change control with sign-off — never as an in-incident mitigation.
3. Monitor for escalation to §4.2 (edge OOM) — the rejected writes back up in edge Prom's `remote_write` queue, and if the queue fills, edge Prom OOMs even though Receive is fine.
4. Close once tenant deploys a fix and series count returns to baseline.

### 4.2 Edge Prom OOMing (gold tier SEV1)

**This is the most common SEV1 path** for cardinality bombs: the tenant's own Prometheus dies, taking local alerting fallback with it. Platform looks fine on dashboards because Receive sees less data, not more.

1. **Page tenant on-call as SEV1.** Their cluster is now without local alerting (gold tier promise).
2. **Apply emergency edge drop on the offending metric** (§5.1). This is faster than waiting for tenant rollback.
3. **Do not** raise edge Prom memory limit as a fix. The bomb just refills the new limit; you're paying for the bug.
4. Confirm edge Prom recovers (head_series drops back, no further restarts) within 15 min of the drop rule landing.
5. Tenant deploys the proper fix; remove the edge drop after sunset date (§5.1.3).

### 4.3 Quota leaking, platform at risk (SEV1)

The quota is **not** rejecting writes that it should. This is a platform bug on top of an application bug.

1. **Page platform L3 and incident commander.**
2. Confirm: is the tenant identifier on the writes correct? A common cause is a mislabeled cluster — writes arrive without a tenant header or with `tenant=unknown`, bypassing the per-tenant quota.

```promql
# Writes to the "unknown" or empty tenant bucket
sum by (tenant) (rate(thanos_receive_write_samples_total[5m]))
# If you see significant traffic on tenant="" or tenant="unknown", that's the bypass.
```

3. **Apply emergency tenant-level rate limit at the ingress** (§5.2) while L3 debugs the quota path.
4. If quota path is broken, treat the platform incident separately; tenant remediation continues in parallel via §4.1 / §4.2.

### 4.4 Collateral damage — multiple tenants affected (SEV1)

One tenant's bomb is taking down Receive pods that other tenants share.

1. **Page incident commander.**
2. Identify which Receive pods are affected and which tenants share those pods (consistent hash gives you both lookups).
3. **The offending tenant must be cut off, not throttled.** Apply a hard ingress-level drop on that tenant's `THANOS-TENANT` header at the Receive ingress until the bomb is contained.

```yaml
# Emergency ingress rule (commit to git after applying)
- match:
    headers:
      THANOS-TENANT: "<offending-tenant-id>"
  reject:
    code: 503
    message: "Tenant temporarily isolated - INC-XXXX"
```

4. **This is the only case where it's acceptable to drop a tenant's data without prior tenant comms.** The justification is collateral damage to other tenants. Notify the tenant within 5 min of applying the drop.
5. Restore tenant ingestion once the bomb is contained at the source.
6. Post-incident: this scenario is the strongest signal that the affected tenants should be split across hashring partitions, or the offender promoted/demoted to a dedicated partition.

---

## 5. Containment toolkit

### 5.1 Edge drop rule (preferred — most surgical)

Drops the offending metric or label at the **edge Prometheus** before it enters `remote_write`. Fastest path to relief.

#### 5.1.1 Drop a specific high-cardinality label

```yaml
# In the cluster's Prometheus scrape config (or remote_write write_relabel_configs)
write_relabel_configs:
  - source_labels: [__name__, user_id]
    regex: 'http_requests_total;.+'
    action: labeldrop
    target_label: user_id
```

#### 5.1.2 Drop the metric entirely (last resort)

```yaml
write_relabel_configs:
  - source_labels: [__name__]
    regex: 'app_users_active_by_id'
    action: drop
```

#### 5.1.3 Required: sunset date

Every emergency drop ships with:
- A **ticket reference** in the config comment (`# INC-XXXX, expires 2026-07-15`).
- A **calendar reminder** to remove it on the expiry date.
- An entry in `/runbooks/active-drops.md` (TODO: create this registry).

> An "emergency drop" that's been in production for 6 months is a hidden data-loss bug. Don't let drops outlive the incident.

#### 5.1.4 Apply via the onboarding bundle

```bash
# Drops are shipped via Flux as a per-cluster HelmRelease values override.
# Commit the override to git first, then Flux reconciles.
# Direct kubectl apply is forbidden — drops must be in source control.
```

### 5.2 Receive-side tenant rate limit (when edge access is unavailable)

If the tenant's edge config can't be modified quickly (e.g., the cluster team is unreachable), apply a tenant-level rate limit at Receive.

```bash
# Tenant rate limit ConfigMap
kubectl -n thanos edit cm thanos-receive-limits-${PLANE}-${TIER}
# Add or modify:
# tenants:
#   <tenant-id>:
#     head_series_limit: <current_quota>  # do NOT change
#     ingestion_rate_limit: <current * 0.5>  # halve to slow the bomb
```

This is **slower than the bomb** but buys time. It's a containment measure, not a fix.

### 5.3 Mark recently-written bad blocks no-compact

If the bomb ran for more than 2h, bad blocks are already in object storage. Compactor will struggle on them.

```bash
# Identify blocks containing the bad tenant + window
thanos tools bucket inspect --objstore.config-file=... | grep "tenant=<id>"

# Mark them no-compact (Compactor skips; Store Gateway still serves)
thanos tools bucket mark --marker=no-compact-mark.json --id=<BLOCK_ULID> \
  --details="cardinality bomb INC-XXXX, expire 2026-12-15"
```

The bad series will age out of query results as the retention window passes them. Do **not** delete blocks — see `compactor-halt.md` §6.

### 5.4 Promote tenant to dedicated hashring partition (durable fix)

If the tenant is a chronic offender or business-critical enough that collateral isolation matters, promote them to a dedicated partition per `receive-hashring-rebalance.md` §8.

This is a **planned change**, not an in-incident action. File the request post-incident.

---

## 6. Tenant communication

### 6.1 Initial contact (within 10 min of detection)

```
Tenant: <team>
Incident: Cardinality spike on tenant <id>, metric <name>
Detected: <UTC>
Current state: <quota rejecting | edge Prom OOMing | platform at risk>
Suspected cause: <metric/label from §3.2>
Action requested:
  1. Confirm recent deploy or config change to <service>.
  2. If recent deploy, consider rollback while we contain at the edge.
  3. Acknowledge so we can coordinate.
Platform action: <none | applying edge drop on <metric> | rate-limiting tenant ingress>
Next update: <time>
```

### 6.2 Applying an emergency drop without tenant ack (only §4.4)

```
Tenant: <team>
URGENT: Tenant <id> temporarily isolated from observability ingest due to
collateral impact on other tenants.
Incident: INC-XXXX
Cause: Cardinality spike on metric <name> exceeded platform safety thresholds.
Restoration: Will re-enable ingest within 1h after spike contained at source.
Required from you: Identify and patch the source.
```

This message must go to tenant on-call within 5 min of the isolation action.

---

## 7. Cleanup checklist

Per incident, all of the following before close:

- [ ] Tenant has deployed a code fix (label dropped at source).
- [ ] `thanos_receive_head_series` for the tenant returned to within 20% of pre-incident baseline.
- [ ] All emergency edge drops have a ticket + sunset date in `active-drops.md`.
- [ ] Any Receive rate limits (§5.2) reverted.
- [ ] Any ingress isolation (§4.4) reverted.
- [ ] Bad blocks marked no-compact (§5.3) — recorded in incident ticket with ULIDs and expiry.
- [ ] Compactor status checked (`compactor-halt.md` §3.1) — bomb may have caused a halt.
- [ ] Edge Prometheus stable for ≥ 1h with no further OOMs.

---

## 8. Hard rules — never do these

1. **Never raise a tenant's series quota during an incident as a mitigation.** Quota raises go through change control, with sign-off, never in-incident.
2. **Never silently drop tenant data.** Every drop has a ticket, an expiry, and a tenant notification.
3. **Never apply an edge drop directly with kubectl.** All drops go through git (Flux-managed). The drop registry is the source of truth.
4. **Never delete blocks containing bad series.** Mark no-compact; let retention handle it. Deletion is irreversible.
5. **Never raise Receive memory limits as a fix for a tenant cardinality bomb.** That treats the symptom; the bomb will refill the larger limit.
6. **Never raise edge Prometheus memory limits to "absorb" a bomb.** Same reason. The bomb is unbounded.
7. **Never isolate a tenant without tenant comms inside 5 min.** §4.4 is the only path where action precedes comms; comms are still required immediately after.
8. **Never blame the platform's defense for a tenant outage.** The quota fired because the application emitted bad data. Reinforce this in comms; don't let tenant teams habituate to expecting raised quotas.
9. **Never close a cardinality incident with an emergency drop still in place beyond 14 days** without an L3 review of the active-drops registry.

---

## 9. Tools cheat sheet

```bash
# Identify offending metric on edge Prom (preferred)
kubectl -n monitoring exec prometheus-0 -- \
  wget -qO- localhost:9090/api/v1/status/tsdb | jq '.data | {seriesCountByMetricName, seriesCountByLabelValuePair, labelValueCountByLabelName}'

# Per-tenant series on Receive
# (Querier PromQL)
topk(20, sum by (tenant, __name__) (thanos_receive_head_series))

# Per-pod Receive memory pressure
# (Querier PromQL)
max by (pod) (container_memory_usage_bytes{namespace="thanos",pod=~"thanos-receive-.*"} /
              container_spec_memory_limit_bytes{namespace="thanos",pod=~"thanos-receive-.*"})

# Quota rejections by tenant
sum by (tenant) (rate(thanos_receive_write_samples_failed_total{reason="exceeded_quota"}[5m]))

# Block marking (after bomb is contained)
thanos tools bucket mark --marker=no-compact-mark.json --id=<ULID> \
  --details="cardinality bomb INC-XXXX, expire <date>" \
  --objstore.config-file=/etc/thanos/objstore.yaml

# Mark a block range (helper script, not in Thanos directly)
# Wrap in a script that iterates over ULIDs from inspect output.
```

---

## 10. Escalation

**Escalate to L3 (observability platform lead) if:**
- Quota path is not rejecting writes it should (§4.3).
- Multiple tenants are impacted (§4.4).
- The platform's defense-in-depth has a hole (one of the three layers is broken or absent on this tenant's path).
- An emergency drop is still required after 14 days.

**Escalate to incident commander (SEV1) if:**
- Edge Prom OOM in a gold-tier cluster (local alerting fallback lost).
- ≥ 2 Receive pods at > 80% memory due to one tenant's spike.
- ≥ 2 tenants impacted via shared infrastructure.
- Quota path is bypassed (writes accepted that should be rejected).

**Joint paging:**
- Always page tenant on-call alongside SRE for any cardinality bomb. This is a joint incident.

---

## 11. Post-incident

Required artifacts:

- Offending metric + label identified.
- TSDB status output from §3.2 (the smoking gun).
- Sequence: deploy time → spike time → detection time → mitigation time.
- All ULIDs of blocks marked no-compact (§5.3).
- All emergency drop rules with their sunset dates.

Required follow-ups:

- **Tenant:** application-side fix deployed and verified.
- **Platform:**
  - If `tenant=""` writes were involved: fix the cluster's tenant-injection config; audit other clusters for the same misconfig.
  - If quota threshold was wrong (too high to catch in time): review thresholds for similar tenants.
  - If a common third-party exporter was the source: add to the standard onboarding-bundle drop list.
  - If collateral damage hit other tenants (§4.4): file a planned partition split per `receive-hashring-rebalance.md` §8.
- **Pattern detection:** check whether the same metric/label pattern has appeared in other tenants in the last 90 days. If yes, propose a platform-wide drop list update.

---

## 12. Known footguns specific to our deployment

- **Greenfield + native histograms (PRD §10.2):** when teams DO migrate to native histograms, the migration itself can spike series temporarily as both classic + native are emitted side-by-side. This is expected. Don't treat the migration as a bomb; confirm with the tenant's release calendar before applying drops.
- **`tenant=""` writes are silent bypasses.** Our quota enforcement is per-tenant. A misconfigured cluster sending writes without the `THANOS-TENANT` header gets bucketed into the empty tenant and bypasses *all* per-tenant quotas. Always check for empty/unknown tenant traffic in §4.3.
- **Edge drop rules are per-cluster, not per-tenant.** A tenant running on multiple clusters needs the drop applied to each. The onboarding bundle's Helm values can target by cluster label group; use that, not 50 individual PRs.
- **Compactor will fail on bad blocks** if the bomb's series count makes a block too big for Compactor memory (`compactor-halt.md` §4.5). Mark no-compact proactively when you know the bad window — don't wait for the Compactor to halt.
- **Bronze-tier tenants share Receive pods more aggressively** (PRD §5.4). A bronze bomb is more likely to cause §4.4 collateral. Bronze tenants get less benefit of the doubt; consider tighter quotas for bronze by default.
- **Native histograms reduce but don't eliminate the risk.** A misconfigured `Histogram` in code can still emit per-request labels alongside the histogram. Don't assume "we mandated native histograms" means "no more cardinality bombs."

---

*End of runbook v0.1. Cardinality bombs are the #1 platform-killer in Thanos at scale; this runbook lives or dies on whether it's used in real incidents.*
