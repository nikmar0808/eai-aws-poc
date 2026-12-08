# Installs or upgrades the backend as ONE Helm release, eai, from the chart in deploy\helm\eai (Stage 4). It replaces
# scripts\k8s-deploy.ps1 and the plain manifests of deploy\k8s: Helm now applies every object in one step, keeps a
# numbered revision of each install or upgrade (helm history), and can return to an earlier one (helm rollback).
#   1. checks: the Strimzi operator is installed; the chart's copies of repository files still match the originals
#   2. the namespace, and the Secret eai-secrets from .env (outside the chart: no password ever enters Git or Helm)
#   3. the image tag: the one scripts\k8s-images.ps1 last pushed (or -Tag)
#   4. helm lint: the chart renders and looks sound
#   5. helm install (first time) or helm upgrade (every time after), with values-kind.yaml and the tag
#   6. waits until everything is ready; shows the release's revisions and what runs
# What Helm runs where, in order (Part A explains): the Jobs are hooks. At a first install Helm creates every object,
# then runs the Jobs in order; at an upgrade it runs the Jobs first (migrations before new code), then applies the
# changes. Pods roll only when what they run changed: their image tag, or the settings fingerprinted in their
# checksum annotations. Nothing is restarted "just in case" any more.
# Usage (from the repository root; Strimzi installed by scripts\k8s-strimzi.ps1, images by scripts\k8s-images.ps1):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-helm.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-helm.ps1 -TakeOwnership     # once: adopt objects made by kubectl
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-helm.ps1 -SyncFiles         # copy changed originals into the chart
param(
    [string]$Namespace = 'eai',
    [string]$Context = 'kind-eai',
    [string]$Release = 'eai',
    [string]$Tag = '',                 # empty: the tag in %TEMP%\eai-image-tag.txt (written by scripts\k8s-images.ps1)
    [string[]]$Set = @(),              # extra settings, each path=value, passed to Helm as --set (for example a value to try)
    [switch]$TakeOwnership,            # adopt existing objects of the same names (Stage 4's move from kubectl to Helm)
    [switch]$ForceConflicts,           # server-side apply: let Helm's values win over fields last written by kubectl
    [switch]$SyncFiles                 # copy repository files into the chart where the copies differ, instead of failing
)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
$chart = Join-Path $repo 'deploy\helm\eai'
$valuesKind = Join-Path $chart 'values-kind.yaml'
$envFile = Join-Path $repo '.env'
$tagFile = Join-Path $env:TEMP 'eai-image-tag.txt'
$kc = @('--context', $Context, '-n', $Namespace)
$hc = @('--kube-context', $Context, '-n', $Namespace)  # Helm's flag for the context has a different name from kubectl's
function Fail([string]$message) { Write-Host "FAILED: $message" -ForegroundColor Red; exit 1 }
function Say([string]$message) { Write-Host "== $message" -ForegroundColor Cyan }

# ---- 1. Checks. Helm can read only files inside the chart folder, so the chart holds copies of ten repository
#      files (SQL, the realm, the schema script and schemas) under files\, at the same relative paths. Compose still
#      reads the originals; the copies must not drift from them.
Say 'Strimzi resource kinds present?'
kubectl --context $Context get crd kafkas.kafka.strimzi.io -o name 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Fail 'Strimzi is not installed: run scripts\k8s-strimzi.ps1 first' }
Say 'the chart''s copies of repository files (deploy\helm\eai\files) match the originals?'
$copies = @(
    'keycloak\eai-realm.json',
    'debezium\setup-db.sql',
    'debezium\setup-usage-db.sql',
    '03-java-usage-service\setup\create-database.sql',
    '04-python-notification-service\setup\create-database.sql',
    'scripts\outbox-clean-up.sql',
    'scripts\event-schemas.py',
    'docs\api\events\readings-stored.schema.json',
    'docs\api\events\voltage-excursion-detected.schema.json',
    'docs\api\events\usage-threshold-exceeded.schema.json'
)
foreach ($relative in $copies) {
    $original = Join-Path $repo $relative
    $copy = Join-Path $chart "files\$relative"
    # Compared by content hash; a missing copy counts as different.
    $same = (Test-Path $copy) -and ((Get-FileHash $original).Hash -eq (Get-FileHash $copy).Hash)
    if ($same) { continue }
    if ($SyncFiles) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $copy) | Out-Null
        Copy-Item -Force $original $copy
        Write-Host "copied $relative into the chart"
    } else {
        Fail "deploy\helm\eai\files\$relative differs from $relative (run again with -SyncFiles to copy it, then commit both)"
    }
}

