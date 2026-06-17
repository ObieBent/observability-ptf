# Runbook — Meta-monitoring Outage

**Severity:** SEV3 if one region's meta is partially degraded and cross-region peer is healthy. **SEV2** if a region's meta is fully blind. **SEV1** if (a) meta is down and primary plane is showing distress we can't verify, (b) both regions' meta are down, or (c) the dead-man's-switch has fired and meta state is unknown.
**On-call owner:** Observability SRE squad. **Do not** delegate this to the K8s platform team — meta-stack is our infrastructure.
**Last updated:** 2026-06-16
**Companion docs:** `prd.md` §16 (meta-monitoring); all other runbooks (they all depend on meta-stack PromQL).

---

## 0. TL;DR (read this first, every time)

1. **Meta is down = we are flying blind on the primary plane.** Tenant queries still work. Tenant ingest still works. But every other runbook in this directory assumes meta-stack PromQL is available for triage — when meta is down, the other runbooks are partly disabled.
2. **Assume the worst about the primary plane until meta is restored.** No meta visibility ≠ no problem. It means "problem possibly hidden."
3. **Do NOT use the primary plane to monitor itself as a workaround.** Circular dependency creates a new, worse failure mode. The whole point of meta-stack is to break the loop.
4. **Restore visibility first, then alerting, then history.** A meta-stack that scrapes but can't page is better than no meta-stack. Don't wait for full restoration before declaring partial success.
5. **The dead-man's-switch is sacred.** If it fires, treat as SEV1 until proven otherwise — even if the primary plane looks healthy through other channels. The switch is your only ground truth that meta itself is alive.

---

## 1. Scope — what counts as meta outage

| Symptom | Class | Path |
| --- | --- | --- |
| Meta-Prometheus in region R has stopped scraping primary plane R | Meta-Prom failure | §5.A |
| Meta-Thanos Receive in region R is down (no remote_write landing) | Meta-Receive failure | §5.B |
| Meta-Alertmanager in region R is down (alerts evaluated, not delivered) | Meta-AM failure | §5.C |
| Meta-stack's entire K8s cluster is unreachable | Regional meta cluster failure | §5.D |
| Meta-Prom is up but can't reach primary plane endpoints | Meta↔primary network partition | §5.E |
| External heartbeat (PagerDuty / equivalent) hasn't been pinged for > 5 min | Dead-man's-switch fired | §4 |
| Both regional metas degraded simultaneously | Cross-region meta outage | **SEV1, §6** |

**Not in scope here** (different runbooks):
- Tenant query latency degradation → `querier-oom-and-frontend-queue.md`
- Primary Receive outage → `receive-hashring-rebalance.md` §9
- Compactor halt on primary → `compactor-halt.md`

---

## 2. Architecture context — refresher

```
                ┌─────────────────────────┐         ┌─────────────────────────┐
                │   Region A primary plane │         │   Region B primary plane │
                │   (Receive, Querier, …)  │         │   (Receive, Querier, …)  │
                └─────────────┬────────────┘         └─────────────┬────────────┘
                              │ /metrics                            │ /metrics
                ┌─────────────▼────────────┐         ┌─────────────▼────────────┐
                │   META-stack region A    │◄───────►│   META-stack region B    │
                │   (separate K8s cluster) │  cross  │   (separate K8s cluster) │
                │   small Prom + Thanos    │  peer   │   small Prom + Thanos    │
                └─────────────┬────────────┘         └─────────────┬────────────┘
                              │                                    │
                              └───────────┐         ┌──────────────┘
                                          ▼         ▼
                                  ┌────────────────────────┐
                                  │  External heartbeat    │
                                  │  (PagerDuty heartbeat) │  ← THE FLOOR
                                  └────────────────────────┘
```

Key invariants:

- **Each region's primary plane is scraped by its OWN region's meta-stack.** This minimizes cross-region traffic.
- **Each region's meta-stack also scrapes the OTHER region's meta-stack** (cross-peer). This is what makes "region A's meta down" page-able from region B.
- **An external heartbeat** is pinged every 60s by *both* meta-stacks. If 5 min pass with no ping from either, PagerDuty pages — this is the ultimate ground-truth dead-man's-switch and cannot be silenced from within the system.
- **The meta-stack must never depend on the primary plane** for anything: its own metrics, its own alerts, its own logs. If it does, the loop closes and a primary outage takes meta down with it.

