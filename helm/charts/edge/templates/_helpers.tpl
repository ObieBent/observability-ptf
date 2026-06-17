{{/*
Common helpers — labels, names, and mandatory-label enforcement.
The external_labels block on Prometheus MUST contain every label in §5.2
of the PRD. We fail-fast in helpers if any are missing rather than render
an under-labeled scrape config.
*/}}

{{- define "edge.fullname" -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "edge.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: observability
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{- define "edge.requireClusterIdentity" -}}
{{- if not .Values.cluster.id }}{{ fail "values.cluster.id is required — set in HelmRelease" }}{{ end }}
{{- if not .Values.cluster.region }}{{ fail "values.cluster.region is required" }}{{ end }}
{{- if not .Values.cluster.plane }}{{ fail "values.cluster.plane is required" }}{{ end }}
{{- if not .Values.cluster.env }}{{ fail "values.cluster.env is required" }}{{ end }}
{{- if not .Values.cluster.tenant }}{{ fail "values.cluster.tenant is required — Receive rejects writes without THANOS-TENANT" }}{{ end }}
{{- if not .Values.cluster.team }}{{ fail "values.cluster.team is required" }}{{ end }}
{{- if not (has .Values.cluster.role (list "gold" "silver" "bronze")) }}{{ fail "values.cluster.role must be one of: gold, silver, bronze (PRD §5.4)" }}{{ end }}
{{- end -}}

{{/* Tier-merged values — overlay .Values.tiers.<role> onto baseline */}}
{{- define "edge.tierValues" -}}
{{- $tier := index .Values.tiers .Values.cluster.role -}}
{{- mustMergeOverwrite (deepCopy .Values) (dict "prometheus" $tier.prometheus "alertmanager" $tier.alertmanager) | toYaml -}}
{{- end -}}
