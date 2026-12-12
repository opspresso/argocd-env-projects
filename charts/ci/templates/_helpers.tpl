{{- /* The namespace of a repository's Workflows: docker.namespace for docker: true, else the release namespace. */}}
{{- define "ci.repoNamespace" -}}
{{- if .repo.docker }}{{ .root.Values.docker.namespace }}{{ else }}{{ .root.Release.Namespace }}{{ end -}}
{{- end }}

{{- /* Whether any repository runs Docker, or the Kubernetes check. */}}
{{- define "ci.docker" -}}
{{- range .Values.repositories }}{{ if .docker }}true{{ end }}{{ end -}}
{{- end }}
{{- /* Whether the release renders: a mode other than off, and the registry that argocd-env-addons passes. */}}
{{- define "ci.release" -}}
{{- if and (ne .Values.release.mode "off") .Values.release.registry }}true{{ end -}}
{{- end }}

{{- /* The namespaces that hold Workflows: the release namespace of the chart, the Docker namespace, the release one. */}}
{{- define "ci.workflowNamespaces" -}}
{{- $namespaces := list .Release.Namespace }}
{{- if include "ci.docker" . }}{{ $namespaces = append $namespaces .Values.docker.namespace }}{{ end }}
{{- if include "ci.release" . }}{{ $namespaces = append $namespaces .Values.release.namespace }}{{ end }}
{{- join "," $namespaces -}}
{{- end }}

{{- /* The Pod template of every Sensor: ServiceAccount ci-sensor, non-root, no privilege. */}}
{{- /* The Pod of a Sensor that runs as ServiceAccount <context>. */}}
{{- define "ci.sensorTemplate" -}}
serviceAccountName: {{ . }}
metadata:
  labels:
    ci.opspresso.com/role: sensor
securityContext:
  runAsUser: 9731
  runAsGroup: 9731
  runAsNonRoot: true
  seccompProfile: {type: RuntimeDefault}
container:
  resources:
    requests: {cpu: 10m, memory: 32Mi}
    limits: {memory: 128Mi}
  securityContext:
    allowPrivilegeEscalation: false
    capabilities:
      drop: [ALL]
{{- end }}

{{- /* Commit status argo/verify (templates/status.yaml): with the release, when both App IDs are set. */}}
{{- define "ci.status" -}}
{{- if and (include "ci.release" .) .Values.githubApp.id .Values.githubApp.installationId }}true{{ end }}
{{- end }}

{{- /* Required node affinity off the CI NodePools, for a Pod that holds a credential (charts/ci README, "릴리즈"). */}}
{{- define "ci.offCiNodes" -}}
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - {key: karpenter.sh/nodepool, operator: NotIn, values: [ci-release, ci-docker, ci-sandboxes]}
{{- end }}

{{- define "ci.kubernetesCheck" -}}
{{- range .Values.repositories }}{{ if .kubernetesCheck }}true{{ end }}{{ end -}}
{{- end }}
