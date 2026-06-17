# Runbook — Thanos Compactor Halt

**Severity:** SEV2 default. Escalate to SEV1 if § Escalation conditions hit.
**On-call owner:** Observability SRE squad.
**Last updated:** 2026-06-16
**Companion docs:** `prd.md` §6.4, `phase0-poc-sizing.md` §11 (Risk 5).

---

## 0. TL;DR (read this first, every time)

1. **Do NOT bounce the Compactor blindly.** A halt is usually a *correct* refusal to corrupt data. Bouncing it without diagnosis can cause irreversible block corruption.
2. **Do NOT start a second Compactor against the same bucket.** Parallel Compactors on one bucket = data corruption. Hard rule, no exceptions.
3. Identify the halt cause from logs before touching anything. Run `thanos tools bucket inspect` against the affected bucket — **read-only, always safe**.
4. Choose the remediation in §4 that matches the cause. If unsure, escalate to L3 before any destructive action.

---

## 1. Scope & affected components

- Applies to all Compactor processes: gold/silver/bronze tiers × all planes (PoC: 4 active processes; full scale: 9–12).
- Each Compactor is bound to **exactly one bucket**. Active-passive HA via lease-based leader election.
- A halt in one bucket does **not** affect other buckets, but it does affect:
  - Long-term retention for that bucket (raw blocks accumulate).
  - Store Gateway query latency for the bucket's tenants (more blocks to fan over).
  - Bucket storage cost (no downsampling = full-resolution retention indefinitely).

---

## 2. Detection — alerts that page this runbook

| Alert | Condition | Severity |
| --- | --- | --- |
| `ThanosCompactHalted` | `thanos_compact_halted == 1` for 5m | SEV2 |
| `ThanosCompactNotRunning` | `rate(thanos_compact_iterations_total[1h]) == 0` for 2h | SEV2 |
| `ThanosCompactBacklog` | `thanos_compact_todo_compactions > 50` for 30m | SEV2 |
| `ThanosCompactConsistencyDelay` | `thanos_consistency_delay_seconds > 7200` for 1h | SEV2 |
| `ThanosCompactMultipleHalted` | ≥ 2 Compactors halted simultaneously | **SEV1** |
| `ThanosStoreLatencyDegraded` (correlated) | Store Gateway P95 > 5s and Compactor halted | **SEV1** |

> Look at the bucket label on the alert. Every action below is scoped to ONE `bucket=<name>`. Never act on "the Compactors" — always on one.

---

## 3. Triage — first 10 minutes

### 3.1 Identify the halted process

```bash
# Find which Compactor pod and which bucket
kubectl -n thanos get pods -l app=thanos-compactor -o wide
kubectl -n thanos logs <pod> --tail=200 | grep -iE 'halt|fail|error|overlap|corrupt'
```

Capture the **last 500 log lines** to a paste before any restart attempt:

```bash
kubectl -n thanos logs <pod> --tail=500 > /tmp/compactor-halt-$(date +%s).log
```

### 3.2 Classify the halt reason

Match log signatures to one of the cause categories. The first hit wins.

| Log signature (substring) | Cause | Jump to |
| --- | --- | --- |
| `found overlapping blocks` | Overlap | §4.1 |
| `block has invalid chunks` / `chunk checksum mismatch` | Corruption | §4.2 |
| `meta.json: invalid` / `unmarshal meta.json` | Bad metadata | §4.3 |
| `out of order` / `out-of-order sample` | OOO blocks | §4.4 |
| `level=error msg="critical error detected"` + `killed` / OOMKilled in pod events | OOM | §4.5 |
| `no space left on device` | Disk full | §4.6 |
| `Access Denied` / `403` / `SignatureDoesNotMatch` | Auth / IAM | §4.7 |
| `context deadline exceeded` against StorageGRID | Bucket slow / unreachable | §4.8 |
| `block download failed: not found` | Missing block (orphan) | §4.9 |
| Anything else | Unknown | §4.10 |

### 3.3 Baseline the bucket — read-only, always safe

```bash
thanos tools bucket inspect \
  --objstore.config-file=/etc/thanos/objstore.yaml \
  --output=table | tee /tmp/bucket-inspect-$(date +%s).txt
```