---

## 3. Detection — how do we know meta is down?

Three independent signals, in increasing severity:

| Signal | Means | Severity |
| --- | --- | --- |
| Region A's meta-stack reports region B's meta scrape failing | Region B's meta is degraded | SEV3, page region B SRE |
| Both regions' meta scrapes of each other are failing | Cross-peer link is down OR both metas are degraded | SEV2 |
| External heartbeat alert fires | At least one (possibly both) meta-stacks have been silent for ≥ 5 min | **SEV1** |
| Tenants report query failures BUT meta says all is well | Possible meta lying — verify out-of-band | SEV2 |

> **Critical detection logic:** the meta-stack monitors the *primary plane*. The dead-man's-switch monitors *the meta-stack*. Tenants monitor *themselves* and will tell you (via tickets) if their queries fail. These three signal channels are independent on purpose. **Never let an alert be evaluated by the system it monitors.**

---

## 4. Dead-man's-switch fired — first action

The external heartbeat alert is the only alert in this stack that **cannot be re-evaluated or muted from within Kubernetes**. If it fires, the procedure is:

1. **Acknowledge in PagerDuty within 2 min.** No other on-call work takes priority.
2. **Check both regional meta-stacks in parallel.** Two SREs, one each.

   ```bash
   # Region A meta-stack readiness
   kubectl --context=meta-eu1 -n meta-monitoring get pods
   kubectl --context=meta-eu1 -n meta-monitoring top pods

   # Region B meta-stack readiness
   kubectl --context=meta-eu2 -n meta-monitoring get pods
   kubectl --context=meta-eu2 -n meta-monitoring top pods
   ```

3. **Classify** based on what you see:
   - Both meta-stacks healthy, no recent restart → **the heartbeat pinger is broken, not the meta-stack.** Check the heartbeat CronJob / Deployment in both meta-stacks; restart it; verify ping succeeds.
   - One meta-stack down → SEV2, jump to §5 for that region.
   - Both meta-stacks down → SEV1, jump to §6.
   - Meta-stacks unreachable (kubectl times out) → SEV1, §5.D + §6.

4. **While triaging, manually ping the heartbeat URL** to keep PagerDuty from re-paging every 5 min:

   ```bash
   # Per the heartbeat secret — keep the URL out of any chat channel
   curl -X POST "$(kubectl --context=meta-eu1 -n meta-monitoring get secret heartbeat-url -o jsonpath='{.data.url}' | base64 -d)"
   ```

   Set a 5-min calendar timer to re-ping until the system is restored. **Do NOT** disable the heartbeat alert.

---

## 5. Mitigation by failure mode

> Every step assumes meta-stack and primary plane are in separate K8s clusters with separate kube-contexts (`meta-eu1` / `prod-eu1` etc.). If your kubectl is in the wrong context, you'll edit the wrong thing — verify before every destructive command.

### 5.A Meta-Prometheus failure

Symptoms:
- Meta-Prom pod `CrashLoopBackOff` / OOMKilled / NotReady.
- Cross-peer meta sees `up{job="meta-prom"} == 0`.
- All meta dashboards stale; no fresh data points.

Steps:

1. **Capture state** before restart:

   ```bash
   kubectl --context=meta-${R} -n meta-monitoring describe pod prometheus-meta-0
   kubectl --context=meta-${R} -n meta-monitoring logs prometheus-meta-0 --previous --tail=500 > /tmp/meta-prom-$(date +%s).log
   ```

2. **Most common causes:**
   - **OOM:** primary plane added a high-cardinality endpoint that meta now scrapes. Scrape config is per `prometheus_meta_targets` ConfigMap — check git history for recent changes.
   - **Disk full on WAL PVC:** meta-Prom's PVC is much smaller than primary Prom. A scrape config that grew without resize will fill it.
   - **Scrape config invalid:** invalid relabel rule after a recent PR.

