{{- define "cnpg.name" -}}
{{- required "name is required" .Values.name -}}
{{- end -}}

{{- define "cnpg.clusterName" -}}
{{- default (printf "%s-cnpg" (include "cnpg.name" .)) .Values.cluster.name -}}
{{- end -}}

{{- define "cnpg.objectStoreName" -}}
{{- default (printf "s3-%s" (include "cnpg.name" .)) .Values.backup.objectStoreName -}}
{{- end -}}

{{/* metadata.namespace line, only when namespace is set */}}
{{- define "cnpg.namespace" -}}
{{- with .Values.namespace }}
  namespace: {{ . }}
{{- end -}}
{{- end -}}

{{/* Barman plugin parameters for the WAL archiver */}}
{{- define "cnpg.barmanParameters" -}}
barmanObjectName: {{ include "cnpg.objectStoreName" . }}
{{- with .Values.backup.serverName }}
serverName: {{ . }}
{{- end }}
{{- end -}}

{{/* Barman plugin parameters for the recovery source. recovery.serverName
     overrides backup.serverName, to restore from one archive path and archive
     to another. */}}
{{- define "cnpg.barmanRecoveryParameters" -}}
barmanObjectName: {{ include "cnpg.objectStoreName" . }}
{{- with (.Values.recovery.serverName | default .Values.backup.serverName) }}
serverName: {{ . }}
{{- end }}
{{- end -}}
