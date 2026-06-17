# Runbook — mTLS Cert Rotation Failure

**Severity:** SEV3 if renewal failed but cert is still valid for > 7 days. SEV2 if < 7 days or one cluster is actively failing writes. **SEV1** if (a) > 5 clusters are affected by a common cause, (b) Receive's own server cert is expired/expiring < 24h, (c) StorageGRID endpoint cert is invalid, or (d) the internal CA itself is degraded.
**On-call owner:** Observability SRE squad. **Joint with PKI team** for CA-level scope. **Joint with StorageGRID team** for endpoint cert scope.
**Last updated:** 2026-06-16
**Companion docs:** `prd.md` §11 (security, mTLS); `phase0-poc-sizing.md` §5.2 (cert-manager in onboarding); all four other runbooks (cert rotation is a named footgun in each).

---

## 0. TL;DR (read this first, every time)

1. **An expired cert is the loudest possible silent failure.** Edge Prometheus retries for 2h then drops samples. The cluster looks fine; ingest is silently dying.
2. **Never disable cert validation on Receive, even "for a minute."** That opens the door to unauthenticated data injection. Bridge with a real cert (§7), don't bypass.
3. **The fix is almost always "issue a new cert correctly," not "make Receive accept the old one."** Make the chain right; don't loosen the check.
4. **Mass-affected scope = CA scope.** If > 5 clusters are failing simultaneously with similar errors, stop touching individual clusters and go upstream to the CA.
5. **Never rotate certs during a hashring rebalance, a Compactor incident, or a cardinality incident on the same plane.** Cross-runbook conflict — one at a time, full validation between.

---

## 1. Scope — what this runbook covers

The mTLS chain has three independent legs. A failure can be in any leg:

```
   Edge cluster                    Plane Receive                  StorageGRID
   ┌──────────────┐                ┌───────────────┐              ┌────────────┐
   │ Prometheus   │                │ Receive       │              │ S3 endpoint│
   │ + client cert│ ──remote_write→│ + server cert │ ──reads/PUTs→│ + endpoint │
   │ (mTLS pair)  │                │ + client CA   │              │   cert     │
   └──────────────┘                └───────────────┘              └────────────┘
        │                                  │                            │
   ┌────▼────────┐                  ┌──────▼────────┐            ┌──────▼─────┐
   │ cert-manager│                  │ cert-manager  │            │ StorageGRID│
   │ + Vault PKI │                  │ + Vault PKI   │            │  team owns │
   └─────────────┘                  └───────────────┘            └────────────┘
```

| Failure leg | Class | Mitigation path |
| --- | --- | --- |
| Edge cluster's client cert expired / renewal stuck | Single-cluster client cert | §5.A |
| Many clusters' client certs failing simultaneously | Mass client / CA issue | §5.B |
| Receive's own server cert expired | Server cert | §5.D |
| Internal CA itself is broken (Vault / Venafi outage) | CA outage | §5.C |
| StorageGRID endpoint cert invalid | StorageGRID cert | §5.E |
| Cert rotated successfully but workload didn't reload | Reload failure | §5.F |
| Cert has wrong SAN/CN (cert-manager misconfigured) | Issuance content error | §5.G |
| Clock skew makes valid cert look expired/not-yet-valid | Clock | §5.H |

**Not in scope here** (different runbooks):
- Receive write-path errors not caused by TLS → `receive-hashring-rebalance.md` §9.
- Compactor halt due to bucket auth → `compactor-halt.md` §4.7 (which often points here for diagnosis).
- Meta-stack cert expiry → same procedures, but apply via the meta cluster's contexts; cross-reference `meta-monitoring-outage.md` §5.

---

## 2. Background — refresher on our deployment

- **Internal CA:** Vault PKI (per PRD §11; Venafi alternative still open per PRD §20).
- **cert-manager** in every cluster (edge + plane + meta) pulls certs via Vault PKI issuer.
- **Cert TTL:** ≤ 90 days. Renewal triggers at **2/3 of validity** (~60 days for a 90-day cert). This gives 30 days of "renewal failed but cert still valid" headroom — most of this runbook lives in that window.
- **Receive validates client cert SAN** against the `THANOS-TENANT` header. Wrong SAN = rejection at the auth layer, not the TLS layer. Two different error signatures.
- **Per-plane Receive endpoint** has its own server cert, also from internal CA. Renewal handled by cert-manager in the plane K8s cluster.
- **StorageGRID endpoint cert** is owned by the StorageGRID team and is on a different rotation cadence. Not under cert-manager control.