3. **Mitigation:**

   ```bash
   # If OOM and a recent scrape was added: revert that scrape via git/Flux.
   # Do NOT just bump memory — meta-Prom is intentionally sized small.

   # If disk full: expand PVC.
   kubectl --context=meta-${R} -n meta-monitoring edit pvc prometheus-meta-data
   # Increase size. Then delete the pod to re-attach.
   kubectl --context=meta-${R} -n meta-monitoring delete pod prometheus-meta-0

   # If config invalid: revert via Flux.
   ```

4. **Validate:**
   - Meta-Prom reports `prometheus_ready 1`.
   - Cross-peer meta sees `up{job="meta-prom"} == 1`.
   - At least one primary-plane scrape target is showing recent data.

### 5.B Meta-Thanos Receive failure

Symptoms:
- Meta-Prom `prometheus_remote_storage_failed_samples_total` rising.
- Meta-Receive pod down / unreachable.
- Long-term meta queries (> 2h) show gaps.

Steps:

1. Triage as a small-scale version of `receive-hashring-rebalance.md` §9 — same failure modes, smaller stakes (we're not losing tenant data, only meta data).
2. **Meta-Prom's WAL absorbs the gap.** Default WAL window is 2h same as primary edge. If meta-Receive is restored within 2h, no data is lost.
3. **Do NOT scale up meta-Receive replicas as a fix.** Meta runs a 2-replica Receive with RF=2 by design (smaller, simpler). Scaling adds operational surface for no benefit.
4. **Validate:**
   - Meta-Receive `up == 1`.
   - Meta-Prom remote-write success rate > 99.9%.
   - Long-term meta queries replay the gap.

### 5.C Meta-Alertmanager failure

Symptoms:
- Meta-Prom evaluating alerts but no pages firing.
- Tenant SRE tickets coming in for issues that should have paged automatically.
- Meta-AM pods down or in crash loop.

**This is the scariest failure mode.** Meta thinks it's fine; it just can't tell anyone.

Steps:

1. **Immediately enable manual on-call monitoring:**
   - Post in the SRE channel: "Meta-AM down. All meta-detected alerts are silent. Manual monitoring active."
   - Assign a human to refresh the meta dashboard every 5 min until restored.
   - This is the **only** time it's acceptable to use the meta-stack dashboards as the primary alerting channel.

2. **Capture state:**

   ```bash
   kubectl --context=meta-${R} -n meta-monitoring get pods -l app=alertmanager-meta
   kubectl --context=meta-${R} -n meta-monitoring logs <am-pod> --previous --tail=500 > /tmp/meta-am-$(date +%s).log
   ```

3. **Common causes:**
   - Gossip cluster split-brain (after pod restart, replicas didn't re-join).
   - Bad alert config pushed (silent reload failure).
   - Notification receiver misconfigured (e.g., PagerDuty integration key invalid after rotation).

4. **Quick test:** force an alert via the API to confirm delivery:

   ```bash
   kubectl --context=meta-${R} -n meta-monitoring exec <am-pod> -- amtool alert add \
     test_meta_am_restored severity=test --annotation="meta-am restoration test"
   ```

   You should receive the page within 2 min. If not, AM is restored but the integration is broken.

5. **Validate:**
   - All AM replicas in cluster (`amtool cluster show` matches replica count).
   - Test alert delivered end-to-end.
   - Backlog of evaluated alerts (`ALERTS{alertstate="firing"}` on meta-Prom) is being drained.

### 5.D Regional meta cluster failure

Symptoms:
- Entire meta-stack K8s cluster unreachable.
- Cross-peer meta sees ALL meta-${R} scrapes failing.
- kubectl `--context=meta-${R}` times out.

This is a K8s cluster-level incident, not a Thanos incident.

Steps:

1. **Engage K8s platform on-call** for the meta-cluster region. They own cluster recovery.
2. **Confirm cross-peer is healthy.** Region R's primary plane is still scraped... by no one, until meta-${R} is back. Region R's primary plane is still operational — only visibility is lost.
3. **Stand up emergency lifeboat observation** (§7) for region R's primary plane until meta-${R} is restored.
4. **Do NOT** redirect region R's primary plane to be scraped by the OTHER region's meta-stack as a workaround. Cross-region scrape:
   - Hits cross-region egress (expensive at scale).
   - Couples the two meta-stacks (defeats the isolation).
   - Hard to undo cleanly under stress.
5. **Validate:**
   - Meta cluster K8s API responsive.
   - All meta-stack pods Ready.
   - Cross-peer meta scrapes succeed.

### 5.E Meta ↔ primary network partition

Symptoms:
- Meta-Prom shows `up{job="primary-*",plane="${R}"} == 0` for all primary targets in region R.
- BUT the primary plane itself is healthy (tenants reporting normal service).
- Cross-peer meta confirms the meta-stack is up but blind.

This is a network problem, not a Thanos problem.

Steps:

1. **Engage network on-call.** Confirm partition reality (not a primary endpoint failing in a way that looks like network).
2. **Confirm primary plane is healthy via independent channels:**
   - Edge clusters' `prometheus_remote_storage_failed_samples_total` is flat → ingest works.
   - StorageGRID dashboard shows blocks landing.
   - Spot-check tenant Grafana from a different region.
3. **Stand up lifeboat observation** (§7) only if partition is expected to last > 30 min.
4. **Do NOT** edit meta-Prom scrape config to "switch to internal endpoints" mid-partition. The partition will resolve; the config change will outlive it.

---

## 6. Cross-region meta outage (SEV1)

Both regional meta-stacks are degraded simultaneously.

Possibilities:
- Coordinated bad config push across both meta-stacks (most likely — one PR broke both).
- A common dependency outage (shared PKI, shared image registry, shared K8s controller).
- A coordinated attack or destructive action (review audit log).

Steps:

1. **Page incident commander.**
2. **Stop all change activity across the entire observability stack.** No primary changes, no tenant changes, no rule changes. Both planes' read/write paths continue serving but no human-driven modification.
3. **Check for a recent PR / change** that touched the meta-stack manifests. Revert immediately even before root-cause is confirmed.

   ```bash
   git -C /repo/observability log --oneline -- meta-stack/ | head -20
   ```

4. **Stand up lifeboat observation** (§7) for at least one region's primary plane. Pick the higher-traffic region first.
5. **Hand-monitor PagerDuty heartbeat manually** every 5 min until meta is restored (per §4 step 4).
6. **If the cause is a shared dependency (PKI, registry):** the meta outage is collateral, not the root cause. Triage the dependency; meta recovers when it recovers.

---

## 7. Emergency lifeboat observation

When meta is down for > 30 min, deploy a temporary minimal observation stack in a *third* cluster (typically the K8s platform team's ops cluster, never inside the affected meta or primary cluster).

### 7.1 Lifeboat Helm bundle (pre-built, in git)

```bash
# Location: /repo/observability/lifeboat/
# Contents:
#   - 1 Prometheus pod (10 GB PVC, 24h retention)
#   - 1 Alertmanager pod (single-replica, simplified routing)
#   - Grafana with ONE dashboard: "Primary plane health"
#   - Scrape config targeting primary plane's /metrics directly
#   - PagerDuty integration using the SAME key as meta-AM (so pages route normally)

helm install lifeboat ./lifeboat \
  --set primaryPlane=eu1 \
  --set primaryEndpoints=<comma-separated list> \
  --namespace lifeboat \
  --create-namespace
```

### 7.2 What lifeboat does and doesn't

**Does:**
- Scrape critical primary plane endpoints (Receive, Querier, Compactor, Store Gateway).
- Evaluate a small set of SEV1-only alerts (Receive OOM, Compactor halted, Querier crash loop).
- Provide one dashboard for at-a-glance health.

**Does not:**
- Replace full meta-stack observability.
- Cover SEV2/SEV3 alerts (those are paused for the duration).
- Have long-term storage. The lifeboat is for *now*; gaps in history are accepted.
- Monitor itself. The lifeboat has no dead-man's-switch — its purpose is to die at end-of-incident.

### 7.3 Lifeboat sunset

- Lifeboat is deleted within **2h of meta-stack restoration**, confirmed by §8 validation.
- Do **not** let lifeboat become a permanent shadow stack. Every hour beyond sunset is hidden complexity.
- A PR removing the lifeboat namespace must be merged as part of the incident close — same discipline as the active-shields registry in `querier-oom-and-frontend-queue.md` §6.

---

## 8. Restoration validation

Meta-stack restoration is **not done** until ALL of the following hold for 30 consecutive minutes:

| Check | Threshold | Why |
| --- | --- | --- |
| Meta-Prom `up` for every primary-plane scrape target | 100% | Visibility restored |
| Cross-peer meta sees `up{job="meta-prom"} == 1` for both regions | Both regions | Isolation invariant restored |
| External heartbeat ping rate ≥ 1/min from both metas | Both regions | Dead-man's-switch healthy |
| Meta-AM gossip cluster size == replica count | All replicas | No split-brain |
| Test alert from §5.C delivered end-to-end | Success | Alerting path proven |
| Meta-Receive remote-write success > 99.9% | Sustained | History being written |
| No new lifeboat-only alerts firing | Quiet | Primary plane healthy from lifeboat's view |
| Lifeboat removal PR merged | Merged | No shadow stack |

If any check fails at the 30-min mark, the meta-stack is partially restored — continue triage, do not declare the incident closed.

---

## 9. Hard rules — never do these

1. **Never** use the primary plane to monitor itself, even temporarily. The whole point of meta-stack is to break the loop; closing it during an incident creates the exact failure mode meta-stack exists to prevent.
2. **Never** silence the external heartbeat alert. It is the only alert that cannot be evaluated from within the system; if you silence it, you have no ground truth at all.
3. **Never** scale meta-stack resources reactively. Meta-stack is sized small on purpose; if it OOMed, the scrape config grew. Fix the scrape config.
4. **Never** redirect cross-region scrape during a regional meta outage. Lifeboat handles it; cross-region scrape couples your blast radius.
5. **Never** edit meta-stack config live (kubectl edit). All changes via Git/Flux. If Flux is down too, that's a separate incident.
6. **Never** lower meta-Prom retention to "free up disk." Meta-stack history is what you use to RCA the very incident you're in.
7. **Never** declare meta restored without test-alert delivery (§5.C step 4). A "restored" AM that can't page is worse than an obvious outage — false confidence.
8. **Never** leave a lifeboat running past §7.3 sunset. Hidden complexity that will surprise the next on-call.
9. **Never** triage a primary plane incident under the assumption that meta data is current when meta is degraded. Always check meta health first.
10. **Never** silence tenant-impacting alerts because "meta might be lying." Verify the tenant impact via tenant Grafana / tickets; the alert is more likely right than wrong.

---

## 10. Tools cheat sheet

```bash
# Always set context explicitly. Two-cluster mistakes are the most common meta incident multiplier.
M=meta-eu1     # or meta-eu2
P=prod-eu1     # or prod-eu2

# Meta-stack pod state
kubectl --context=$M -n meta-monitoring get pods
kubectl --context=$M -n meta-monitoring top pods

# Meta-Prom scrape health
kubectl --context=$M -n meta-monitoring exec prometheus-meta-0 -- \
  wget -qO- localhost:9090/api/v1/targets | jq '.data.activeTargets[] | select(.health!="up")'

# Meta-Prom remote-write status
kubectl --context=$M -n meta-monitoring exec prometheus-meta-0 -- \
  wget -qO- localhost:9090/metrics | grep prometheus_remote_storage

# Meta-AM cluster status
kubectl --context=$M -n meta-monitoring exec <am-pod> -- amtool cluster show

# Test alert
kubectl --context=$M -n meta-monitoring exec <am-pod> -- amtool alert add \
  test_meta_am_restored severity=test --annotation="restoration test"

# External heartbeat (URL kept in a sealed secret)
curl -X POST "$(kubectl --context=$M -n meta-monitoring get secret heartbeat-url -o jsonpath='{.data.url}' | base64 -d)"

# Lifeboat install (read §7 first)
helm install lifeboat /repo/observability/lifeboat \
  --set primaryPlane=eu1 --namespace lifeboat --create-namespace

# Lifeboat uninstall (after §8 validation)
helm uninstall lifeboat --namespace lifeboat
kubectl delete namespace lifeboat
```

---

## 11. Escalation

**Escalate to L3 (observability platform lead) if:**
- Root cause is in meta-stack config and a revert doesn't restore service.
- A K8s cluster-level recovery is required (§5.D).
- A network partition (§5.E) lasts > 30 min.
- Test alert delivery (§5.C step 4) fails after AM appears healthy.
- A lifeboat is required.

**Escalate to incident commander (SEV1) if:**
- The dead-man's-switch fires.
- Both regions' meta-stacks are degraded (§6).
- Meta is down AND primary plane is showing distress that cannot be independently verified.
- Lifeboat fails to deploy.
- Any tenant-impacting alert is suspected silenced by the meta outage.

**Engage K8s platform on-call** for §5.D (cluster-level recovery) — they own the meta cluster's K8s control plane.
**Engage network on-call** for §5.E and any cross-region symptoms.

---

## 12. Communication template

**Internal-only by default.** Meta outage is not tenant-visible unless it extends and degrades incident response on a tenant-impacting issue.

```
Incident: Meta-monitoring degraded — region <R>
Severity: SEV2  (or as appropriate)
Detected: <UTC>
Visibility impact: Meta-stack <not scraping primary / not alerting / fully down>.
Tenant impact: None directly. Indirect: incident detection on the PRIMARY plane is
               degraded; we may detect tenant issues only via tickets until meta is up.
Compensating control: <Lifeboat deployed | Manual dashboard refresh every 5 min | None>
Next update: <time>
```

**Escalation to tenant comms** if and only if:
- Meta outage exceeds 1h AND there is concurrent tenant-impacting activity on the primary plane.
- The lifeboat detects a tenant-impacting issue that wasn't surfaced via the normal path.

---

## 13. Post-incident

Required artifacts:

- The signal that detected the outage (cross-peer alert / dead-man's-switch / human notice).
- Timeline: detection → confirmation meta was the source → first mitigation → lifeboat (if applicable) → meta restoration → §8 validation pass → lifeboat sunset.
- Any meta-stack config changes (Git SHA).
- All test-alert delivery confirmations.
- Lifeboat install/uninstall log.

Required follow-ups:

- **If the cause was a config push:** add a meta-stack-specific CI check (lint, dry-run reload, schema validation).
- **If the cause was a shared dependency (PKI, registry, Flux):** review whether meta-stack should be hardened to tolerate that dependency being down for a defined window.
- **If lifeboat was used:** verify lifeboat Helm chart in git is up to date with what was actually deployed; the chart often gets out of sync.
- **If the dead-man's-switch fired late:** review heartbeat cadence and the PagerDuty timeout; 5 min may be too generous at full scale.
- **If both metas went down (§6):** mandatory L3 review of the meta-stack isolation guarantees. The point of two regions is that they can't fail together; if they did, the isolation has a hole.

---

## 14. Known footguns specific to our deployment

- **Meta-stack uses a small Receive with RF=2** (PRD §16 simplification). One pod loss = quorum loss for new writes. This is acceptable for meta but means meta-stack ingest pauses for ~30s during any pod restart — don't mistake it for a real outage.
- **PagerDuty heartbeat URL is in a sealed secret.** If sealed-secrets controller is down in the meta cluster, the URL can't be retrieved. Document the URL out-of-band (vault note + offline doc) for true cluster-down recovery.
- **Lifeboat Helm chart drift:** the chart in git is rarely tested. Schedule a quarterly "lifeboat fire drill" — deploy the chart, validate one dashboard works, uninstall. Otherwise the first real use will discover the drift.
- **Meta scrape config can grow silently.** Adding a new primary-plane component should add a scrape entry on the meta side too. Onboarding checklist for any new primary component must include "added to meta scrape config."
- **mTLS cert rotation can hit meta-stack and primary plane at the same expiry cycle** if both use the same internal CA + cert-manager schedule. Stagger meta-stack cert rotation 12h offset from primary plane so a CA outage doesn't take both down together.
- **Cross-peer meta scrape is the only cross-region traffic in v1.** Confirm it's accounted for in network capacity planning; trivial in PoC but ~MB/s at full scale × N components.
- **The meta-stack's own meta-monitoring is the external heartbeat. That's it.** Do not try to "monitor the heartbeat" with anything else inside K8s. The whole point is that it terminates at PagerDuty, which is outside our failure domain.

---

*End of runbook v0.1. This runbook is the only one in the directory that protects every other runbook — keep it accurate.*
