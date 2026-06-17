# Chargeback Pipeline — Design

**Status:** Draft v0.1 (Phase 2 deliverable per PRD §17, §14).
**Owners:** Observability SRE squad (pipeline) + Finance (cost model) + each team's cost-center owner (consumer).
**Companion docs:** `prd.md` §5.1, §5.4, §14; `helm/charts/chargeback/`.

---

## 0. Scope

Chargeback v1 attributes the steady-state cost of the observability platform back to the teams that consume it. Per PRD §14.1, the **only dimension billed in v1 is active series per team**. Samples ingested, storage GB, and query CPU/memory are explicit Phase 2+ extensions (PRD §14.2).

This document defines:

1. The cost model (§3) — what gets billed and at what rate.
2. The data pipeline (§4) — how active-series numbers flow from Receive to a finance-readable statement.
3. The operational model (§5–§7) — month-end procedures, disputes, failure modes.
4. The artefacts (§8) — recording rules, CronJobs, dashboards, ConfigMaps.

Out of scope for v1:
- Anything queryable (PRD §14.2 query cost attribution — Phase 2+).
- Cross-region cost (each plane bills regionally; consolidation handled at finance layer).
- Predictive / capacity-planning forecasts (separate workstream).

---

## 1. Why this is hard

Chargeback is the most boring component to write and the most politically expensive to operate. Three pitfalls to avoid up front:

1. **Spiky data = unfair bills.** A cardinality bomb on day 3 of the month is *not* the team's intended steady-state usage. We bill on **P95 over a 30-day window**, not max, not mean. (cardinality-bomb.md §0 rule 5 still says "the bomb counts" — but billing the P95 reduces the spike's weight to ~zero, which is the right answer for steady-state attribution.)
2. **Disputes will happen.** Every disputed bill must be reconcilable to the source time series with the exact same query, exact same window, exact same Thanos block coverage. The statement archive (§7) is the safety net; the recording rule definition is the contract.
3. **Drift between "what we quote" and "what we bill."** The series-limit values in the receive-limits ConfigMap (the quota the tenant sees) and the cost-model values (what we bill) MUST come from the same source of truth. §4.5 documents the lint that enforces this.

---

## 2. Data shape

We need three numbers per team per month:

| Number | Definition | Source |
| --- | --- | --- |
| **Provisioned series** | The team's quota at month-end | `receive.limits.overrides.<tenant>.activeSeriesLimit` (plane chart values) |
| **Actual series (P95)** | 95th percentile of `thanos_receive_head_series{tenant=X}` over the month | Recording rule, evaluated on plane Ruler |
| **Tier-days** | For each tier the team's tenant occupied, how many days in the month | Tenant → tier ledger (§4.5) |

The bill is computed from these three; everything else (overage, pro-rating, multi-tier teams) is derivable.

---

## 3. Cost model

### 3.1 Base rates (per 1,000 active series per month)

| Tier | Rate | Rationale |
| --- | --- | --- |
| Gold | €0.50 | Dedicated Receive partition + faster RPO/RTO (PRD §5.4) |
| Silver | €0.30 | Shared partition with priority |
| Bronze | €0.15 | Shared, best-effort |

Values are **placeholders** — finance owns the actual numbers. Whatever they pick lands in `helm/charts/chargeback/values.yaml:costModel` and is the source of truth.

### 3.2 Overage

A team that exceeds its provisioned-series quota during the month pays:

```
overage_series = max(0, actual_P95_series - provisioned_series)
overage_cost   = (overage_series / 1000) × tier_rate × overage_multiplier
```

`overage_multiplier` defaults to **1.5×** — overage is more expensive than provisioned headroom, which incentivizes asking for the right quota up front.

### 3.3 Pro-rating

Pro-rating is **daily**, not minute-resolution. Three cases:

1. **Onboarding mid-month:** team billed for days from onboarding to month-end.
2. **Offboarding mid-month:** team billed for days from month-start to offboarding.
3. **Tier change mid-month:** team's tier-days table records "X days at silver, Y days at gold"; each tier's rate applied to its days.

The pro-rating engine is a CronJob that computes the tier-days ledger from the tenant-tier-history ConfigMap (§4.5).

### 3.4 Statement formula

```
base_cost  = Σ (tier_days[tier] × provisioned_series / 1000 × tier_rate[tier] / month_days)
overage_cost = (overage_P95_series / 1000) × tier_rate[primary_tier] × overage_multiplier
total = base_cost + overage_cost
```

Edge cases (multi-tier, tenant offboard, etc.) are detailed in `helm/charts/chargeback/values.yaml`.

---

## 4. Pipeline architecture