Look for:
- Blocks marked `MARKED-NO-COMPACT` (prior remediation).
- Blocks with overlapping `MIN TIME` / `MAX TIME` for the same tenant + resolution.
- Blocks much larger or smaller than peers (often the corrupt one).

### 3.4 Decide blast radius

- Single bucket halted, Store Gateway latency normal → SEV2, work the runbook.
- Multiple buckets halted, or query latency degraded → SEV1, page L3 and engage incident commander.

---

## 4. Remediation by cause

> Every command below assumes you have already done §3.3 and have a baseline inspect output.

### 4.1 Overlapping blocks

**Cause:** Two Receive replicas uploaded blocks covering the same time window for the same tenant, and dedup didn't catch them. Or vertical compaction left an overlap.

**Decision tree:**
1. Confirm the overlap with `thanos tools bucket inspect` filtered to the tenant + time window.
2. Determine which block is the "extra" one (smaller, newer ULID, or from a known-bad replica).
3. **Preferred:** mark for no-compact and let the replica's upload be re-handled next cycle.

```bash
# Mark the smaller/extra block as no-compact (Compactor will skip but Store Gateway still serves it)
thanos tools bucket mark \
  --objstore.config-file=/etc/thanos/objstore.yaml \
  --marker=no-compact-mark.json \
  --id=<BLOCK_ULID> \
  --details="overlap with <OTHER_ULID>, ticket INC-XXXX"
```

4. Restart the Compactor (§5).
5. **Post-incident:** open a defect on Receive dedup. Mark-no-compact is a band-aid; vertical compaction config or replica label setup is the root cause.

**Do NOT:** delete blocks to "fix" overlaps. Marking is reversible; deletion is not.

### 4.2 Block corruption (bad chunks / checksum)

**Cause:** Truncated upload (Receive killed mid-flush), StorageGRID partial write, or a Compactor crash mid-write.

1. Identify the corrupt block ULID from logs.
2. Check if the block is partial (uploaded files missing) vs. fully written but checksum-bad:

```bash
thanos tools bucket inspect --id=<BLOCK_ULID> --objstore.config-file=/etc/thanos/objstore.yaml
```

3. **If partial upload (no `meta.json` or missing chunk files):** safe to delete after L3 approval — it was never queryable anyway.

```bash
# After L3 approval ONLY. Capture the deletion in the incident ticket.
thanos tools bucket cleanup --objstore.config-file=/etc/thanos/objstore.yaml --delete-delay=0s
```

4. **If fully uploaded but checksum-bad:** mark for no-compact AND no-download, then rewrite the block dropping the bad chunks:

```bash
thanos tools bucket mark --marker=no-compact-mark.json --id=<BLOCK_ULID> ...
thanos tools bucket rewrite \
  --objstore.config-file=/etc/thanos/objstore.yaml \
  --id=<BLOCK_ULID> \
  --rewrite.to-relabel-config-file=/etc/thanos/rewrite-config.yaml \
  --dry-run   # ALWAYS dry-run first
# Inspect output. If safe, re-run without --dry-run.
```

5. Restart the Compactor.
6. **Post-incident:** correlate with Receive crashes or StorageGRID alerts in the same window.

### 4.3 Bad metadata

**Cause:** `meta.json` truncated or malformed. Same root causes as §4.2.

1. Mark no-compact on the block.
2. If the block is otherwise intact, regenerate `meta.json` via `thanos tools bucket rewrite --dry-run` and review.
3. If the block is unrecoverable, treat as §4.2 partial upload.

### 4.4 Out-of-order blocks

**Cause:** Clock skew on a cluster sending `remote_write`, or a Prometheus replay overlapping a window already compacted.

1. Identify the OOO block's tenant + cluster (label `cluster=` on the block).
2. **Check edge clock skew first:** if the source cluster's clock is wrong, fix that, not the block.
3. Mark the OOO block no-compact.
4. Restart Compactor.
5. Post-incident: add a clock-skew alert on edge Prometheus if not present.

### 4.5 OOM during compaction

**Cause:** A single tenant's block is too big for the Compactor's memory limit. Common when a cardinality bomb landed before the quota caught it.

