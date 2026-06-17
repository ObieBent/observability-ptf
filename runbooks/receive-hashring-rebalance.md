# Runbook — Thanos Receive Hashring Rebalance

**Severity:** Planned change = CHG-managed, not paged. Unplanned (node loss mid-traffic) = SEV2 default, SEV1 if quorum lost.
**On-call owner:** Observability SRE squad.
**Last updated:** 2026-06-16
**Companion docs:** `prd.md` §4.1, §4.3, §8.2; `phase0-poc-sizing.md` §3.1, §8.2 (chaos scenarios 1–2).

---

## 0. TL;DR (read this first, every time)

1. **A hashring rebalance moves tenant-to-pod ownership.** Done wrong, it drops writes, breaks quorum, or causes split-brain duplicate writes.
2. **Never reduce live replicas below `RF + 1`** (we run RF=3, so absolute floor is 4 healthy pods). The 6-pod PoC sizing gives 2-pod maintenance headroom — use it.
3. **Never roll two hashrings (planes / tiers) simultaneously.** One ring at a time, full validation between.
4. **The hashring ConfigMap is the source of truth.** Pod count and ConfigMap must agree before the rebalance is "done." Pods on stale ConfigMap = split brain.
5. **Edge Prometheus retries absorb short Receive outages** (up to ~2h WAL). A 5-minute rebalance is invisible to tenants if you stay above quorum. A 30-minute one isn't.

---

## 1. Scope — when this runbook applies

This runbook covers any change to the Receive hashring topology:

| Scenario | Planned? | Severity |
| --- | --- | --- |
| Scale out (add Receive pods) | Yes | CHG (§4) |
| Scale in (remove pods) | Yes | CHG (§5) |
| Node replacement (hardware fail, K8s node drain) | Mostly | CHG (§6) |
| Thanos version upgrade (rolling) | Yes | CHG (§7) |
| Move a tenant to a dedicated hashring partition (e.g., promote to gold) | Yes | CHG (§8) |
| Pod OOM / crash loop in production | No | SEV2 (§9) |
| Two+ pods down simultaneously | No | **SEV1 (§9.3)** |
| Cross-AZ network partition | No | SEV2 (§9.4) |

One hashring per plane × per tier (gold/silver/bronze) → at full scale **9–12 distinct hashrings**. Every action below is scoped to one ring; never act on "Receive" without naming the ring.

---

## 2. Background — how our hashring works

- Algorithm: **ketama** (consistent hashing). Tenant ID → Receive pod ownership.
- Replication factor: **RF=3**, write quorum: **2**.
- Hashring config is a **ConfigMap** (`thanos-receive-hashring-<plane>-<tier>`) reconciled by the Thanos Receive operator.
- Each Receive pod loads the ConfigMap at startup and on SIGHUP / reloader sidecar.
- A write arrives at any pod; that pod hashes the tenant ID, forwards to the RF=3 owners, waits for quorum-2 ACKs.
- TSDB head per tenant is held on each of its 3 owner pods. WAL flushes to object storage every 2h.

**Key consequence:** when ownership moves (rebalance), the TSDB head on the *old* owner becomes orphaned. It will still flush to object storage on its next 2h boundary — those blocks are durable. But the *new* owner has no head until samples arrive there. The handoff is sample-by-sample, not state-transfer.

---

## 3. Pre-flight — required before any rebalance

Whether planned or unplanned, run these first. They take 5 minutes.

### 3.1 Confirm current ring state

```bash
PLANE=poc-eu1
TIER=silver

# ConfigMap (source of truth)
kubectl -n thanos get cm thanos-receive-hashring-${PLANE}-${TIER} -o yaml | yq '.data'

# Pods currently running
kubectl -n thanos get pods -l app=thanos-receive,plane=${PLANE},tier=${TIER} -o wide

# Reload status on each pod
for p in $(kubectl -n thanos get pods -l app=thanos-receive,plane=${PLANE},tier=${TIER} -o name); do
  echo "=== $p ==="
  kubectl -n thanos exec $p -- curl -s localhost:10902/metrics | grep thanos_receive_config_last_reload_successful
done
```

