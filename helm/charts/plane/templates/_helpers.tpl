{{- define "plane.fullname" -}}
{{- printf "%s" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "plane.labels" -}}
app.kubernetes.io/name: thanos
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: observability
plane: {{ .Values.plane.id }}
region: {{ .Values.plane.region }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{- define "plane.requireIdentity" -}}
{{- if not .Values.plane.id }}{{ fail "values.plane.id is required" }}{{ end }}
{{- if not .Values.plane.region }}{{ fail "values.plane.region is required" }}{{ end }}
{{- if not .Values.plane.domain }}{{ fail "values.plane.domain is required" }}{{ end }}
{{- if not .Values.objstore.endpoint }}{{ fail "values.objstore.endpoint is required (StorageGRID)" }}{{ end }}
{{- range $name, $tier := .Values.tiers }}
{{- if $tier.enabled }}
{{- if not $tier.bucketName }}{{ fail (printf "values.tiers.%s.bucketName is required when tier is enabled" $name) }}{{ end }}
{{- end }}
{{- end }}
{{- end -}}

{{/*
Render all enabled tiers as a list of dicts — used by Compactor / Store / Receive templates to iterate.
*/}}
{{- define "plane.enabledTiers" -}}
{{- $out := list -}}
{{- range $name, $tier := .Values.tiers -}}
  {{- if $tier.enabled -}}
    {{- $out = append $out (merge (dict "name" $name) $tier) -}}
  {{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{/* Image reference helper — always pinned to digest */}}
{{- define "plane.image" -}}
{{ .Values.image.repository }}@{{ .Values.image.digest }}
{{- end -}}