1. Identify the largest block in the bucket via `thanos tools bucket inspect`.
2. **Do NOT just bounce.** A bounce with the same memory limit hits the same OOM.
3. Raise the Compactor's memory **limit** (not request) by 2× and restart:

```bash
kubectl -n thanos set resources statefulset/thanos-compactor-<bucket> \
  --limits=memory=96Gi
```

4. If 2× doesn't fit the block, escalate: the offending tenant needs to be cardinality-throttled and the block split.
5. Post-incident: investigate the tenant. The PRD's hard-quota path failed if a block this big got written.

### 4.6 Disk full on working directory

**Cause:** Compactor working dir is < block size during compaction.

1. Confirm via `kubectl exec` and `df -h` on the Compactor pod.
2. **Safe to bounce** after expanding the PVC:

```bash
kubectl -n thanos edit pvc thanos-compactor-<bucket>-data   # raise the size
kubectl -n thanos delete pod thanos-compactor-<bucket>-0    # triggers re-attach with new size
```

3. Post-incident: raise the working-dir default in the Helm bundle.

### 4.7 Auth / IAM failure

**Cause:** Bucket IAM policy changed, or the mTLS endpoint cert for StorageGRID rotated and the new cert isn't trusted.

1. Confirm with a manual `aws s3 ls s3://<bucket>` from the Compactor pod using the mounted credentials.
2. **Do NOT bounce.** A bounce won't help and may mask the cause.
3. Check StorageGRID IAM history (last 24h changes).
4. Check cert expiry on the endpoint:

```bash
echo | openssl s_client -connect <storagegrid-endpoint>:443 -servername <name> 2>/dev/null | openssl x509 -noout -dates
```

5. Fix at the source (IAM revert or cert rotation), then restart Compactor.

### 4.8 Bucket slow / unreachable

**Cause:** StorageGRID throughput throttle, endpoint outage, or network path issue.

1. Check StorageGRID dashboard for the plane's endpoint.
2. Check Receive on the same plane — if Receive is also struggling, it's a StorageGRID-side incident; engage StorageGRID on-call.
3. If only Compactor is affected (rare), check `LIST` latency specifically — Compactor lists more than Receive writes.
4. **Do not bounce until StorageGRID is healthy.** A bouncing Compactor will hammer a struggling endpoint and prolong the outage.

### 4.9 Missing block referenced by meta

**Cause:** An orphan: a block referenced in another block's parent list but not actually present. Often from an aborted compaction.

1. Identify via inspect output.
2. Run cleanup (safe — only removes orphaned partial uploads):

```bash
thanos tools bucket cleanup \
  --objstore.config-file=/etc/thanos/objstore.yaml \
  --delete-delay=48h   # default; do NOT shorten without L3 approval
```

3. Restart Compactor.

### 4.10 Unknown cause

1. Do **not** apply remediation from another category by guess.
2. Capture: logs, inspect output, pod events, StorageGRID metrics, Receive metrics for the same window.
3. Engage L3.
4. While waiting: leave Compactor halted. The bucket will accumulate raw blocks but stays consistent. Better a delayed compaction than a corrupted bucket.

---

## 5. Safe restart procedure

Only after the cause is identified and §4 remediation is applied.

```bash
# 1. Verify no other Compactor is running against this bucket (hard rule).
kubectl -n thanos get pods -l app=thanos-compactor,bucket=<bucket-name>
# Expect: exactly one pod (the leader). If two, STOP and engage L3.

# 2. Confirm leader election state.
kubectl -n thanos get lease thanos-compactor-<bucket>

# 3. Restart by deleting the leader pod (passive will take over).
kubectl -n thanos delete pod <leader-pod>

# 4. Watch logs for clean startup.
kubectl -n thanos logs -f <new-leader-pod>
# Expect to see: "starting compactor", then "starting compaction" within ~2 min.

# 5. Confirm halt cleared.
# Metric: thanos_compact_halted should drop to 0.
# Metric: thanos_compact_iterations_total should start incrementing within 10 min.
```

If the halt re-fires within 30 min, **do not restart again.** Treat as unresolved, escalate.

---

## 6. Hard rules — never do these