# ---- 2. Namespace and Secret, exactly as in Stages 1 to 3.
Say "namespace $Namespace (context $Context)"
kubectl --context $Context create namespace $Namespace --dry-run=client -o yaml | kubectl --context $Context apply -f -
if ($LASTEXITCODE -ne 0) { Fail "no cluster for context $Context? Run scripts\kind-up.ps1 first." }
Say 'Secret eai-secrets from .env (values are not printed)'
if (-not (Test-Path $envFile)) { Fail ".env not found in $repo" }
kubectl @kc create secret generic eai-secrets "--from-env-file=$envFile" --dry-run=client -o yaml | kubectl @kc apply -f -
if ($LASTEXITCODE -ne 0) { Fail 'Secret eai-secrets' }

# ---- 3. The tag.
if (-not $Tag) {
    if (-not (Test-Path $tagFile)) { Fail "no image tag: run scripts\k8s-images.ps1 first, or give -Tag" }
    $Tag = (Get-Content $tagFile -TotalCount 1).Trim()
}
Say "image tag $Tag"
$values = @('-f', $valuesKind, '--set-string', "image.tag=$Tag")   # --set-string: a tag of digits only must stay text
foreach ($s in $Set) { $values += @('--set', $s) }

# ---- 4. helm lint: renders every template with these values and reports mistakes, without touching the cluster.
Say 'helm lint'
helm lint $chart @values
if ($LASTEXITCODE -ne 0) { Fail 'helm lint found errors (above)' }

# ---- 5. Install or upgrade. "helm status" succeeds only if the release exists.
helm status $Release @hc 2>$null | Out-Null
$exists = ($LASTEXITCODE -eq 0)
$extra = @()
if ($TakeOwnership) { $extra += '--take-ownership' }
if ($ForceConflicts) { $extra += '--force-conflicts' }
$t0 = Get-Date
if ($exists) {
    # --wait (watcher): Helm waits until every object it applied is ready (Deployments rolled out, Kafka resources
    # Ready) and only then records the revision as deployed. The Jobs ran before, as pre-upgrade hooks.
    Say "helm upgrade $Release (revision after this: one more than now)"
    helm upgrade $Release $chart @hc @values @extra --wait --timeout 15m
} else {
    # No --wait at a first install: Helm would wait for the services before running the post-install hooks, while
    # the services wait (init containers) for what those hooks create. Step 6 waits instead.
    Say "helm install $Release (revision 1)"
    helm install $Release $chart @hc @values @extra --timeout 15m
}
if ($LASTEXITCODE -ne 0) { Fail "helm failed after $([int]((Get-Date) - $t0).TotalSeconds) s (helm -n $Namespace history $Release; kubectl -n $Namespace get pods,jobs)" }
Write-Host "helm finished in $([int]((Get-Date) - $t0).TotalSeconds) s"

# ---- 6. Ready? (After an upgrade with --wait this returns at once.)
Say 'waiting until everything is ready'
kubectl @kc rollout status statefulset/postgres-db --timeout=180s
foreach ($d in 'keycloak', 'python-validator', 'java-gateway', 'schema-registry', 'usage-service', 'notification-service') {
    kubectl @kc rollout status deployment/$d --timeout=300s
    if ($LASTEXITCODE -ne 0) { Fail "$d did not roll out (kubectl -n $Namespace describe pod -l app=$d)" }
}
kubectl @kc wait kafka/eai kafkaconnect/eai-connect --for=condition=Ready --timeout=600s
if ($LASTEXITCODE -ne 0) { Fail 'Kafka or Kafka Connect not Ready (kubectl -n eai describe kafka eai / kafkaconnect eai-connect)' }
kubectl @kc wait kafkaconnector --all --for=condition=Ready --timeout=300s
if ($LASTEXITCODE -ne 0) { Fail 'a connector is not Ready (kubectl -n eai describe kafkaconnector)' }

Say "release ${Release}: revisions"   # ${...}: a ":" straight after a variable name would be read as a drive name
helm history $Release @hc
Say 'what runs'
kubectl @kc get kafka,kafkaconnect,kafkaconnector
kubectl @kc get cronjobs
kubectl @kc get pods -o wide
Write-Host "Release $Release is deployed. Reach it with: powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1" -ForegroundColor Green