All pods must report `thanos_receive_config_last_reload_successful 1`. If any show 0, **stop** — fix the reload before changing the ring.

### 3.2 Confirm quorum is healthy *now*

```bash
# Forward error rate (must be < 0.1%)
kubectl -n thanos exec deploy/thanos-receive-${PLANE}-${TIER} -- curl -s localhost:10902/metrics \
  | grep 'thanos_receive_forward_requests_total{result="error"}'

# Per-pod head series — should be roughly balanced across the ring
for p in $(kubectl -n thanos get pods -l app=thanos-receive,plane=${PLANE},tier=${TIER} -o name); do
  echo "=== $p ==="
  kubectl -n thanos exec $p -- curl -s localhost:10902/metrics \
    | grep -E 'thanos_receive_head_series' | head
done
```

If forward error rate > 0.1% or one pod is carrying > 2× the median head series, **stop and fix the imbalance first** — rebalancing on top of an imbalanced ring amplifies the problem.

### 3.3 Confirm edge `remote_write` retry capacity

```bash
# Spot-check: pick 3 clusters from the affected plane and confirm their remote_write WAL window is ≥ 2h.
# (Our onboarding bundle defaults to this; verify it hasn't been overridden.)
```

If a cluster has a shortened retry window, **its data can be lost during the rebalance.** Either fix the cluster's config first or schedule the rebalance off-peak.

### 3.4 Snapshot

Capture for the change record:

```bash
kubectl -n thanos get cm thanos-receive-hashring-${PLANE}-${TIER} -o yaml > /tmp/hashring-pre-${PLANE}-${TIER}-$(date +%s).yaml
kubectl -n thanos get pods -l app=thanos-receive,plane=${PLANE},tier=${TIER} -o yaml > /tmp/pods-pre-${PLANE}-${TIER}-$(date +%s).yaml
```

This is the rollback artifact for §10.

---

## 4. Procedure — Scale out (add pods)

**When to use:** ingest rate or head-series memory approaching 70% of pod limit; preparing for cluster onboarding wave.

**Window:** off-peak preferred; safe during business hours if §3.2 passes.

### Steps