---

## 3. Detection — alerts that page this runbook

| Alert | Condition | Severity |
| --- | --- | --- |
| `CertRenewalFailing` | `certmanager_certificate_ready_status{condition="False"} == 1` for 1h | SEV3 |
| `CertExpiringSoon21d` | Cert expires < 21 days | SEV3 |
| `CertExpiringSoon7d` | Cert expires < 7 days | SEV2 |
| `CertExpiringSoon24h` | Cert expires < 24h | **SEV2 escalate** |
| `CertExpired` | Cert expired (any) | **SEV1** if it's an ingress-path cert |
| `EdgeRemoteWriteTLSError` | `prometheus_remote_storage_failed_samples_total` rising with TLS errors in logs | SEV2 |
| `ReceiveTLSHandshakeFail` | `thanos_receive_*_errors` with `tls` / `x509` substring in logs | SEV2 |
| `ManyCertsFailing` | ≥ 5 certs in `Ready=False` simultaneously | **SEV1 — CA-likely** |
| `ReceiveServerCertExpiring24h` | Receive's own cert | **SEV1** |
| `StorageGRIDCertExpiring7d` | StorageGRID endpoint cert | SEV2, page StorageGRID team |
| `VaultPKIDown` (from PKI's own monitoring, not ours) | CA unreachable | **SEV1 cross-team** |

> **Key timing note:** the 30-day window between "renewal triggered" and "cert expired" is your runway. Most cert incidents become incidents because alerts fired during business hours, weren't actioned, and now the cert is < 24h.

---

## 4. Triage — first 10 minutes

### 4.1 Determine scope FIRST — single, mass, or server-side?

This is the single most important triage step. Mass-scope and CA-scope incidents cannot be fixed at the cluster level; trying to wastes the runway.

```bash
# Across all clusters (run from a context that can reach all of them, or query meta-stack)
# Count of certs not Ready
sum by (cluster) (certmanager_certificate_ready_status{condition="False"})

# Same, but where expiry is < 7d
sum by (cluster) (
  (certmanager_certificate_expiration_timestamp_seconds - time() < 7*86400)
  * on(cluster, name, namespace) certmanager_certificate_ready_status{condition="False"}
)
```

| Count of clusters affected | Classification | Path |
| --- | --- | --- |
| 1 cluster | **Single-cluster** | §5.A |
| 2–5 clusters with different timing | Single-cluster, multiple at once | §5.A in parallel |
| ≥ 5 clusters with similar timing | **Mass / CA-likely** | §5.B → §5.C |
| Receive itself (server cert) | **Server-side** | §5.D |
| StorageGRID endpoint | **External cert** | §5.E |
| All cert types failing at once across regions | **CA outage** | §5.C |

### 4.2 Classify the error signature

For a single affected cluster, the error message tells you what failed:

```bash
# On the affected edge cluster
kubectl -n monitoring logs prometheus-0 --tail=200 | grep -iE 'tls|x509|certificate|handshake'
```

| Log signature | Class | Jump to |
| --- | --- | --- |
| `tls: bad certificate` (from Receive side) | SAN/CN mismatch — wrong cert issued | §5.G |
| `x509: certificate has expired or is not yet valid` | Expired OR clock skew | §5.A or §5.H |
| `x509: certificate signed by unknown authority` | CA chain wrong (Receive missing CA bundle, OR CA was rotated) | §5.C |
| `tls: handshake failure` (generic) | Could be cipher mismatch (rare), TLS version, or cert problem | inspect cert manually (§9) |
| `remote_write status=401` or `403` (not TLS) | SAN matched no tenant — issuance content error | §5.G |
| `connection refused` / `no route` | Not a cert issue — network. Different runbook. | out of scope |

### 4.3 Confirm cert state directly

Never trust the alert — verify with the actual cert object:

```bash
# cert-manager view
kubectl -n monitoring get certificate <name> -o yaml
kubectl -n monitoring describe certificate <name>      # has Events
kubectl -n monitoring get certificaterequest -o wide   # shows recent renewal attempts

# Cert content (mounted in workload)
kubectl -n monitoring exec prometheus-0 -- \
  openssl x509 -in /etc/prometheus/certs/tls.crt -noout -subject -issuer -dates -ext subjectAltName
```

Capture:
- **Not Before / Not After** dates (expiry).
- **Subject** and **Subject Alternative Name** (must contain the cluster ID / tenant).
- **Issuer** (must match current CA chain).

---

## 5. Mitigation by failure class

### 5.A Single-cluster client cert — renewal stuck or expired

Most common case. cert-manager couldn't renew; usually a transient issue.

1. **Inspect cert-manager state:**

   ```bash
   kubectl -n monitoring describe certificate <name>
   # Events section is the smoking gun.
   ```

2. **Common causes & remediation:**

   | Event message | Cause | Fix |
   | --- | --- | --- |
   | `Failed to wait for order resource ... pending` | CA was slow / rate-limited | Retry: delete the CertificateRequest, cert-manager creates a new one |
   | `Issuing certificate failed: <auth error>` | Vault token expired or role permissions changed | PKI team fix; see §5.C |
   | `Waiting for cert issuance` (stuck > 1h) | cert-manager controller stuck | Restart cert-manager controller in that cluster |
   | `Validation: SAN ... is forbidden` | Vault PKI role doesn't allow this SAN | §5.G |
   | (No recent events) | cert-manager didn't fire renewal | Force renew (below) |

3. **Force renewal:**

   ```bash
   # Delete the existing CertificateRequest so cert-manager re-issues
   kubectl -n monitoring delete certificaterequest -l cert-manager.io/certificate-name=<name>
   # OR annotate the Certificate to trigger immediate renewal
   kubectl -n monitoring annotate certificate <name> cert-manager.io/issue-temporary-certificate=true --overwrite
   kubectl -n monitoring annotate certificate <name> "cert-manager.io/force-renew=$(date +%s)" --overwrite
   ```

4. **If the cert is already expired AND the cluster's ingest is failing:** apply a bridge cert per §7 to restore ingest while you debug cert-manager. Edge Prometheus has been retrying — once ingest works, the WAL drains, and you've absorbed the outage *if* you're under the 2h WAL window.

5. **Validate (§8).**

### 5.B Mass renewal — many clusters at once

If you see ≥ 5 clusters failing renewal in the same window, **stop the per-cluster fix loop**. The cause is upstream.

1. **Check if it's a renewal cliff:** were many of these certs issued during the same onboarding wave?

   ```promql
   # Buckets of cert NotBefore dates — clusters issued together renew together
   histogram_quantile(0.5,
     sum by (le) (
       count by (le) (
         certmanager_certificate_expiration_timestamp_seconds - 90*86400
       )
     )
   )
   ```

   A spike in the same hour = renewal cliff. The CA is being hammered with simultaneous renewal requests.

2. **Mitigation for a cliff:**
   - PKI team raises the CA's rate limit / scales the Vault PKI backend temporarily.
   - **Stagger future renewals by jittering the TTL** on next issuance (see §13 footgun on bulk onboarding).
   - **Do NOT** issue bridge certs for all affected clusters by hand — automate or batch via cert-manager only.

3. **If not a cliff, check for CA-side error:** all clusters seeing the same error message = §5.C.

### 5.C CA outage (Vault PKI / Venafi degraded)

The CA is the entire reason the rest works. When it's down, no cluster can renew.

1. **Page PKI team as SEV1.** This is their incident; we are an affected dependent.
2. **Assess our runway:** the cert closest to expiry across the fleet is your time budget.

   ```promql
   # Time to first cert expiry across the fleet
   min(certmanager_certificate_expiration_timestamp_seconds - time())
   ```

   - > 7 days: SEV2, calmly wait for PKI to recover.
   - 24h – 7 days: SEV1, escalate.
   - < 24h: **incident commander**, prepare for write outages.

3. **Do NOT** install a custom CA in Receive's trust bundle to bypass the dependency. This is the cert-incident equivalent of "disable validation" — same hard rule, same reason.
4. **If CA outage threatens to outlast the runway**, the only sanctioned path is:
   - PKI team activates DR CA (separate root, pre-distributed trust).
   - We update Receive's CA bundle ConfigMap to add the DR CA.
   - cert-manager issuer config updated to point at DR CA.
   - Clusters re-issue under DR CA.

   This is a **multi-hour planned activity** even when rehearsed — start before the runway window closes, not after.

### 5.D Receive's own server cert expired or expiring

Server cert is mounted on the Receive pods. When it expires, **every cluster's `remote_write` breaks at once.**

1. **This pages as SEV1** regardless of how close to expiry you catch it.
2. **Inspect:**

   ```bash
   kubectl -n thanos exec deploy/thanos-receive-${PLANE}-${TIER} -- \
     openssl x509 -in /etc/thanos/server-tls/tls.crt -noout -subject -dates
   ```

3. **Force renewal via cert-manager in the plane cluster** (§5.A force-renew). Receive watches the mounted secret via the reloader sidecar; it should reload within 30s.
4. **If cert-manager fails:** issue a bridge server cert (§7), mount it, restart Receive pods one at a time per `receive-hashring-rebalance.md` §7 (rolling, `maxUnavailable: 1`).
5. **Validate (§8).** Specifically: pick 3 clusters known to have valid client certs and confirm their `remote_write` is successful.

### 5.E StorageGRID endpoint cert

StorageGRID's S3 endpoint has its own cert, owned by the StorageGRID team. When it's invalid, **Receive's writes to object storage AND Store Gateway's reads break.**

1. **Page StorageGRID team as the primary on-call.** This is their cert.
2. **Confirm the problem is StorageGRID-side:**

   ```bash
   # From inside any plane component
   kubectl -n thanos exec deploy/thanos-receive-${PLANE}-${TIER} -- \
     openssl s_client -connect <storagegrid-endpoint>:443 -servername <name> </dev/null 2>/dev/null \
     | openssl x509 -noout -dates -subject -issuer
   ```

3. **Our short-term impact:**
   - Receive accumulates blocks in WAL but can't upload → eventually disk full.
   - Store Gateway serves what's already cached + index, but loses access to new blocks.
   - Compactor halts on first read (`compactor-halt.md` §4.7).

4. **Our containment:**
   - Resize Receive PVC if the StorageGRID outage will be long (raise from 200 GB → 400 GB to extend the WAL window beyond 2h).
   - **Do NOT** add the new cert to Receive's trust bundle without StorageGRID-team confirmation that the cert is legitimate (and not, e.g., a misconfiguration that exposes the endpoint).

5. **Post-incident:** add the StorageGRID cert expiry to *our* alerts via meta-stack — it's not our cert but it's our dependency.

### 5.F Cert rotated but workload didn't reload

Symptom: cert-manager shows the cert renewed; new secret has new content; **but the workload is still using the old cert in memory.**

This is the canonical "reloader didn't reload" failure. cert-manager issues to a Kubernetes Secret; the workload pod mounts the Secret; a sidecar (e.g., `stakater/reloader`, or the Thanos reloader) must trigger a pod restart or SIGHUP.

1. **Confirm the disconnect:**

   ```bash
   # On the workload pod — what does it actually have loaded?
   kubectl -n thanos exec <pod> -- openssl x509 -in /path/to/tls.crt -noout -dates
   # vs.
   # What's in the Secret?
   kubectl -n thanos get secret <name> -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates
   ```

   Different `Not Before` = the reloader missed it.

2. **Force a reload:**

   ```bash
   # Preferred: SIGHUP if the workload supports it (Receive, Querier do)
   kubectl -n thanos exec <pod> -- kill -HUP 1

   # Fallback: restart the pod (rolling, maxUnavailable: 1 for Receive)
   kubectl -n thanos delete pod <pod>
   ```

3. **Post-incident:** the reloader sidecar is broken. File a defect — it will fail again next rotation. Don't accept "I'll just restart pods manually next time."

### 5.G Wrong cert issued (SAN/CN mismatch)

cert-manager issued a cert, but it has the wrong SAN/CN, so Receive's auth layer rejects it.

1. **Inspect the rejected cert and the expected SAN:**

   ```bash
   kubectl -n monitoring exec prometheus-0 -- \
     openssl x509 -in /etc/prometheus/certs/tls.crt -noout -ext subjectAltName
   # Compare to the cluster's expected SAN from the onboarding manifest:
   grep -A2 'commonName\|dnsNames' /repo/onboarding/clusters/<cluster-id>.yaml
   ```

2. **Common causes:**
   - Certificate manifest in git has a typo.
   - Vault PKI role's `allowed_domains` doesn't include the expected SAN.
   - Cluster ID changed (e.g., re-onboarded under a different name) but the Certificate CR wasn't updated.

3. **Fix in git, not live:**
   - Update the Certificate CR via PR.
   - Flux reconciles, cert-manager re-issues.
   - **Do NOT** kubectl-edit the Certificate live — it will be overwritten on next sync and you've masked the bug.

4. **For mass SAN mismatches** (e.g., a Vault PKI role policy change broke all clusters): treat as §5.C CA-class — PKI team must roll back the role change.

### 5.H Clock skew

Cert appears expired or "not yet valid" but the dates look fine. The cluster's clock is wrong.

1. **Check clock on the failing pod:**

   ```bash
   kubectl -n monitoring exec prometheus-0 -- date -u
   # Compare to a trusted source
   ```

2. **If skew > 30s:** NTP is failing on the node. Engage K8s platform on-call for time sync; we don't fix node-level NTP.
3. **Do NOT** issue a cert with an early Not-Before to "work around" clock skew. Fix the clock.

---

## 6. Cross-runbook conflict — read this before any cert work

Cert rotation can interact destructively with other in-flight changes:

| If this is happening | Cert action allowed? | Why |
| --- | --- | --- |
| Hashring rebalance on this plane (`receive-hashring-rebalance.md`) | **No** | Pod restarts collide; reload races |
| Cardinality bomb on this plane (`cardinality-bomb.md`) | **No** | Receive may not be in a state to reload cleanly |
| Compactor halt on this plane (`compactor-halt.md`) | Only if cert is the cause | Otherwise sequence: fix Compactor first |
| Read-path saturation (`querier-oom-and-frontend-queue.md`) | Querier-only certs: yes; Receive cert: no | Read path is more forgiving |
| Meta-monitoring outage (`meta-monitoring-outage.md`) | **No** | You'll lose visibility into whether rotation worked |

The general rule from the other runbooks restated: **one change at a time, with full validation between.** A "small cert fix" during another incident is the source of multi-hour post-mortems.

---

## 7. Bridge cert issuance (emergency manual cert)

When cert-manager is broken and a workload's cert has expired (or will within the hour), issue a manual cert as a bridge while you debug.

**A bridge cert is real, signed by the same internal CA, just issued by hand.** It is *not* a self-signed workaround and *not* a relaxation of validation.

### 7.1 Procedure

1. **Get authorization.** Bridge issuance requires L3 sign-off in writing (chat is fine). Capture in the incident ticket.
2. **Generate CSR with the correct SAN:**

   ```bash
   # Match the SAN that cert-manager would have used
   openssl req -new -nodes -newkey rsa:2048 \
     -keyout /tmp/bridge.key -out /tmp/bridge.csr \
     -subj "/CN=<cluster-id>" \
     -addext "subjectAltName=DNS:<expected-san>"
   ```

3. **Submit to Vault PKI directly** (PKI team executes; we provide the CSR):

   ```bash
   vault write pki/sign/<role> csr=@/tmp/bridge.csr ttl=72h
   # Capture certificate and ca_chain from output.
   ```

   **Hard rule:** bridge TTL ≤ 72h. Never longer. The bridge exists to buy debugging time, not to replace cert-manager.

4. **Install into the workload as a Secret:**

   ```bash
   kubectl -n <ns> create secret tls <name>-bridge \
     --cert=/tmp/bridge.crt --key=/tmp/bridge.key
   # Patch the workload to mount the bridge secret instead of the original.
   ```

5. **Restart the workload** to pick up the bridge.
6. **Open a calendar reminder for 48h** before bridge expiry. Bridge expiry while still in use = the original incident, second take.
7. **Cleanup once cert-manager is fixed:** revert the workload to the cert-manager-managed Secret. Delete the bridge Secret. Confirm cert-manager is producing valid certs and the workload picked them up. **Document the bridge in the active-shields registry** (parallel to other runbooks' shield registries).

### 7.2 Bridge cert hard rules

- TTL ≤ 72h. No exceptions.
- Same SAN as the cert it replaces. Don't take the opportunity to "fix" SANs in an incident.
- Same CA chain. Never use a different issuer.
- L3 approval required, captured in writing.
- Listed in active-shields registry until removed.
- Removed within 24h of cert-manager being confirmed healthy.

---

## 8. Validation — required to close any cert incident

A cert incident is **not done** until all of these hold for 30 consecutive minutes:

| Check | Threshold | Why |
| --- | --- | --- |
| All affected `certmanager_certificate_ready_status == 1` | All | Renewal pipeline working |
| Cert expiry > 30 days on every affected cert | All | Real renewal, not bridge |
| All bridges revoked / removed | None remain | No hidden 72h timer |
| Edge `prometheus_remote_storage_failed_samples_total` flat for affected clusters | No new failures | Ingest restored |
| Receive `thanos_receive_forward_requests_total{result="error"}` < 0.1% | Below threshold | Auth layer accepting |
| End-to-end test: a known-clean cluster successfully renews and reloads | Pass | Reloader chain proven |
| For server-cert incidents: at least 3 different clusters successfully `remote_write` to the Receive endpoint | Pass | Server chain proven from multiple sources |
| For CA incidents: PKI team confirms CA healthy independently | Confirmed | Upstream is real |

If any check fails at the 30-min mark, the incident is not done.

---

## 9. Tools cheat sheet

```bash
# === cert-manager state ===
kubectl -n <ns> get certificate
kubectl -n <ns> get certificaterequest -o wide
kubectl -n <ns> describe certificate <name>

# Force a renewal
kubectl -n <ns> annotate certificate <name> "cert-manager.io/force-renew=$(date +%s)" --overwrite

# === Cert content inspection ===
# In-cluster (what's actually mounted)
kubectl -n <ns> exec <pod> -- openssl x509 -in /path/to/tls.crt -noout -subject -issuer -dates -ext subjectAltName

# In the Secret (what cert-manager wrote)
kubectl -n <ns> get secret <name> -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates -subject -ext subjectAltName

# Over the wire (what the server is actually presenting)
openssl s_client -connect <host>:<port> -servername <host> </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates

# === cert-manager controller logs ===
kubectl -n cert-manager logs deploy/cert-manager --tail=200 | grep -i <cert-name>

# === Force reload ===
kubectl -n <ns> exec <pod> -- kill -HUP 1
kubectl -n <ns> rollout restart deploy/<name>

# === Vault PKI (PKI team operates; we observe) ===
vault read pki/cert/<serial>
vault list pki/certs
```

---

## 10. Escalation

**Escalate to L3 (observability platform lead) if:**
- Bridge cert issuance is required (mandatory sign-off, §7).
- The cert chain (CA bundle) on Receive needs to change.
- Cert-manager controller itself is failing in multiple clusters.
- Reloader sidecar is silently missing rotations (§5.F).

**Escalate to incident commander (SEV1) if:**
- Receive's server cert is expiring < 24h (§5.D).
- CA outage with < 24h to first cert expiry (§5.C).
- > 5 clusters affected by a common cause.
- StorageGRID cert invalid AND Receive is hours away from WAL exhaustion.
- Cross-runbook conflict (§6) requires deferring cert action despite imminent expiry.

**Cross-team paging:**
- **PKI team** for any CA-scoped incident (§5.C, §5.G policy issues, bridge issuance).
- **StorageGRID team** for §5.E.
- **K8s platform on-call** for clock skew (§5.H) and any node-level NTP issue.

---

## 11. Communication template

**Internal-only unless tenant ingest is failing or expected to fail.**

```
Incident: mTLS cert rotation failure
Scope: <single cluster X | N clusters | Receive server cert plane Y | CA outage | StorageGRID endpoint>
Severity: <SEV1/2/3>
Detected: <UTC>
Time to first expiry: <hours / days>
Tenant impact: <None yet | Cluster X ingest failing since UTC | imminent if not resolved by UTC>
Mitigation: <force-renewing | bridge cert issued, expires UTC | awaiting PKI team for CA recovery>
Bridge in place? <Yes — INC-XXXX, expires UTC | No>
Next update: <time>
```

**Tenant-visible escalation** if and only if:
- A tenant's cluster is actively dropping samples for > 30 min and the tenant has not been told.
- Receive server cert outage is expected to last > 30 min.
- Bridge cert TTL is approaching and renewal isn't yet working.

---

## 12. Post-incident

Required artifacts:

- The specific cert(s) involved (name, namespace, cluster, SAN).
- cert-manager events (`kubectl describe certificate` capture).
- Root cause classified into §5.A–§5.H.
- Bridge cert serial number and revocation evidence (if §7 was used).
- Timeline: first renewal failure → first alert fire → first action → mitigation → validation pass.

Required follow-ups:

- **If §5.A (single-cluster):** check if other clusters use the same cert-manager version / config — likely candidates for the same failure.
- **If §5.B (renewal cliff):** propose TTL jitter for next onboarding wave (e.g., issue first cert with TTL between 60–90d at random).
- **If §5.C (CA outage):** review DR CA readiness with PKI team. If we'd have hit the runway, the DR readiness is too thin.
- **If §5.D (server cert):** the alert threshold (24h) was too short — bump to 7d minimum given blast radius.
- **If §5.F (reloader):** defect on the reloader sidecar. Add a CI check: rotate test cert, verify reload.
- **If §5.G (wrong SAN):** Vault PKI role audit + CI check on Certificate CRs (lint SAN against expected pattern).
- **If §5.H (clock skew):** node-level NTP alert added.
- **If a bridge was used:** confirm registry entry removed; verify the original cert path is working.

---

## 13. Known footguns specific to our deployment

- **The greenfield bulk-onboarding wave is the #1 renewal-cliff risk.** If we onboard 100 clusters in a week, they all renew within the same week ~60 days later. Onboarding tooling MUST jitter the initial TTL (e.g., 60–90d random) so renewals spread. This is a Phase 0 work item — track explicitly.
- **Reloader sidecar drift:** the sidecar's version matters. An old reloader silently misses Secret updates that newer cert-manager versions write differently. Quarterly fire drill: rotate a non-production cert, verify reload across all component types (Receive, Querier, Store Gateway, Compactor, edge Prom, meta components).
- **CA chain bundle on Receive is a ConfigMap.** When the internal CA's chain changes (intermediate added, root rotated), this ConfigMap MUST be updated AHEAD of any cert issued under the new chain. Order: distribute new CA bundle → wait for all Receives to reload → then PKI starts issuing under new chain. Skipping the wait = all writes reject for "unknown authority."
- **StorageGRID team does not page us proactively** about their endpoint cert. We must add it to our own meta-stack alerting: probe the endpoint and parse the cert dates. Track as a Phase 1 work item.
- **Cross-runbook conflict (§6) is the most common multi-hour incident multiplier.** A "small cert fix" during an unrelated hashring rebalance has been the post-mortem subject in similar deployments. Treat §6 as a hard gate.
- **Vault PKI vs Venafi (still open in PRD §20):** procedures above assume Vault. If we land on Venafi, §5.A force-renewal mechanics and the bridge issuance procedure (§7) need to be rewritten — Venafi's API surface and policy model differ.
- **Meta-stack uses the same internal CA as primary plane.** If we don't stagger their rotation cadence by ~12h, a CA outage takes both down. PRD §16 invariant ("meta-stack must never depend on the primary plane") is *not* a defense against a shared CA outage — it's a defense against a *primary plane outage*. Document this nuance; it's been misunderstood in similar deployments.

---

*End of runbook v0.1. Cert incidents are loud silent failures — the alerts fire weeks in advance; the on-call cost is missing those alerts, not the technical fix.*
