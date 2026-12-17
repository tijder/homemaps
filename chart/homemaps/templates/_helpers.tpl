{{- define "homemaps.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "homemaps.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else if contains (include "homemaps.name" .) .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name (include "homemaps.name" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{/* Name of one component: (dict "root" . "name" "valhalla") */}}
{{- define "homemaps.component" -}}
{{- printf "%s-%s" (include "homemaps.fullname" .root) .name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "homemaps.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .root.Chart.Name .root.Chart.Version | replace "+" "_" }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/version: {{ .root.Chart.AppVersion | quote }}
{{ include "homemaps.selector" . }}
{{- with .root.Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
The labels of a pod: without the chart and app version. With those in the pod
template every release -- there is one most nights -- replaced the pods of
components that had not changed at all, and Photon and the tileserver each
take a while to come back.
*/}}
{{- define "homemaps.podLabels" -}}
{{ include "homemaps.selector" . }}
{{- with .root.Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
For a build job: preferably on the node where the component's pod runs. They
share a ReadWriteOnce volume, which only attaches to one node; elsewhere the
job waits on a Multi-Attach error until its deadline.
*/}}
{{- define "homemaps.nextTo" -}}
podAffinity:
  preferredDuringSchedulingIgnoredDuringExecution:
    - weight: 100
      podAffinityTerm:
        topologyKey: kubernetes.io/hostname
        labelSelector:
          matchLabels: {{- include "homemaps.selector" . | nindent 12 }}
{{- end }}

{{- define "homemaps.selector" -}}
app.kubernetes.io/name: {{ include "homemaps.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .name }}
{{- end }}

{{/* Pod level: non-root with a fixed user. (dict "root" . "uid" 9011) overrides it. */}}
{{- define "homemaps.podSecurity" -}}
{{- $uid := default .root.Values.securityContext.runAsUser .uid }}
runAsUser: {{ $uid }}
runAsGroup: {{ default .root.Values.securityContext.runAsGroup .uid }}
runAsNonRoot: true
fsGroup: {{ default .root.Values.securityContext.fsGroup .uid }}
fsGroupChangePolicy: OnRootMismatch
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{- define "homemaps.containerSecurity" -}}
allowPrivilegeEscalation: false
capabilities:
  drop: ["ALL"]
{{- end }}

{{- define "homemaps.pvc" -}}
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: {{ include "homemaps.component" . }}
  labels: {{- include "homemaps.labels" . | nindent 4 }}
  annotations:
    # A `helm uninstall` must not throw away hours of build work.
    helm.sh/resource-policy: keep
spec:
  accessModes: [{{ .root.Values.storage.accessMode }}]
  {{- with .root.Values.storage.storageClassName }}
  storageClassName: {{ . }}
  {{- end }}
  resources:
    requests:
      storage: {{ .size }}
{{- end }}

{{/* The hostnames the installation is reachable under, for tileserver-gl. */}}
{{- define "homemaps.allowedHosts" -}}
{{- $hosts := concat (.Values.httpRoute.enabled | ternary .Values.httpRoute.hostnames list) (.Values.ingress.enabled | ternary .Values.ingress.hosts list) .Values.tiles.extraAllowedHosts }}
{{- if $hosts }}{{ join "," ($hosts | uniq) }}{{ else }}*{{ end }}
{{- end }}

{{- define "homemaps.image" -}}
{{- printf "%s:%s" .image.repository (default .root.Chart.AppVersion .image.tag) }}
{{- end }}

{{/* Valhalla's start script; a helper because the pod's checksum is taken of it. */}}
{{- define "homemaps.valhallaStart" -}}
#!/bin/bash
set -euo pipefail
valhalla_build_config \
  --mjolnir-tile-extract /data/active/tiles.tar \
  --mjolnir-traffic-extract /data/active/traffic.tar \
  --mjolnir-timezone /data/active/timezones.sqlite \
  --mjolnir-admin /data/active/admins.sqlite \
  --additional-data-elevation /data/elevation > /tmp/valhalla.json
exec valhalla_service /tmp/valhalla.json {{ .Values.valhalla.threads }}
{{- end }}

{{/* One of helperImages: (dict "root" . "name" "alpine") */}}
{{- define "homemaps.helperImage" -}}
{{- $image := index .root.Values.helperImages .name }}
{{- printf "%s:%s" $image.repository $image.tag }}
{{- end }}

{{/*
What kubectl needs to reach the API, as a volume for the one container that
uses it: the job pods themselves mount no token (automountServiceAccountToken
is off), so the containers that fetch and process data from outside never see
it. The same three files the kubelet would mount, at the same path.
*/}}
{{- define "homemaps.apiAccessVolume" -}}
name: kube-api-access
projected:
  defaultMode: 0444
  sources:
    - serviceAccountToken: { path: token, expirationSeconds: 3600 }
    - configMap:
        name: kube-root-ca.crt
        items: [{ key: ca.crt, path: ca.crt }]
    - downwardAPI:
        items:
          - { path: namespace, fieldRef: { fieldPath: metadata.namespace } }
{{- end }}

{{- define "homemaps.apiAccessMount" -}}
{ name: kube-api-access, mountPath: /var/run/secrets/kubernetes.io/serviceaccount, readOnly: true }
{{- end }}

{{/*
The last lines of a build job's swap step. The new files are in place by now,
so nothing here may fail the job: a retry would repeat hours of building for
the sake of one API call.
*/}}
{{- define "homemaps.restartPod" -}}
selector=app.kubernetes.io/instance={{ .root.Release.Name }},app.kubernetes.io/component={{ .name }}
for attempt in 1 2 3 4 5; do
  if kubectl delete pod -l "$selector" --ignore-not-found; then
    restarted=1
    break
  fi
  echo "deleting the {{ .name }} pod failed (attempt $attempt)"
  sleep 15
done
if [ -z "${restarted:-}" ]; then
  echo "the new files are in place, but the {{ .name }} pod still runs on the old ones; restart it by hand:"
  echo "  kubectl delete pod -l $selector"
fi
{{- end }}

{{/* The website's hostnames as JSON; enabled without any is a mistake, not a default. */}}
{{- define "homemaps.websiteHostnames" -}}
{{- if not .Values.website.hostnames }}
{{- fail "website.enabled needs website.hostnames: the site gets a hostname of its own" }}
{{- end }}
{{- toJson .Values.website.hostnames }}
{{- end }}

{{/* The app's address for the website's "Open the web app" button. */}}
{{- define "homemaps.appUrl" -}}
{{- if .Values.website.config.appUrl }}
{{- .Values.website.config.appUrl }}
{{- else if and .Values.httpRoute.enabled .Values.httpRoute.hostnames }}
{{- printf "https://%s" (first .Values.httpRoute.hostnames) }}
{{- else if and .Values.ingress.enabled .Values.ingress.hosts }}
{{- printf "https://%s" (first .Values.ingress.hosts) }}
{{- end }}
{{- end }}