```
                   ┌────────────────────────┐
                   │  Plane Ruler           │
                   │  evaluates recording   │
                   │  rules every 30s       │
                   └────────────┬───────────┘
                                │
                  thanos_receive_head_series:p95_30d{team=...}
                                │
                                ▼
                   ┌────────────────────────┐
                   │  Plane object storage  │  ← long-term retention; rule-eval blocks
                   │  (StorageGRID buckets) │     uploaded by Ruler
                   └────────────┬───────────┘
                                │
                                │ queried by:
                                ▼
                   ┌────────────────────────┐    monthly cron
                   │  Chargeback CronJob    │ ◄──────────────
                   │  - queries global QFE  │
                   │  - computes statements │
                   │  - writes archive      │
                   │  - emits CSV / JSON    │
                   └────────────┬───────────┘
                                │
                                ▼
                   ┌────────────────────────┐
                   │  Statement archive     │  ← immutable; audit + dispute path
                   │  (separate bucket)     │
                   └────────────┬───────────┘
                                │
                                ▼
                   ┌────────────────────────┐
                   │  Internal billing API  │
                   │  + email/Slack         │
                   └────────────────────────┘
```

### 4.1 Recording rules — `thanos_receive_head_series` aggregates

Evaluated on the plane Ruler (per PRD §7.3 "central"). One rule group per plane.

```yaml
groups:
  - name: chargeback.team_series
    interval: 1m
    rules:
      # 1-minute average per team (denoise scrape jitter)
      - record: team:active_series:avg1m
        expr: avg by (team, tier, plane) (thanos_receive_head_series)

      # 1-hour max — for capacity dashboards, not bills
      - record: team:active_series:max1h
        expr: max_over_time(team:active_series:avg1m[1h])

      # 30-day P95 — THE billing number
      - record: team:active_series:p95_30d
        expr: |
          quantile_over_time(0.95,
            team:active_series:avg1m[30d])
```

### 4.2 Chargeback CronJob

Runs on the 1st of each month at 03:00 UTC, queries the global QFE for the prior month's P95 per team, computes statements per the §3 formula, writes to the archive bucket, posts to the billing API.

Key behaviours:
- **Idempotent:** re-running for the same month produces byte-identical output (input data is frozen).
- **Read-only against Thanos.** No writes; queries only.
- **Atomic archive write:** statement file is written as `.tmp` and renamed only after the billing API confirms receipt.
- **Failure-loud:** any rule eval gap > 1h in the billing window halts the job; finance gets a "no statement, here's why" rather than a wrong number.

### 4.3 Statement archive

Separate StorageGRID bucket per plane: `{plane}-chargeback-archive`. Two reasons it's separate from the observability buckets:

- **Different lifecycle.** Statements are kept 10 years (regulatory); observability blocks max 24 months.
- **Different IAM.** Finance reads this bucket; SRE writes it; tenant teams read only their own prefix.

Object layout:
```
{plane}-chargeback-archive/
  YYYY-MM/
    statement-summary.json       # all teams, signed
    teams/
      {team-id}/
        statement.json           # individual statement
        evidence.json            # query strings + windows + Thanos block ULIDs used
```

`evidence.json` is the dispute-resolution artefact (§6).

### 4.4 Tenant ↔ team ↔ tier ledger

Source of truth: a ConfigMap `chargeback-tenant-ledger` reconciled by Flux from `helm/charts/chargeback/values.yaml:ledger`. Records:

```yaml
ledger:
  - tenantId: team-payments
    team: payments
    costCenter: CC-12345
    billingEntity: BNP-CIB-EU
    history:
      - from: 2026-01-15        # onboarded
        until: 2026-04-30
        tier: silver
      - from: 2026-05-01
        until: null              # current
        tier: gold               # tier promotion 2026-05-01
```

Updates to the ledger are change-controlled. The chargeback CronJob reads this ledger for pro-rating and tier-rate selection.

### 4.5 Quota ↔ cost-model lint

The team's provisioned series in `helm/charts/plane/values.yaml:receive.limits.overrides.<tenant>.activeSeriesLimit` MUST equal what the chargeback service treats as "provisioned." A CI lint reads both files; mismatch fails the PR.

Without this lint, the team sees one number on the quota dashboard and a different one on the bill — the most predictable dispute trigger.

---

## 5. Operational model

### 5.1 Month-end calendar

