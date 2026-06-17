# Active Shields Registry

**Purpose:** Track every emergency read-path or cert-path shield currently in production. A shield is any temporary configuration that limits the read path, alters cert validation, or substitutes a hand-issued cert for an automated one.

**Source runbooks:**
- `querier-oom-and-frontend-queue.md` §5 (read-path shields: rate limits, step floors, matcher rejects, per-query caps, scale-ups) — adds entries here.
- `mtls-cert-rotation-failure.md` §7 (bridge certs) — adds entries here.

**The rule:** every shield MUST have an entry in §3 within 10 minutes of being applied in production. Entries are moved to §4 when reverted. No exceptions — an undocumented shield is a hidden policy change and (for bridge certs) a hidden expiry timer.

---

## 1. Schema

| Column | Meaning |
| --- | --- |
| `ID` | `SHIELD-YYYYMMDD-NNN` — assigned at creation, immutable |
| `Applied` | UTC timestamp the shield became active |
| `Sunset` | UTC timestamp by which the shield MUST be removed (defaults per §1.1) |
| `Type` | One of the categories in §1.1 |
| `Scope` | Which plane(s), tenant(s), component(s) |
| `Setting` | Concrete value changed (old → new) |
| `Incident` | INC-XXXX that triggered the shield |
| `PR` | Git PR for the config change (Flux-managed) |
| `Revert PR` | Git PR for the revert (opened before incident close, per source runbooks) |
| `Owner` | Named SRE responsible for sunset |
| `L3 approval` | UTC + name of L3 approver where required (see §1.1) |
| `Status` | `active` \| `awaiting-revert-merge` \| `revert-validated` \| `removed` |
| `Notes` | One-line reason. |

### 1.1 Shield types and default sunsets

| Type | Source | Default sunset | L3 approval required? |
| --- | --- | --- | --- |
| `qfe-tenant-rate-limit` | qfe runbook §5.3 | 24h after tenant fix verified | No, but escalation if > 7d |
| `qfe-step-floor` | qfe runbook §5.4 | At incident close | No |
| `qfe-matcher-reject` | qfe runbook §5.5 | At incident close | No |
| `querier-max-samples` | qfe runbook §5.6 | At incident close (breaks legitimate queries) | No |
| `querier-timeout-lowered` | qfe runbook §5.6 | At incident close | No |
| `querier-scale-up` | qfe runbook §5.8 | 24h, then let HPA drain | No |
| `bridge-cert-client` | cert runbook §7 | TTL ≤ 72h, removed within 24h of cert-manager healthy | **Yes** |
| `bridge-cert-server` | cert runbook §7 (Receive server cert) | TTL ≤ 72h | **Yes** |
| `ca-bundle-augmented` | cert runbook §5.C (DR CA path) | When primary CA restored | **Yes** |

A shield outside these categories means a new failure mode was discovered — update this table as part of the post-incident.

---

## 2. Process

### 2.1 Adding an entry (within 10 minutes of the shield landing)

1. Assign the next sequential `SHIELD-YYYYMMDD-NNN` ID.
2. Open a PR adding the row to §3 alongside the PR that ships the shield config.
3. Both PRs merge as a pair. A shield config merged without a registry entry is in violation of qfe runbook §8 rule 7 or cert runbook §7.2.
4. If the type requires L3 approval (§1.1), capture approval timestamp + approver in the row before the config PR merges.

### 2.2 Opening the revert PR — required before incident close

Per qfe runbook §6 and cert runbook §7.2, the revert PR for the shield must be **opened before the incident is closed**, not after. The PR can be in draft if validation is still pending, but it must exist.

- Add the revert PR number to the `Revert PR` column.
- Status moves to `awaiting-revert-merge`.

### 2.3 Removing an entry

1. Confirm sunset criteria from §1.1 are met (incident closed, tenant fix landed, cert-manager healthy, etc.).
2. Merge the revert PR.
3. Validate per the source runbook (qfe §11 or cert §8). For bridge certs: confirm the workload is loading the cert-manager-issued cert, not the bridge.
4. After 24h of clean state, move the entry from §3 to §4 with `Removed` timestamp.