1. **Never** run two Compactors against the same bucket. Not for "speed," not "just for a minute," not ever.
2. **Never** delete blocks without:
   - L3 approval, AND
   - A captured inspect output of the block, AND
   - Recording the ULID + reason in the incident ticket.
3. **Never** bounce a halted Compactor without reading the logs.
4. **Never** shorten `--delete-delay` below 48h — that window is your safety net against marker-race-condition deletions.
5. **Never** edit `meta.json` by hand. Use `thanos tools bucket rewrite` (with `--dry-run` first).
6. **Never** disable `--no-debug.halt-on-error` to "get past" a halt. The halt exists to prevent corruption.
7. **Never** point a Compactor at a bucket it wasn't sized for. Bucket assignment is part of the Helm bundle, not a runtime tweak.

---

## 7. Tools cheat sheet

```bash
# READ-ONLY (always safe)
thanos tools bucket inspect --objstore.config-file=...    # block inventory
thanos tools bucket verify  --objstore.config-file=...    # consistency check
thanos tools bucket ls      --objstore.config-file=...    # quick listing

# MARK (reversible)
thanos tools bucket mark --marker=no-compact-mark.json --id=<ULID> ...
thanos tools bucket mark --marker=deletion-mark.json    --id=<ULID> ...   # schedules deletion after --delete-delay

# REWRITE (use --dry-run, always)
thanos tools bucket rewrite --dry-run --id=<ULID> ...

# CLEANUP (orphans only — never blocks with meta)
thanos tools bucket cleanup --delete-delay=48h ...
```

---

## 8. Escalation

**Escalate to L3 (observability platform lead) if any of these are true:**

- Cause is in §4.10 (unknown).
- Remediation requires block deletion or `bucket rewrite`.
- Two or more Compactors are halted simultaneously.
- Halt persists after one round of remediation + restart.
- Store Gateway P95 query latency for the affected tier is degraded.
- The cause looks like a StorageGRID-side issue (engage StorageGRID on-call in parallel).

**Escalate to incident commander (SEV1) if:**

- Multiple planes' Compactors halt within the same window.
- Tenant-visible query degradation > 15 min.
- Any data deletion is being considered.

---

## 9. Communication template

```
Incident: Thanos Compactor halt — bucket <plane>-<tier>
Severity: SEV2 (or SEV1, justification)
Start time: <UTC>
Customer impact: Long-term retention deferred; no data loss; query latency normal.
                 (Or, if SEV1, specify the degradation.)
Cause: <one of §4 categories>
Remediation: <what was applied>
Next update: <time>
```

Tenant-visible only if §8 SEV1 criteria are hit. Otherwise this is internal.

---

## 10. Post-incident

Required artifacts in the incident ticket:

- The `/tmp/compactor-halt-*.log` capture.
- The `/tmp/bucket-inspect-*.txt` capture.
- ULIDs of any blocks marked, rewritten, or deleted (and the `--details` string used).
- Classification: one of §3.2 categories (used for trend analysis).
- Time-to-detect, time-to-mitigate.

Required follow-ups:

- If category was Overlap (§4.1): file defect on Receive dedup config.
- If category was OOM (§4.5): file defect on the tenant's cardinality quota path.
- If category was Auth (§4.7): post-mortem on the change management process that caused it.
- If category was Unknown (§4.10): update this runbook with a new category before closing the incident.

---

## 11. Known footguns specific to our deployment

- **NetApp StorageGRID `LIST` slowness at scale** (`phase0-poc-sizing.md` §6.2 and §11.2) can present as `context deadline exceeded` (§4.8). Check StorageGRID `LIST` latency before assuming Compactor pathology.
- **mTLS cert rotation** (PRD §11.1) can cause §4.7 if cert-manager rotates a cert the Compactor pod hasn't reloaded. Compactor needs SIGHUP or restart on cert change — current Helm bundle handles this via a reloader sidecar.
- **Multiple tier-per-plane buckets share the same StorageGRID endpoint**, so a slow StorageGRID will halt several Compactors at once. This is the most likely path to a SEV1.

---

*End of runbook v0.1. Update this file on every incident — runbooks rot fast.*
