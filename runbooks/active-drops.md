# Active Drops Registry

**Purpose:** Track every emergency write-path drop currently in production. A drop is any rule that prevents tenant data from being ingested — edge relabel drops, label drops, tenant-level rate limits, ingress-level isolations.

**Source runbooks:**
- `cardinality-bomb.md` §5.1 (edge drop rules) — adds entries here.
- `cardinality-bomb.md` §4.4 (ingress isolation) — adds entries here.
- `cardinality-bomb.md` §5.2 (Receive rate limit) — adds entries here.

**The rule:** every emergency drop MUST have an entry in §3 within 10 minutes of the change being merged. Entries are moved to §4 when reverted. No exceptions — an undocumented drop is hidden data loss.

---

## 1. Schema

| Column | Meaning |
| --- | --- |
| `ID` | `DROP-YYYYMMDD-NNN` — assigned at creation, immutable |
| `Applied` | UTC timestamp the drop became active in production |
| `Sunset` | UTC timestamp by which the drop MUST be removed (default 14 days from `Applied` per cardinality-bomb.md §8 rule 9) |
| `Type` | One of: `edge-label-drop`, `edge-metric-drop`, `receive-rate-limit`, `ingress-tenant-block` |
| `Scope` | Where the drop applies: cluster(s), plane(s), tenant |
| `Pattern` | The actual rule content (metric, label, or tenant blocked) |
| `Incident` | INC-XXXX that triggered the drop |
| `PR` | Git PR that committed the drop (Flux-managed, never live-edited) |
| `Owner` | Named SRE responsible for sunset |
| `Tenant ack` | UTC timestamp tenant was notified (per cardinality-bomb.md §8 rule 8) |
| `Status` | `active` \| `tenant-fix-pending` \| `awaiting-revert-pr` \| `removed` |
| `Notes` | One-line reason. Why this drop, why this sunset date. |

---

## 2. Process

### 2.1 Adding an entry (within 10 minutes of the drop landing)

1. Assign the next sequential `DROP-YYYYMMDD-NNN` ID.
2. Open a PR adding the row to §3 alongside the PR that ships the drop config.
3. Both PRs merge as a pair. If the config PR merges without the registry PR, the on-call SRE is in violation of cardinality-bomb.md §8 rule 9.
4. Notify the tenant (cardinality-bomb.md §6.1 template) and fill in `Tenant ack` UTC when they acknowledge.

### 2.2 Removing an entry

1. Confirm the tenant has deployed the source fix (cardinality-bomb.md §7).
2. Open a revert PR for the drop config.
3. After the revert is merged AND validated (24h of clean tenant traffic), move the entry from §3 to §4 with `Removed` timestamp.

### 2.3 Monthly review (first Monday of each month, SRE squad)

For every entry in §3:
- Is the tenant fix landed? If not, escalate the tenant ticket.
- Is the sunset date still realistic? If sunset is < 7 days away and the tenant fix isn't ready, this is an L3 escalation per cardinality-bomb.md §8 rule 9.
- Are there entries older than 14 days? Mandatory L3 review.

### 2.4 L3 review triggers (cardinality-bomb.md §8 rule 9)

- Any entry in §3 with `Applied + 14 days < now`.
- ≥ 3 entries from the same tenant active simultaneously (pattern of chronic offense).
- Any `ingress-tenant-block` (§1 type) older than 4h.
- Any entry where `Tenant ack` is empty 1h after `Applied`.

### 2.5 Quarterly trend review

- Count drops per tenant (chronic offenders → consider dedicated hashring per `receive-hashring-rebalance.md` §8).
- Recurring metric/label patterns → propose adding to the platform-wide default drop list in the onboarding bundle (cardinality-bomb.md §11 "Pattern detection").
- Count drops per third-party exporter → propose upstream patches.

---

## 3. Active entries

| ID | Applied | Sunset | Type | Scope | Pattern | Incident | PR | Owner | Tenant ack | Status | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| *(no active entries)* | | | | | | | | | | | |

---

## 4. Recently removed (last 90 days)

Audit trail. Entries older than 90 days are pruned from this file; git history retains the full record.

| ID | Applied | Removed | Type | Scope | Pattern | Incident | Owner | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| *(no recent removals)* | | | | | | | | |

---

## 5. Example entries (DO NOT USE AS TEMPLATE — illustration only)

These are illustrative. Real entries live in §3 / §4.

| ID | Applied | Sunset | Type | Scope | Pattern | Incident | PR | Owner | Tenant ack | Status | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| DROP-20260615-001 | 2026-06-15T14:23Z | 2026-06-29T14:23Z | edge-label-drop | clusters: tag=team-payments-prod; tenant: payments | metric=`http_requests_total` label=`user_id` | INC-4421 | obs-config#812 | a.dupont | 2026-06-15T14:31Z | active | UUID in user_id; tenant rollback ETA 2026-06-17 |
| DROP-20260603-002 | 2026-06-03T09:11Z | 2026-06-03T13:11Z | ingress-tenant-block | tenant: risk-modelling-dev; plane: poc-eu1 | THANOS-TENANT=risk-modelling-dev | INC-4380 | obs-config#798 | m.laurent | 2026-06-03T09:14Z | removed | Collateral damage on shared Receive; tenant fix landed in 3h |

---

*Registry v0.1. Update on every drop, every revert. Drift here = hidden data loss.*