1. **§3 pre-flight.**
2. Decide new pod count. Must satisfy: `new_count ≥ RF + 1` and `new_count ≤ 2 × old_count` (don't double in one hop — the ring shift is too large).
3. **Edit the StatefulSet replicas first, then the ConfigMap.** Order matters: a new pod with no ConfigMap entry will start but receive no traffic — harmless. A ConfigMap entry with no pod = forwarding to nowhere = dropped writes.

```bash
# 3a. Bump replicas
kubectl -n thanos scale statefulset thanos-receive-${PLANE}-${TIER} --replicas=<NEW_COUNT>

# 3b. Wait for new pods to be Ready and reporting reload-success
kubectl -n thanos rollout status statefulset thanos-receive-${PLANE}-${TIER} --timeout=10m

# 3c. Update ConfigMap to include the new pod hostnames
kubectl -n thanos edit cm thanos-receive-hashring-${PLANE}-${TIER}
# Add new endpoints to the ring entry. Save.

# 3d. Wait for operator/reloader to propagate to all pods. Verify §3.1 across ALL pods, including new ones.
```

4. **Watch the rebalance.** Expected duration: 1–5 minutes for ring propagation; 2–6 hours for head-series to fully redistribute (as old TSDB heads age out and new ones grow).

```bash
# Forward error rate must stay < 0.1%
# Per-pod head-series should converge toward new median over hours
```

5. **Validation gate** (§11). Don't close the change until passed.

### Rollback (scale out)

Reverse order:
1. Revert ConfigMap to the pre-snapshot.
2. Wait for reload across all pods.
3. Scale down to original count.

---

## 5. Procedure — Scale in (remove pods)

**When to use:** sustained over-provision; cluster decommission wave.

**Window:** off-peak required. Scale-in is the highest-risk rebalance.

### Steps

1. **§3 pre-flight.** Additionally: confirm `current_count - 1 ≥ RF + 1`. We must never go below 4 healthy pods on a single ring.
2. **Update the ConfigMap first, then scale the StatefulSet.** Reverse of scale-out.

```bash
# 2a. Edit ConfigMap, REMOVE the highest-ordinal pod's endpoint
kubectl -n thanos edit cm thanos-receive-hashring-${PLANE}-${TIER}

# 2b. Wait for reload across all REMAINING pods.
# The pod being removed still has ConfigMap loaded — that's OK, it will still ACK in-flight writes.

# 2c. Watch for "soft tenant" mode: the leaving pod should stop being a write target,
# but continue serving its TSDB head until WAL flush.
# Look for thanos_receive_write_samples_total flatlining on the leaving pod over ~5 min.

# 2d. Wait at least 2h — until the leaving pod has completed at least one full block upload to object storage.
# This is the safety window. Skipping it = losing up to 2h of head data on that pod.

# 2e. Scale the StatefulSet down.
kubectl -n thanos scale statefulset thanos-receive-${PLANE}-${TIER} --replicas=<NEW_COUNT>
```

3. **Validation gate** (§11).

> **Why the 2h wait in §2d:** TSDB head on the leaving pod represents up to 2h of un-flushed samples. With RF=3, two other pods hold replicas — so a faster scale-in is *theoretically* safe. But "theoretically" is doing a lot of work there. The 2h wait removes the single most common scale-in incident class. **Do not skip this without L3 approval.**

### Rollback (scale in)

1. Scale StatefulSet back up immediately. New pod starts empty (no historical head).
2. Add endpoint back to ConfigMap.
3. Accept that the scaled-down pod's tenants saw a brief rebalance both ways; edge retries should have absorbed it.

---

## 6. Procedure — Node replacement (K8s node drain or HW failure)

**When to use:** failed K8s node, planned hardware swap.

### 6.1 Planned drain (CHG)

1. **§3 pre-flight.**
2. `kubectl cordon <node>` — prevent new scheduling.
3. **Manually delete the Receive pod on that node** rather than `kubectl drain` (drain doesn't respect Receive's flush semantics):

```bash
kubectl -n thanos delete pod <receive-pod-on-node> --grace-period=120
```

The 120s grace period gives Receive time to flush WAL to in-memory tsdb head and propagate the loss to the ring via gossip-less ConfigMap. *(There is no Receive-level "graceful drain" hook; the time gives the OS and forward queues a chance to settle.)*

4. The pod will reschedule on another node (PVC follows). Wait for Ready and reload-success.
5. `kubectl uncordon <node>` if it's coming back; otherwise let it be replaced.
6. **Validation gate** (§11).

### 6.2 Unplanned node loss (in-flight)

This is §9 territory — see below. The compressed version: confirm the ring is still above `RF + 1` healthy pods, and let edge `remote_write` retries cover the gap while K8s reschedules the lost pod.

---

## 7. Procedure — Rolling Thanos version upgrade

1. **§3 pre-flight.** Plus: read the Thanos changelog for any hashring algorithm changes between versions (rare, but if it happens, treat as a full rebalance, not an upgrade).
2. Set `updateStrategy.rollingUpdate.maxUnavailable: 1` on the StatefulSet. **Never** allow `maxUnavailable > 1` on Receive — it can break quorum.
3. Apply the new image:

```bash
kubectl -n thanos set image statefulset/thanos-receive-${PLANE}-${TIER} thanos=thanos:vX.Y.Z
```

4. Pods restart one at a time, ordinal high → low. Wait for each to report Ready + reload-success + forward-error-rate < 0.1% before the next.
5. **Validation gate** (§11).

> **Watch for ConfigMap incompatibility:** if the new Thanos version changes a config field, pods on the old image read the new ConfigMap and may halt. Stage the ConfigMap change *after* the image rollout completes on at least one pod successfully.

---

## 8. Procedure — Tenant migration to a dedicated hashring partition

**When to use:** a noisy or regulated tenant is promoted to gold tier and needs its own Receive partition.

This is the most operationally complex rebalance because **the tenant has live state on the source ring that must move to the destination ring without sample loss.**

### Strategy: dual-write window

1. **§3 pre-flight on BOTH rings** (source and destination).
2. Stand up the destination ring (per §4 if not already running).
3. **Configure the edge `remote_write` for the affected tenant's clusters to dual-write** — same payload to both rings — for **at least 2h** (one full block boundary). This is done via a second `remote_write` block in the Prometheus config, shipped as a Helm value override.

```yaml
remote_write:
  - url: https://receive.<old-plane>-<old-tier>/api/v1/receive   # existing
    ...
  - url: https://receive.<new-plane>-gold/api/v1/receive          # new
    ...
```

4. Watch both rings ingest the tenant. Series counts should match within 1% after 30 min.
5. After 2h: remove the old `remote_write` block. Tenant is now exclusively on the new ring.
6. Edit the source ring's ConfigMap to revoke the tenant's authorization (`THANOS-TENANT` header rejected). This prevents accidental ingestion if a misconfigured cluster persists.
7. **Wait 13 months** before deleting source-ring object-storage data for this tenant — that's the retention contract. Mark for delayed deletion, do not delete now.

### Hard rule
**Never** "cut over" by switching the `remote_write` URL atomically. The dual-write window is non-negotiable — it's the only way to avoid losing the in-memory TSDB head on the source ring.

---

## 9. Unplanned — pod failures during traffic

### 9.1 Single pod down (SEV2)

Symptoms:
- One Receive pod `CrashLoopBackOff` / OOMKilled / `NotReady`.
- `thanos_receive_forward_requests_total{result="error"}` rises but stays < 5%.
- Edge `remote_write` retry queues grow but don't saturate.

Steps:
1. Confirm remaining pods are above `RF + 1` (4 pods at PoC sizing).
2. Capture logs from the failed pod:
   ```bash
   kubectl -n thanos logs <pod> --previous --tail=500 > /tmp/receive-crash-$(date +%s).log
   ```
3. Common causes:
   - **OOMKilled:** a tenant's head-series spiked. Check `thanos_receive_head_series` per tenant. If a tenant is well above its quota, the quota path failed — page L3 *and* the tenant. Do not raise memory limit as a first response; that masks the cardinality bug.
   - **Crash on reload:** ConfigMap has a syntax error or unknown field. Revert ConfigMap to last-known-good.
   - **Disk full on WAL:** PVC sized below 2h × peak ingest. Expand PVC, restart.
4. Let K8s restart the pod. Validate reload-success and re-balance per §3.
5. Validation gate (§11).

### 9.2 Two pods down (still above quorum) — SEV2 trending SEV1

Symptoms:
- 4 of 6 pods healthy. Quorum (2) still met, but no maintenance headroom.
- Forward error rate jumps as some quorum-2 writes become quorum-2-of-2 (slower).

Steps:
1. **Stop all planned changes on this ring immediately.**
2. Triage both failed pods in parallel (different team members).
3. If both failures share a cause (e.g., bad ConfigMap, bad image), revert that change.
4. If failures are independent (rare), escalate to L3 — the underlying environment is fragile.

### 9.3 Three+ pods down (quorum lost) — **SEV1**

Symptoms:
- ≤ 3 pods healthy on a 6-pod ring.
- Writes failing with quorum errors.
- `thanos_receive_forward_requests_total{result="error"}` near 100%.
- Tenants seeing `remote_write` 5xx; their WAL is filling.

Steps:
1. **Page incident commander.**
2. **Capture state of every pod** — do not delete or restart anything until L3 confirms.
3. **The clock is running:** edge WAL holds ~2h. Past that, data is lost.
4. Most likely causes:
   - Cascading OOM (one pod's load fell on others, OOMing them in turn).
   - Bad ConfigMap pushed to all pods simultaneously.
   - Node-level failure (rack, AZ, K8s control plane).
5. Recovery priority: **restore write quorum first.** That means getting 2 pods healthy on the ring, even if 3 are still down. Validation comes later.

```bash
# Emergency: scale UP the StatefulSet temporarily to spawn fresh pods that may schedule on healthier nodes
kubectl -n thanos scale statefulset thanos-receive-${PLANE}-${TIER} --replicas=<old+2>
```

This is the one case where the "never scale beyond RF+1 in a hurry" guidance is overridden — the goal is to get *anything* taking writes.

6. **Do NOT** disable RF or replication in a panic. A misconfigured RF=1 ring will silently lose data and is much worse than a few minutes of ingest failure.

### 9.4 Cross-AZ network partition

Symptoms:
- Pods in AZ-A and AZ-B can't reach each other.
- Both partitions think the other is dead.
- Forward errors spike on cross-AZ writes.

Steps:
1. **Do not** modify the ring during a partition — you'll commit to one side as authoritative.
2. Engage network on-call. Confirm partition reality (not a poison endpoint).
3. Once network heals, ring reconverges naturally. Validate per §11.
4. If partition lasts > 1h, escalate to incident commander; edge WALs will start dropping.

---

## 10. Rollback — generic

For any §4–§8 procedure:

1. Apply the pre-snapshot ConfigMap from §3.4.
2. Scale the StatefulSet back to its pre-change replica count.
3. Wait for reload-success across all pods.
4. Validate per §11.
5. File the rollback in the change record with cause.

For §9 (unplanned), there is no rollback — only forward recovery.

---

## 11. Validation gate — required to close any rebalance

A rebalance is **not done** until all of these hold for 30 consecutive minutes:

| Check | Threshold | Why |
| --- | --- | --- |
| `thanos_receive_config_last_reload_successful == 1` on **every** pod | All pods | Detects split-brain |
| `rate(thanos_receive_forward_requests_total{result="error"}[5m]) / rate(thanos_receive_forward_requests_total[5m]) < 0.001` | < 0.1% | Detects write-path errors |
| `thanos_receive_head_series` per pod within 2× of median | All pods | Detects ring imbalance |
| Pod count = ConfigMap endpoint count | Exact match | Source-of-truth coherence |
| Edge `prometheus_remote_storage_failed_samples_total` flat | No new failures | Tenants see no impact |
| Receive memory < 70% of limit on every pod | All pods | No imminent OOM |
| Compactor on the same plane unaffected | `thanos_compact_halted == 0` | Rebalance didn't corrupt a block mid-flush |

If any check fails at the 30-min mark, the rebalance is not complete — either continue investigating or roll back.

---

## 12. Hard rules — never do these

1. **Never** allow `maxUnavailable > 1` on a Receive StatefulSet. Quorum break risk.
2. **Never** rebalance two hashrings (across planes or tiers) in the same maintenance window. One at a time, full validation between.
3. **Never** edit ConfigMap and replicas in the same `kubectl apply`. Order matters (scale-out: replicas first; scale-in: ConfigMap first). A single apply hides the ordering.
4. **Never** double the ring size in one hop. Max change: +/- 50% of current pod count.
5. **Never** scale-in faster than one pod per 2h block boundary. The TSDB head is the reason.
6. **Never** cut over a tenant's `remote_write` URL without the dual-write window (§8).
7. **Never** disable replication factor "temporarily" to chase performance. Data loss is permanent.
8. **Never** set `--receive.replication-factor` to a value that disagrees with the ConfigMap. They must match exactly — mismatch = silent data loss.
9. **Never** rebalance during a Compactor halt incident on the same plane. The bucket is already in an unusual state; piling on a Receive change makes root-causing impossible.

---

## 13. Tools cheat sheet

```bash
# State inspection (always safe)
kubectl -n thanos get cm thanos-receive-hashring-<plane>-<tier> -o yaml
kubectl -n thanos get statefulset thanos-receive-<plane>-<tier>
kubectl -n thanos get pods -l app=thanos-receive,plane=<plane>,tier=<tier> -o wide

# Per-pod health
kubectl -n thanos exec <pod> -- curl -s localhost:10902/metrics | grep -E '^thanos_receive_'
kubectl -n thanos exec <pod> -- curl -s localhost:10902/-/ready

# Trigger reload (if reloader sidecar is broken)
kubectl -n thanos exec <pod> -- kill -HUP 1

# Controlled scale
kubectl -n thanos scale statefulset thanos-receive-<plane>-<tier> --replicas=<N>

# Controlled image rollout
kubectl -n thanos set image statefulset/thanos-receive-<plane>-<tier> thanos=thanos:vX.Y.Z
kubectl -n thanos rollout status statefulset thanos-receive-<plane>-<tier>

# WAL inspection (rarely needed)
kubectl -n thanos exec <pod> -- du -sh /var/thanos/receive/wal
```

---

## 14. Escalation

**Escalate to L3 (observability platform lead) if:**
- Any §11 validation check fails after one rollback attempt.
- A scale-in is being considered with < 2h since the last block boundary.
- A tenant migration (§8) is requested mid-incident.
- Memory-limit raise is the proposed remedy for a Receive OOM.
- Any pod fails reload-success with a ConfigMap that L1 cannot explain.

**Escalate to incident commander (SEV1) if:**
- Quorum is lost on any ring (§9.3).
- Two or more rings are degraded simultaneously.
- Edge `remote_write` failures are tenant-visible for > 15 min.
- Cross-AZ partition exceeds 1h.

---

## 15. Communication template

```
Change: Thanos Receive hashring rebalance — ring <plane>-<tier>
Type: <scale-out | scale-in | upgrade | tenant-migration | node-replace>
Window: <UTC start> – <UTC end planned>
Pre-change pod count: <N>  →  Target: <M>
Customer impact: None expected (edge remote_write retries cover < 5 min ring propagation).
                 If validation fails, rollback per runbook §10.
Validation gate: per runbook §11, 30 min steady state required.
```

For SEV1 (§9.3):

```
Incident: Thanos Receive quorum lost — ring <plane>-<tier>
Customer impact: Writes failing for tenants on this ring; edge WALs holding ≤ 2h.
Cause: <known cause | under investigation>
Mitigation: <current action>
Next update: <time>
```

---

## 16. Post-change / post-incident

Required artifacts:
- Pre-snapshot ConfigMap and pod list from §3.4.
- Post-snapshot of the same.
- §11 validation evidence (metric screenshots or PromQL outputs).
- Duration of the change and any tenant-visible impact.

Required follow-ups:
- If a Receive OOM occurred: ticket on the offending tenant's cardinality quota.
- If a ConfigMap reload failed: ticket on reloader sidecar or operator.
- If quorum was lost: full incident review with L3 + platform lead.
- If a tenant migration was performed: confirm the 13mo source-bucket retention marker is in place.

---

## 17. Known footguns specific to our deployment

- **The 6-pod PoC sizing has thin headroom.** With RF=3 and 2-pod maintenance budget, *any* unplanned pod failure during a planned rebalance puts the ring at quorum risk. Schedule rebalances when no unrelated K8s maintenance is in flight.
- **mTLS cert reload on Receive** can cause a pod to fail reload momentarily (§3.1 check exists for this). If cert-manager rotates a cert during a rebalance, you'll see correlated reload failures across pods on the same expiry cycle. Stagger cert rotation away from change windows.
- **NetApp StorageGRID upload latency spikes** (`phase0-poc-sizing.md` §6.3) cause TSDB head to grow on Receive pods, making OOMs more likely during rebalance. Check StorageGRID health in §3.2 before any change.
- **Per-cluster `remote_write` retries are the safety net.** If the onboarding bundle's defaults (`max_shards: 50`, 2h WAL) have been overridden on a cluster, that cluster's tenants are more exposed during rebalance. Audit overrides quarterly.
- **All tier hashrings on a plane share the same K8s nodes** in the PoC sizing. A node failure can hit gold + silver + bronze simultaneously. Production must use node anti-affinity by tier — track as an open work item before Phase 1.

---

*End of runbook v0.1. Update on every incident or change that surfaces a new failure mode.*
