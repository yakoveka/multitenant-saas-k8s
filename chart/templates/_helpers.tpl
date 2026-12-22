{{- define "tenant.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{ include "tenant.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "tenant.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* ConfigMap data of app.configFiles: file name -> content. */}}
{{- define "tenant.appConfigData" -}}
{{- $data := dict }}
{{- range $file, $f := .Values.app.configFiles }}
{{- $_ := set $data $file $f.content }}
{{- end }}
{{- toYaml $data }}
{{- end }}

{{/* One read-only subPath mount per app.configFiles entry. */}}
{{- define "tenant.appConfigMounts" -}}
{{- range $file, $f := .Values.app.configFiles }}
- name: app-config
  mountPath: {{ $f.mountPath }}
  subPath: {{ $file }}
  readOnly: true
{{- end }}
{{- end }}

{{/* Everything the app container mounts; the install container mounts the same. */}}
{{- define "tenant.appVolumeMounts" -}}
{{- if and .Values.webroot.enabled .Values.webroot.appMountPath }}
- name: webroot
  mountPath: {{ .Values.webroot.appMountPath }}
{{- end }}
{{- range $name, $p := .Values.persistence }}
{{- if $p.mountPath }}
- name: {{ $name }}
  mountPath: {{ $p.mountPath }}
{{- end }}
{{- end }}
{{- include "tenant.appConfigMounts" . }}
{{- with .Values.app.extraVolumeMounts }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* Probes, lifecycle, resources and securityContext come from values verbatim; empty ones are left out. */}}
{{- define "tenant.containerExtras" -}}
{{- range $key := list "startupProbe" "readinessProbe" "livenessProbe" "lifecycle" "resources" "securityContext" }}
{{- with index $ $key }}
{{ $key }}:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}
{{- end }}
