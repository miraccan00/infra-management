{{/* Naming */}}

{{- define "todo-app.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "todo-app.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "todo-app.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Labels */}}

{{- define "todo-app.labels" -}}
helm.sh/chart: {{ include "todo-app.chart" . }}
{{ include "todo-app.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: todo-app
{{- end -}}

{{/*
Selector labels are immutable on a Deployment, so this must never include
anything that changes between releases — a version label here would make every
upgrade fail with "field is immutable".
*/}}
{{- define "todo-app.selectorLabels" -}}
app.kubernetes.io/name: {{ include "todo-app.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Selector labels for the in-cluster database StatefulSets.

These deliberately use a DIFFERENT app.kubernetes.io/name from the web pods.
Sharing the web pods' selector labels looks tidier, but the web Deployment's
podAntiAffinity matches on exactly those labels — so the databases would match
it too, and the scheduler would refuse to place them on either worker:

    0/3 nodes are available: 2 node(s) didn't satisfy existing pods
    anti-affinity rules

Distinct identity keeps every label selector in the chart — anti-affinity,
Services, NetworkPolicy, PodDisruptionBudget — meaning what it says.

Call as: (include "todo-app.componentSelectorLabels" (list . "postgresql"))
*/}}
{{- define "todo-app.componentSelectorLabels" -}}
{{- $ctx := index . 0 -}}
{{- $component := index . 1 -}}
app.kubernetes.io/name: {{ printf "%s-%s" (include "todo-app.name" $ctx) $component }}
app.kubernetes.io/instance: {{ $ctx.Release.Name }}
app.kubernetes.io/component: {{ $component }}
{{- end -}}

{{- define "todo-app.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "todo-app.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/*
Database host.

The whole point of the external/in-cluster split: both resolve to a Service
inside the cluster, so the application's DATABASE_URL is identical either way
and nothing in the app knows where its database actually runs.

  external   -> the headless Service this chart creates, backed by an
                EndpointSlice pointing at the VM
  in-cluster -> the Bitnami subchart's Service
*/}}
{{- define "todo-app.postgresqlHost" -}}
{{- if eq .Values.postgresql.mode "in-cluster" -}}
{{- printf "%s-postgresql" (include "todo-app.fullname" .) -}}
{{- else -}}
{{- printf "%s-postgresql-external" (include "todo-app.fullname" .) -}}
{{- end -}}
{{- end -}}

{{- define "todo-app.postgresqlPort" -}}
{{- if eq .Values.postgresql.mode "in-cluster" -}}5432{{- else -}}{{ .Values.postgresql.external.port }}{{- end -}}
{{- end -}}

{{/*
Database name and user are read from the same place in both modes: the
in-cluster StatefulSet is initialised from these values, so there is no second
source of truth to drift out of sync.
*/}}
{{- define "todo-app.postgresqlDatabase" -}}
{{- .Values.postgresql.external.database -}}
{{- end -}}

{{- define "todo-app.postgresqlUser" -}}
{{- .Values.postgresql.external.username -}}
{{- end -}}

{{- define "todo-app.redisHost" -}}
{{- if eq .Values.redis.mode "in-cluster" -}}
{{- printf "%s-redis" (include "todo-app.fullname" .) -}}
{{- else -}}
{{- printf "%s-redis-external" (include "todo-app.fullname" .) -}}
{{- end -}}
{{- end -}}

{{- define "todo-app.redisPort" -}}
{{- if eq .Values.redis.mode "in-cluster" -}}6379{{- else -}}{{ .Values.redis.external.port }}{{- end -}}
{{- end -}}

{{- define "todo-app.secretName" -}}
{{- if .Values.secrets.existingSecret -}}
{{- .Values.secrets.existingSecret -}}
{{- else -}}
{{- include "todo-app.fullname" . -}}
{{- end -}}
{{- end -}}

{{/*
Generate a value once and keep it across upgrades.

Reads the existing Secret from the cluster and reuses the stored value when
present. Without this, `helm upgrade` would mint a new SECRET_KEY every time and
invalidate every signed cookie and session in the process.

Note that `lookup` returns nothing during `helm template` and `--dry-run`, so
rendered output will show a freshly generated value. That is expected and does
not reflect what a real upgrade does.
*/}}
{{- define "todo-app.preservedSecret" -}}
{{- $ctx := index . 0 -}}
{{- $key := index . 1 -}}
{{- $override := index . 2 -}}
{{- $len := index . 3 -}}
{{- if $override -}}
{{- $override | b64enc -}}
{{- else -}}
{{- $existing := lookup "v1" "Secret" $ctx.Release.Namespace (include "todo-app.secretName" $ctx) -}}
{{- if and $existing (index $existing.data $key) -}}
{{- index $existing.data $key -}}
{{- else -}}
{{- randAlphaNum (int $len) | b64enc -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The Host header the kubelet should send on HTTP probes.

Renders nothing when probes.hostHeader is empty, which restores the default
behaviour of sending the pod IP. See the comment on probes.hostHeader in
values.yaml for why the default is a name rather than nothing.
*/}}
{{- define "todo-app.probeHostHeader" -}}
{{- with .Values.probes.hostHeader }}
httpHeaders:
  - name: Host
    value: {{ . | quote }}
{{- end }}
{{- end -}}
