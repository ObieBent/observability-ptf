# Chargeback chart

Implements the pipeline in `chargeback.md`. One HelmRelease per plane.

## Coupling to the plane chart

The recording rules in `templates/recording-rules-configmap.yaml` are evaluated by the **plane Ruler**, not by anything in this chart. The plane chart's `ruler-statefulset` mounts ConfigMaps matching `thanos-ruler-rules-*` (glob); this chart writes one such ConfigMap named `thanos-ruler-rules-chargeback`.

This is a documented coupling — there is no Helm dependency relationship, but:

- The plane chart MUST be deployed first.
- The plane chart's Ruler args MUST include the wildcard mount.
- This chart MUST be in the same namespace as the plane Ruler.

If the plane chart changes its rule-mount convention, this chart's `recordingRules.configMapName` must move too.

## What this chart deploys

| Resource | Purpose | When it runs |
| --- | --- | --- |
| `ConfigMap thanos-ruler-rules-chargeback` | Recording rules: 1m avg, 1h max, 30d P95, quota, overage | Continuously (Ruler) |
| `ConfigMap chargeback-cost-model` | Cost rates, overage multiplier, rounding | Read by export CronJob |
| `ConfigMap chargeback-tenant-ledger` | Tenant ↔ team ↔ tier history | Read by export CronJob |
| `CronJob chargeback-monthly-export` | Monthly statement generation | 03:00 UTC, 1st of month |
| `SealedSecret <archive-creds>` | Archive bucket IAM | Mounted by CronJob |
| `ServiceAccount chargeback-exporter` + RBAC | CronJob identity | — |

## What this chart does NOT deploy

- **The exporter image itself.** `exportJob.image.digest` references a pre-built image in `registry.internal/observability/chargeback`. The image source is a separate repo; the Helm chart only orchestrates it.
- **A dashboard.** Grafana dashboard `chargeback-overview` ships in chart v0.2.
- **The plane Ruler.** Owned by the plane chart.
- **The lint CI hook.** Implemented in the platform repo's CI config; not Helm.

## Operational notes

- **First production run is a dry run.** The exporter has a `--dry-run` flag (not in the skeleton) that writes statements to the archive but skips the billing API push. Use it for the first month to validate the cost model against finance's hand-computed expectations.
- **`billingApi.enabled: false`** in the default values. Flip on only after finance back-office confirms the SFTP / REST integration.
- **The ledger is the dispute root cause** in 80% of disputed bills. Audit it monthly against the tenant onboarding registry.
- **Recording rule changes are cost-model changes.** Treat them as such — sign-off + notice per `chargeback.md` §5.2.

## Validation gate (per plane, before billingApi.enabled = true)

- [ ] Recording rules return non-empty results for at least 35 days of history.
- [ ] Cost-model values match finance-approved rates (sign-off in PR).
- [ ] Tenant ledger covers every tenant_id seen in `thanos_receive_head_series` for the prior 30 days (no orphans).
- [ ] Three months of dry-run statements reconcile to finance's hand-computed expectations within 0.5%.
- [ ] Quota-vs-cost-model CI lint passes.
- [ ] Statement archive bucket retention configured for 10 years on StorageGRID.
- [ ] Dispute procedure exercised on at least one synthetic ticket per plane.