### 2.4 Daily check on bridge certs

Bridge certs have hard 72h ceilings. Stale bridges create the original incident, second take.

For every `bridge-cert-*` entry in §3:
- Time-to-expiry < 24h: page the owner.
- Time-to-expiry < 6h: SEV2; if the underlying cert-manager issue isn't resolved, issue a fresh bridge with new L3 approval. Do NOT extend the original — that's a precedent that destroys the 72h cap.

### 2.5 Weekly review (every Monday, SRE squad)

For every entry in §3:
- Is the shield still needed? If yes, why hasn't the root fix landed?
- Is the sunset realistic?
- Are there entries older than 7 days? Mandatory L3 review per qfe runbook §10.

### 2.6 L3 review triggers

- Any non-bridge entry in §3 with `Applied + 7 days < now` (per qfe runbook §10).
- Any `bridge-cert-*` entry approaching its 72h ceiling without a path to cert-manager recovery.
- Any `qfe-tenant-rate-limit` on the same tenant ≥ 3 times in 30 days (chronic pattern).
- Any `ca-bundle-augmented` entry, regardless of age (high-risk state).

### 2.7 Quarterly trend review

- Recurring shield types → propose as platform-wide policy. E.g., a `qfe-step-floor` that's been useful in three incidents → ship as a permanent default (qfe runbook §11 follow-up).
- Recurring tenants on `qfe-tenant-rate-limit` → consider hashring partition (see `receive-hashring-rebalance.md` §8) or quota tier change.
- Bridge cert usage → reflects cert-manager / Vault PKI reliability. > 2 bridges per quarter is a signal to harden the renewal pipeline.

---

## 3. Active entries

| ID | Applied | Sunset | Type | Scope | Setting | Incident | PR | Revert PR | Owner | L3 approval | Status | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| *(no active entries)* | | | | | | | | | | | | |

---

## 4. Recently removed (last 90 days)

Audit trail. Entries older than 90 days are pruned from this file; git history retains the full record.

| ID | Applied | Removed | Type | Scope | Setting | Incident | Owner | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| *(no recent removals)* | | | | | | | | |

---

## 5. Example entries (DO NOT USE AS TEMPLATE — illustration only)

| ID | Applied | Sunset | Type | Scope | Setting | Incident | PR | Revert PR | Owner | L3 approval | Status | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| SHIELD-20260612-001 | 2026-06-12T08:14Z | 2026-06-13T08:14Z | qfe-tenant-rate-limit | plane: poc-eu1; tenant: risk-pricing | max_queries_per_tenant: 14 → 4 | INC-4412 | obs-config#831 | obs-config#838 (draft) | a.dupont | n/a | active | Dashboard auto-refresh storm; tenant patching panel |
| SHIELD-20260601-002 | 2026-06-01T22:47Z | 2026-06-04T22:47Z | bridge-cert-client | cluster: trading-fra-prod-01 | bridge cert TTL 72h | INC-4377 | obs-config#820 | obs-config#823 | m.laurent | 2026-06-01T22:42Z, j.bernard | revert-validated | cert-manager stuck on Vault token expiry; resolved 2026-06-02T11:00Z |
| SHIELD-20260520-003 | 2026-06-12T16:30Z | At incident close | qfe-step-floor | plane: poc-eu2 | min_step: none → 10s | INC-4415 | obs-config#834 | obs-config#834 (same PR, revert commit) | s.moreau | n/a | awaiting-revert-merge | Subquery bomb; recommended as permanent policy in post-incident |

---

## 6. Cross-registry rule

Some incidents result in BOTH a drop (write-path) and a shield (read-path). For example, a cardinality bomb that also produced a runaway recording rule will have:
- A `DROP-*` entry in `active-drops.md` for the edge drop.
- A `SHIELD-*` entry here for the disabled rule.

Both entries reference the same `INC-XXXX`. Closing the incident requires both registries to be cleaned up.

---

*Registry v0.1. Update on every shield, every revert. Drift here = hidden policy change. For bridge certs, drift = imminent re-incident.*
