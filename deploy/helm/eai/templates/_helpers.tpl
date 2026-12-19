{{/*
Named templates ("helpers") used by every other file. A file whose name starts with "_" produces no Kubernetes object
of its own; it only defines pieces that the others pull in with: include "<name>" <argument>.
"{{-" and "-}}" trim the whitespace (and line breaks) before or after a placeholder, so the output stays valid YAML.
*/}}

{{/*
eai.labels: the labels on every object's metadata. Called with a dict holding the chart context (ctx) and the app name:
  {{- include "eai.labels" (dict "ctx" $ "app" "keycloak") | nindent 4 }}
"app" is the label the Services and selectors of Stages 1 to 3 use; it is kept unchanged, because a Deployment's or
StatefulSet's selector can never be changed. The app.kubernetes.io/* labels are Kubernetes' recommended labels; with
helm.sh/chart they say which chart and release made an object.
*/}}
{{- define "eai.labels" -}}
app: {{ .app }}
app.kubernetes.io/part-of: eai
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
app.kubernetes.io/managed-by: {{ .ctx.Release.Service }}
helm.sh/chart: {{ .ctx.Chart.Name }}-{{ .ctx.Chart.Version | replace "+" "_" }}
{{- end -}}

{{/*
eai.podLabels: the labels on a pod template. Exactly the two of Stages 1 to 3: a changed pod template means new pods,
and labels that only describe the release do not need to be on pods.
*/}}
{{- define "eai.podLabels" -}}
app: {{ .app }}
app.kubernetes.io/part-of: eai
{{- end -}}

{{/*
eai.image: the full name of one of this project's images, from the registry and tag values. "required" stops the
install with the given message when a value is empty, instead of producing an image name nobody can pull.
  image: {{ include "eai.image" (dict "ctx" $ "name" "eai-java-gateway") }}
*/}}
{{- define "eai.image" -}}
{{- $registry := required "image.registry is empty: give the cluster's values file (-f values-kind.yaml)" .ctx.Values.image.registry -}}
{{- $tag := required "image.tag is empty: give --set image.tag=<tag> (scripts\\k8s-helm.ps1 does)" .ctx.Values.image.tag -}}
{{- printf "%s/%s:%s" $registry .name $tag -}}
{{- end -}}

{{/*
eai.configChecksum: a fingerprint (SHA-256) of the ConfigMap eai-config as this chart renders it. Written into a pod
template as an annotation, it changes whenever a setting in eai-config changes; a changed pod template makes the
Deployment roll out new pods, which read the new settings (Overview, lesson A6). This replaces the "rollout restart"
of scripts\k8s-deploy.ps1, which restarted every service at every run whether anything had changed or not.
*/}}
{{- define "eai.configChecksum" -}}
{{- include (print .Template.BasePath "/config.yaml") . | sha256sum -}}
{{- end -}}

{{/*
eai.secretChecksum: the same idea for the Secret eai-secrets, which is not part of the chart (it is made from .env).
"lookup" asks the cluster for the live object while Helm renders the templates; only the values (data) are hashed.
On "helm template", which has no cluster, lookup returns nothing and the checksum is that of an empty value.
*/}}
{{- define "eai.secretChecksum" -}}
{{- $secret := lookup "v1" "Secret" .Release.Namespace .Values.secretName -}}
{{- $data := dict -}}
{{- if $secret }}{{ $data = $secret.data }}{{ end -}}
{{- $data | toJson | sha256sum -}}
{{- end -}}

{{/*
eai.hook: the annotations that turn an object into a Helm hook: an object Helm creates at a fixed moment of an
install or upgrade, in order of weight, waiting for each Job to finish before the next (Part A explains the moments).
  post-install   after a first install has created every other object (PostgreSQL must exist before its Jobs)
  pre-upgrade    at every upgrade, BEFORE the changed objects are applied: migrations run before new code starts
  before-hook-creation: the previous run's object is deleted just before the new one is made, so its log stays
                 readable until the next install or upgrade
  {{- include "eai.hook" "0" | nindent 4 }}
*/}}
{{- define "eai.hook" -}}
helm.sh/hook: post-install,pre-upgrade
helm.sh/hook-weight: {{ . | quote }}
helm.sh/hook-delete-policy: before-hook-creation
{{- end -}}

{{/*
eai.pgHost: the PostgreSQL server's address, for every pod, Job and connector that connects to it (POC 6, Stage 3).
With postgres.enabled (kind: the laptop and CI) it is the chart's own StatefulSet, reached through its Service postgres-db.
With postgres.enabled false (AWS) the chart has no PostgreSQL and postgres.host names the server, an RDS address
given at install (--set-string postgres.host=...); the install stops with this message if it is missing, rather than
starting pods that would look for a database that is not there. Called with the chart's root context:
  {{ include "eai.pgHost" $ }}    in a template file ($ is the root everywhere in a file)
  {{ include "eai.pgHost" .ctx }} inside another helper that received the root as ctx (eai.waitFor below)
*/}}
{{- define "eai.pgHost" -}}
{{- if .Values.postgres.enabled -}}
postgres-db
{{- else -}}
{{- required "postgres.enabled is false: give the database's address with --set-string postgres.host=<address>" .Values.postgres.host -}}
{{- end -}}
{{- end -}}

{{/*
eai.waitFor: an init container that runs a check with psql in a loop until it succeeds, then lets the pod's main
container start. Kubernetes has no depends_on; this is how a pod waits for something another object makes.
  {{- include "eai.waitFor" (dict "ctx" $ "name" "wait-for-usage-db" "check" "<sh command>" "env" (list ...)) | nindent 8 }}
The connection settings come from PG* variables (PGHOST etc.), given in "env" by the caller.
*/}}
{{- define "eai.waitFor" -}}
- name: {{ .name }}
  image: {{ .ctx.Values.publicImages.postgres }}
  command: ["sh", "-c", {{ printf "until %s; do echo waiting: %s; sleep 3; done" .check .name | quote }}]
  env:
    - name: PGHOST
      value: {{ include "eai.pgHost" .ctx | quote }}
    - name: PGCONNECT_TIMEOUT          # each attempt gives up after 3 s instead of hanging
      value: "3"
    {{- toYaml .env | nindent 4 }}
  resources:
    requests: { memory: 16Mi, cpu: 10m }
    limits: { memory: 64Mi }
{{- end -}}