| Day | Action | Owner |
| --- | --- | --- |
| Last day of month, 23:59 UTC | Cutoff — no further data counts toward this month | Pipeline (automatic) |
| Day 1 of new month, 03:00 UTC | Chargeback CronJob runs | Pipeline |
| Day 1, by 09:00 UTC | Statements published to archive bucket | Pipeline |
| Day 1, by 10:00 UTC | Statement summary posted to finance Slack + email | Pipeline |
| Day 2 | Statements forwarded to team leads | Finance |
| Day 2–7 | Dispute window | Teams + SRE + Finance |
| Day 8 | Statements finalized; month closed | Finance |
| Day 15 | Cost-center charges posted | Finance back-office |

### 5.2 Cost-model changes

Any change to `costModel.tierRates`, `costModel.overageMultiplier`, or `costModel.rounding` requires:

1. Finance sign-off (named approver).
2. 30-day notice to all consuming teams.
3. Effective date aligned with month boundary (no mid-month rate changes).
4. Change recorded in the chart values PR with the approver and notice-period evidence.

### 5.3 Tier change for a tenant

Requested via the standard onboarding bundle update PR (PRD §13). Effective date is the next month boundary by default; emergency tier promotions (rare) take effect immediately with pro-rated billing.

### 5.4 New tenant onboarding

Onboarding day is recorded in the ledger `from:` field. The team is billed from that day, pro-rated against the current month.

---

## 6. Dispute resolution

A team disputes a bill. The procedure:

1. Team opens a ticket referencing the statement ID.
2. SRE pulls `evidence.json` for that team + month from the archive bucket.
3. SRE re-runs the exact query in `evidence.json` against the same Thanos blocks (ULIDs are recorded; blocks are immutable in object storage).
4. **Result MUST match the statement.** If it doesn't, the pipeline has a bug — file a SEV2 incident on the chargeback service, hold all current-month statements pending review.
5. If the query result is correct but the team disagrees with the methodology: not a pipeline issue; route to finance for cost-model review (§5.2).

**Hard rule:** never re-run the query with a different window, different rule, or different time range "to be helpful." The dispute path's integrity depends on the query being deterministic against frozen data. Disputes that need different math go through the §5.2 cost-model change process.

---

## 7. Failure modes

| Failure | Severity | Response |
| --- | --- | --- |
| Recording rule eval gap > 1h in billing window | SEV2 | CronJob halts; no statement generated; engage SRE + finance; root-cause the Ruler |
| Plane Ruler down for the rule | SEV2 | Same as above |
| Chargeback CronJob fails | SEV2 | Investigate before manual re-run; rule out partial archive write |
| Tenant ledger missing a tenant that has series | SEV1 | Series will not be billed to anyone → finance loss. Block month-close; engage on-call SRE |
| Provisioned-quota mismatch with cost model | SEV2 | CI should have caught this. Investigate why the lint passed |
| Statement archive bucket unavailable | SEV1 | Block month-close until restored |
| Cost-center field in ledger is empty | SEV2 | Statement still generated, but billing API will reject it. Hold until ledger is fixed |
| Cardinality bomb during the month | SEV3 (chargeback-wise) | P95 absorbs it; statement is *not* artificially inflated; the team still owes the bomb's resource cost through the overage path if it persisted long enough to move P95 |
| Mid-month tier promotion records wrong date | SEV2 | Reissue statement with corrected ledger; original statement archived as `superseded.json` |

---

## 8. Artefacts

- `chargeback.md` (this file) — design.
- `helm/charts/chargeback/` — chart skeleton.
- `helm/apps/infra/chargeback.yaml` — Flux HelmRelease.
- Plane chart Ruler must be configured to include the chargeback recording-rules ConfigMap (`thanos-ruler-rules` mount; documented in chargeback chart README).
- Grafana dashboard `chargeback-overview` — deferred to chart v0.2.

---

## 9. Open questions

1. **Cost model rates.** Numbers in §3.1 are placeholders. Finance owns the real values.
2. **Currency / FX.** Multi-region future: statements per currency? Per BU billing entity? Currently EUR-only.
3. **Internal billing API.** Format and authentication TBD with finance back-office. Skeleton assumes SFTP + CSV; will adapt.
4. **Statement signing.** Should statements be cryptographically signed for non-repudiation? Likely yes for compliance; mechanism TBD.
5. **Multi-team tenants.** A tenant_id mapped to multiple teams (matrix orgs) — how to split? Not modelled in v1; ledger forces one team per tenant.
6. **Decommissioning.** When a team is fully offboarded, ledger entry is kept (audit) but `until:` is set; team appears in no further statements.
7. **Pro-rating granularity.** Daily for v1 (§3.3). Finance may want hour-precision; that's a v0.2 ask.
8. **Phase 2 cost dimensions** (samples ingested, storage GB, query CPU/mem) — separate design doc when finance asks for them.

---

*End of chargeback design v0.1. Cost-model numbers are placeholders pending finance sign-off; pipeline shape is the actual decision.*
