{{- /* The namespace of a repository's Workflows: docker.namespace for docker: true, else the release namespace. */}}
{{- define "ci.repoNamespace" -}}
{{- if .repo.docker }}{{ .root.Values.docker.namespace }}{{ else }}{{ .root.Release.Namespace }}{{ end -}}
{{- end }}

{{- /* Whether any repository runs Docker, or the Kubernetes check. */}}
{{- define "ci.docker" -}}
{{- range .Values.repositories }}{{ if .docker }}true{{ end }}{{ end -}}
{{- end }}
{{- define "ci.kubernetesCheck" -}}
{{- range .Values.repositories }}{{ if .kubernetesCheck }}true{{ end }}{{ end -}}
{{- end }}
