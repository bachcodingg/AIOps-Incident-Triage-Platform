{{/*
Loki values that move its chunks, index and deletion requests from the volume
to object storage: S3 through an IRSA role on EKS, Azure Blob through a
workload identity on AKS. Merged over addons.loki.values when
logStorage.bucket is set (values.yaml, logStorage).

Every session starts from an empty cluster, so the schema's single period is
switched in place; a long-lived Loki would need a new period with a future
`from` date instead.
*/}}
{{- define "apps.lokiObjectStorage" -}}
{{- $s := .storage -}}
{{- $type := $s.type -}}
{{- if not (has $type (list "s3" "azure")) -}}
{{- fail (printf "logStorage.type must be s3 or azure when logStorage.bucket is set, not %q" $type) -}}
{{- end -}}
{{- $configs := list -}}
{{- range .base.loki.schemaConfig.configs -}}
{{- $configs = append $configs (merge (dict "object_store" $type) (omit . "object_store")) -}}
{{- end -}}
loki:
  storage:
    type: {{ $type }}
    bucketNames:
      chunks: {{ $s.bucket | quote }}
      ruler: {{ $s.bucket | quote }}
    {{- if eq $type "s3" }}
    s3:
      region: {{ required "logStorage.region is required for S3" $s.region | quote }}
    {{- else }}
    azure:
      accountName: {{ required "logStorage.account is required for Azure" $s.account | quote }}
      useFederatedToken: true
    {{- end }}
  schemaConfig:
    configs:
      {{- toYaml $configs | nindent 6 }}
  compactor:
    delete_request_store: {{ $type }}
serviceAccount:
  annotations:
    {{- if eq $type "s3" }}
    eks.amazonaws.com/role-arn: {{ required "logStorage.identity (the IRSA role ARN) is required" $s.identity | quote }}
    {{- else }}
    azure.workload.identity/client-id: {{ required "logStorage.identity (the workload identity's client id) is required" $s.identity | quote }}
    {{- end }}
{{- if eq $type "azure" }}
# The webhook injects the federated token only into pods with this label.
singleBinary:
  podLabels:
    azure.workload.identity/use: "true"
{{- end }}
{{- end -}}

{{/*
External Secrets values that bind its service account to the cloud identity
allowed to read the secret store: an IRSA role on EKS, a workload identity on
AKS. Used when secretStore.identity is set (values.yaml, secretStore).
*/}}
{{- define "apps.externalSecretsIdentity" -}}
{{- if not (has .type (list "aws" "azure")) -}}
{{- fail (printf "secretStore.type must be aws or azure when secretStore.identity is set, not %q" .type) -}}
{{- end -}}
serviceAccount:
  annotations:
    {{- if eq .type "aws" }}
    eks.amazonaws.com/role-arn: {{ .identity | quote }}
    {{- else }}
    azure.workload.identity/client-id: {{ .identity | quote }}
    {{- end }}
{{- if eq .type "azure" }}
# The webhook injects the federated token only into pods with this label.
podLabels:
  azure.workload.identity/use: "true"
{{- end }}
{{- end -}}
