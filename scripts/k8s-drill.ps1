# Failure drills for the backend on the kind cluster (POC 5, Stage 6). Each drill breaks ONE thing in namespace eai on
# purpose, the way it breaks in real clusters: a bad deploy, a rotated Secret, a dependency going away, a poison event,
# a broker restart. The learner then finds it with the triage routine (get, describe, logs, events, then Grafana) and
# repairs it. docs\runbooks\k8s-triage.md is the written version of that routine: symptom, where to look, fix.
#
# The faults are put in with kubectl on the live objects, as someone hot-fixing during an incident would; only the
# "helm" drill goes through Helm. -Fix repairs a drill the way a real team would (undo the change, restore the Secret
# from its source, let Helm put the chart's values back) and is also the safety net if the learner gets stuck.
#
# Usage (from the repository root, cluster up, release eai deployed):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Break pending     # break one thing, said out loud
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Fix pending       # repair it
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Blind             # break one at random, say nothing
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Reveal            # which one was it?
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Fix blind         # repair the blind one
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Check             # is everything healthy again?
# The drills (the status each one produces, as kubectl get pods shows it):
#   pending  notification-service asks for 12Gi of memory          -> new pod Pending; the old pod keeps serving
#   image    python-validator points at a tag that does not exist  -> ErrImagePull / ImagePullBackOff; old pods serve
#   secret   key API_SECURITY_TOKEN removed from eai-secrets, java-gateway's pod deleted
#                                                                  -> CreateContainerConfigError; the gateway is DOWN
#   crash    usage-service given a database host that does not exist -> CrashLoopBackOff; the old pod keeps serving
#   ready    python-validator scaled to 0                           -> java-gateway Running 0/1: its /health asks
#                                                                     python-validator, so it leaves its Service
#   helm     an upgrade with a tag that does not exist, --wait --rollback-on-failure
#                                                                  -> the hook Job cannot pull; Helm rolls back by itself
#   oom      notification-service's memory limit set to 40Mi       -> OOMKilled, restarts; the old pod keeps serving
#   poison   a message that is not JSON put on grid-alerts         -> no pod changes at all: grid-alerts.DLT grows
#   broker   the Kafka broker's pod deleted                        -> Strimzi recreates it; connectors and consumers
#                                                                     reconnect by themselves
param(
    [ValidateSet('', 'pending', 'image', 'secret', 'crash', 'ready', 'helm', 'oom', 'poison', 'broker')]
    [string]$Break = '',
    [ValidateSet('', 'pending', 'image', 'secret', 'crash', 'ready', 'helm', 'oom', 'poison', 'broker', 'blind')]
    [string]$Fix = '',                 # a drill's name, or blind: the one -Blind chose
    [switch]$Blind,                    # break one drill at random and do not say which (a fault to find, as at work)
    [switch]$Reveal,                   # say which drill -Blind chose
    [switch]$Check,                    # report whether every workload in the namespace is healthy
    [string]$Namespace = 'eai',
    [string]$Context = 'kind-eai',
    [string]$Release = 'eai'
)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
$chart = Join-Path $repo 'deploy\helm\eai'
$envFile = Join-Path $repo '.env'
$kc = @('--context', $Context, '-n', $Namespace)
$hc = @('--kube-context', $Context, '-n', $Namespace)       # Helm names the context flag differently from kubectl
# The user's temporary folder. [System.IO.Path]::GetTempPath() is %TEMP% on Windows and /tmp on Linux, where CI runs
# -Check under PowerShell 7 (Stage 7); $env:TEMP does not exist on Linux, and Join-Path would fail on it.
$temp = [System.IO.Path]::GetTempPath()
$blindFile = Join-Path $temp "eai-drill-blind-$Namespace.txt"   # which drill -Blind chose (read by -Reveal, -Fix)
$badTag = 'does-not-exist'         # an image tag no build ever writes
# The drills -Blind may choose: those whose cause is not obvious from the command that started them. "helm" (the
# learner watches Helm fail) and "broker" (a deleted pod is plain to see) are always run knowingly.
$blindable = @('pending', 'image', 'secret', 'crash', 'ready', 'oom', 'poison')
$script:quiet = $false             # true while -Blind breaks something: nothing is printed that would give it away

function Say([string]$message) { if (-not $script:quiet) { Write-Host "== $message" -ForegroundColor Cyan } }
# kubectl in namespace eai; its output hidden while breaking blind.
function K { if ($script:quiet) { kubectl @kc @args 2>&1 | Out-Null } else { kubectl @kc @args } }

# The image a Deployment runs now, with its tag replaced: localhost:5001/eai-python-validator:<tag> -> ...:<new tag>.
# Every Deployment here has one container ([0]); init containers are listed separately and are not touched.
function ImageWithTag([string]$deployment, [string]$tag) {
    $image = kubectl @kc get deployment $deployment -o 'jsonpath={.spec.template.spec.containers[0].image}'
    return ($image -replace ':[^:/]+$', ":$tag")
}

# After a repair the Deployment reports success as soon as enough GOOD pods are ready, but the pod of the broken
# version is still being removed (Terminating) for a few seconds. Wait until no pod of the app is being deleted, so
# that -Check afterwards sees the settled state.
function WaitTerminated([string]$app) {
    for ($i = 0; $i -lt 30; $i++) {
        $deleting = kubectl @kc get pods -l "app=$app" --no-headers -o 'custom-columns=DEL:.metadata.deletionTimestamp' | Where-Object { $_ -notmatch '<none>' }
        if (-not $deleting) { return }
        Start-Sleep -Seconds 3
    }
}

# A JSON Patch (RFC 6902: a list of operations on a JSON document) applied from a file. Windows PowerShell 5.1 drops
# the double quotes of a JSON string passed on a native program's command line, so the patch goes through a file.
function PatchFromFile([string]$kind, [string]$name, [string]$json) {
    $file = Join-Path $temp "eai-drill-patch.json"
    Set-Content -Path $file -Value $json -Encoding ASCII
    K patch $kind $name --type=json --patch-file $file
    Remove-Item $file -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------------- breaking
function Invoke-Break([string]$drill) {
    switch ($drill) {
        'pending' {
            # More memory than any node offers. On kind each node reports the whole Docker VM as its own (about
            # 7.6Gi with .wslconfig's memory=8GB; 9.7Gi with 10GB), so 12Gi fits nowhere. The limit must be at least
            # the request, so both are set.
            Say 'notification-service now requests 12Gi of memory'
            K set resources deployment/notification-service -c notification-service --requests=memory=12Gi --limits=memory=12Gi
        }
        'image' {
            # The Deployment's pod template changes, so Kubernetes starts a NEW pod with the new image first (rolling
            # update). The pull fails; the old pods are not removed until a new one is Ready, so they keep serving.
            $image = ImageWithTag 'python-validator' $badTag
            Say "python-validator now runs $image"
            K set image deployment/python-validator "python-validator=$image"
        }
        'secret' {
            # A Secret rotation that lost a key. Running pods keep the value they read at start, so nothing happens
            # until a pod is created again: deleting java-gateway's pod stands for a node restart or an eviction.
            Say 'key API_SECURITY_TOKEN removed from Secret eai-secrets; java-gateway''s pod deleted'
            PatchFromFile 'secret' 'eai-secrets' '[{"op":"remove","path":"/data/API_SECURITY_TOKEN"}]'
            K delete pod -l app=java-gateway --wait=false
        }
        'crash' {
            # The service starts, fails to reach its database and exits; Kubernetes starts it again, waiting longer
            # each time (10 s, 20 s, 40 s ... up to 5 minutes): CrashLoopBackOff.
            Say 'usage-service now looks for its database at postgres-db-old'
            K set env deployment/usage-service -c usage-service USAGE_DB_HOST=postgres-db-old
        }
        'ready' {
            # A dependency goes away. java-gateway's readiness check is its own /health, which asks python-validator;
            # with no python-validator it answers 503, the gateway is marked not Ready and leaves its Service.
            Say 'python-validator scaled to 0 replicas'
            K scale deployment/python-validator --replicas=0
        }
        'helm' {
            # A deploy with a tag that was never built. The migration Jobs run first (pre-upgrade hooks) with the new
            # tag, so the first one cannot pull its image and never completes. --wait: Helm waits for everything;
            # --timeout: for at most 3 minutes; --rollback-on-failure (Helm 4's name for --atomic): if the upgrade
            # fails, Helm rolls back to the previous revision by itself. Takes about 3 to 4 minutes.
            Say "helm upgrade $Release with image.tag=$badTag, --wait --rollback-on-failure --timeout 3m"
            helm upgrade $Release $chart @hc -f (Join-Path $chart 'values-kind.yaml') --set-string "image.tag=$badTag" --wait --rollback-on-failure --timeout 3m
            Say "helm exit code $LASTEXITCODE (non-zero expected); revisions:"
            helm history $Release @hc --max 4
        }
        'oom' {
            # A memory limit below what the process needs. The kernel kills the container the moment it goes over
            # (exit code 137, reason OOMKilled); the kubelet restarts it, and it is killed again.
            Say 'notification-service''s memory limit set to 40Mi'
            K set resources deployment/notification-service -c notification-service --requests=memory=32Mi --limits=memory=40Mi
        }
        'poison' {
            # A message that is not JSON, written straight to grid-alerts by Kafka's own console producer inside the
            # broker pod (the same tool an operator would use). notification-service reads it, finds it can never be
            # processed (a permanent failure) and moves it to grid-alerts.DLT at once. No pod changes state.
            Say 'one message that is not JSON put on grid-alerts'
            'drill: this is not JSON {' | kubectl @kc exec -i eai-dual-role-0 -c kafka -- /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server eai-kafka-bootstrap:9092 --topic grid-alerts 2>&1 | Out-Null
        }
        'broker' {
            # The only broker goes away (in production: a node failure). Strimzi's operator notices and creates the
            # pod again, with the same name and the same disk (its PersistentVolumeClaim), so no event is lost.
            Say 'pod eai-dual-role-0 (the Kafka broker) deleted'
            K delete pod eai-dual-role-0 --wait=false
        }
    }
}

# ---------------------------------------------------------------------------------------------- repairing
function Invoke-Fix([string]$drill) {
    switch ($drill) {
        'pending' {
            # Back to the Deployment's previous pod template (the ReplicaSet that is still running).
            Say 'kubectl rollout undo deployment/notification-service'
            kubectl @kc rollout undo deployment/notification-service
            kubectl @kc rollout status deployment/notification-service --timeout=180s
            WaitTerminated 'notification-service'
        }
        'image' {
            Say 'kubectl rollout undo deployment/python-validator'
            kubectl @kc rollout undo deployment/python-validator
            kubectl @kc rollout status deployment/python-validator --timeout=180s
            WaitTerminated 'python-validator'
        }
        'secret' {
            # The Secret's source of truth is .env (scripts\k8s-helm.ps1 makes the Secret from it): apply it again.
            # The waiting pod is retried by the kubelet and starts by itself once the key is back.
            Say 'Secret eai-secrets made again from .env; waiting for java-gateway'
            kubectl @kc create secret generic eai-secrets "--from-env-file=$envFile" --dry-run=client -o yaml | kubectl --context $Context apply -f -
            kubectl @kc wait pod -l app=java-gateway --for=condition=Ready --timeout=300s
        }
        'crash' {
            # Put the right value back. The pod template is then the same as before, so the old ReplicaSet is reused.
            Say 'usage-service''s database host set back to postgres-db'
            kubectl @kc set env deployment/usage-service -c usage-service USAGE_DB_HOST=postgres-db
            kubectl @kc rollout status deployment/usage-service --timeout=300s
            WaitTerminated 'usage-service'
        }
        'ready' {
            # The chart's value (values.yaml: pythonValidator.replicas). The gateway turns Ready at its next check.
            Say 'python-validator scaled back to 2; waiting for java-gateway to turn Ready'
            kubectl @kc scale deployment/python-validator --replicas=2
            kubectl @kc rollout status deployment/python-validator --timeout=180s
            kubectl @kc wait pod -l app=java-gateway --for=condition=Ready --timeout=120s
        }
        'helm' {
            # Helm has already rolled back. What it leaves behind: the hook Job that could not pull its image (hooks
            # are not part of a revision's objects, so a rollback does not remove them). Delete every Job whose pod
            # template uses the bad tag; the next real upgrade makes the Jobs again.
            Say "Jobs left behind with the tag ${badTag}:"
            $jobs = kubectl @kc get jobs -o 'custom-columns=NAME:.metadata.name,IMAGES:.spec.template.spec.containers[*].image' --no-headers
            foreach ($line in $jobs) {
                if ($line -match $badTag) {
                    $name = ($line -split '\s+')[0]
                    kubectl @kc delete job $name
                }
            }
            helm history $Release @hc --max 4
        }
        'oom' {
            # Let Helm put the chart's values back: this is how a hand edit is undone for good. Helm 4 applies its
            # objects server-side; a field last written by kubectl with a different value is a conflict, and Helm
            # stops. scripts\k8s-helm.ps1 -ForceConflicts tells it to take those fields over (Part A explains).
            Say 'scripts\k8s-helm.ps1: the chart''s values put back (about 2 minutes)'
            powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'k8s-helm.ps1') -Namespace $Namespace -Context $Context
            if ($LASTEXITCODE -ne 0) {
                Say 'Helm refused (a field-ownership conflict?): again with -ForceConflicts'
                powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'k8s-helm.ps1') -Namespace $Namespace -Context $Context -ForceConflicts
            }
            WaitTerminated 'notification-service'
        }
        'poison' {
            # Nothing in the cluster is broken: the consumer did its job. The decision is human: discard the message,
            # or fix whatever produced it and replay (python -m app.replay grid-alerts.DLT). First, read it.
            # Kafka's console consumer prints each message as one record: the partition and offset, then the headers
            # (name:value, separated by commas), then a tab and the value. One header holds a stack trace with line
            # breaks, so the useful headers are picked out by name instead of printing the record as it comes.
            Say 'the last message on grid-alerts.DLT (reading for up to 15 s):'
            $raw = (kubectl @kc exec eai-dual-role-0 -c kafka -- /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server eai-kafka-bootstrap:9092 --topic grid-alerts.DLT --from-beginning --property print.headers=true --property print.partition=true --property print.offset=true --timeout-ms 15000 2>$null) -join "`n"
            $last = ($raw -split 'kafka_dlt-original-topic:')[-1]           # the last record, from its first header on
            foreach ($h in 'original-partition', 'original-offset', 'original-consumer-group', 'exception-fqcn', 'exception-message') {
                if ($last -match "kafka_dlt-${h}:([^,]*)") { "  ${h}: $($Matches[1])" }
            }
            if ($last -match '^([^,]*)') { "  original-topic: $($Matches[1])" }
            if ($last -match 'notification_dlt-attempts:(\d+)\s+(.*)$') { "  attempts: $($Matches[1])"; "  value: $($Matches[2])" }
            # Partition and offset on the DLT come just before the headers (the end of the text before the split).
            $before = ($raw -split 'kafka_dlt-original-topic:')[-2]
            if ($before -match 'Partition:(\d+)\s+Offset:(\d+)\s*$') { "  on grid-alerts.DLT: partition $($Matches[1]), offset $($Matches[2])" }
        }
        'broker' {
            # Nothing to repair: wait until Strimzi reports the cluster and both connectors Ready again.
            Say 'waiting for Kafka and the connectors to be Ready'
            # Connect is the slowest to recover: its own health check fails while the broker is away, so the kubelet may
            # restart it once (liveness), and it reports Ready again only after it has re-read its topics.
            kubectl @kc wait kafka/eai --for=condition=Ready --timeout=600s
            kubectl @kc wait pod/eai-dual-role-0 --for=condition=Ready --timeout=300s
            kubectl @kc wait pod/eai-connect-connect-0 --for=condition=Ready --timeout=300s
            kubectl @kc wait kafkaconnect/eai-connect --for=condition=Ready --timeout=300s
            kubectl @kc wait kafkaconnector --all --for=condition=Ready --timeout=300s
            Write-Host 'The laptop''s forward to the broker followed the old pod: run scripts\k8s-forward.ps1 again.'
        }
    }
}

# ---------------------------------------------------------------------------------------------- checking
# Healthy means: every Deployment and the StatefulSet have all their replicas ready and up to date, and as many
# replicas as the chart asks for; every pod is Running and Ready (or a finished Job's pod), every Job has succeeded,
# and Kafka and both connectors are Ready. CI runs this same check after installing the chart (Stage 7).
function Invoke-Check() {
    $ok = $true
    $workloads = kubectl @kc get deployments,statefulsets --no-headers -o 'custom-columns=NAME:.metadata.name,WANT:.spec.replicas,READY:.status.readyReplicas,UPDATED:.status.updatedReplicas'
    foreach ($line in $workloads) {
        $f = $line -split '\s+'
        # A workload with no pods has no readyReplicas field at all, which kubectl prints as <none>: read it as 0.
        # (Before Stage 7 the mismatch between <none> and 0 was what caught a Deployment scaled to 0, by accident.)
        $ready = if ($f[2] -eq '<none>') { '0' } else { $f[2] }
        $updated = if ($f[3] -eq '<none>') { '0' } else { $f[3] }
        if ($f[1] -ne $ready -or $f[1] -ne $updated) { Write-Host "NOT OK  $($f[0]): want $($f[1]), ready $ready, up to date $updated" -ForegroundColor Red; $ok = $false }
    }
    # Stage 7: the chart's own numbers. 'helm get manifest' prints the objects of the release's current revision, as
    # rendered from the chart and its values. For each Deployment and StatefulSet in it, the replica count the chart
    # asks for (1 when the template sets none, Kubernetes' default) is compared with the live object's. A count changed
    # by hand (kubectl scale) or a workload deleted is reported here on purpose, with the chart's number to go back to.
    $manifest = (helm get manifest $Release @hc 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0 -or -not $manifest) { Write-Host "NOT OK  no Helm release $Release in namespace $Namespace" -ForegroundColor Red; $ok = $false }
    foreach ($doc in ($manifest -split '(?m)^---\s*$')) {
        # (?m): ^ and $ match at every line. Top-level fields start in column 1, metadata.name and spec.replicas in
        # column 3; the deeper 'name:' lines (containers, labels) are indented further and do not match.
        if ($doc -notmatch '(?m)^kind:\s*(Deployment|StatefulSet)\s*$') { continue }
        $kind = $Matches[1].ToLower()
        if ($doc -notmatch '(?m)^  name:\s*(\S+)') { continue }
        $name = $Matches[1]
        $want = if ($doc -match '(?m)^  replicas:\s*(\d+)') { $Matches[1] } else { '1' }
        $live = kubectl @kc get $kind $name -o 'jsonpath={.spec.replicas}' 2>$null
        if ($LASTEXITCODE -ne 0) { Write-Host "NOT OK  $kind $($name): in the chart but not in the cluster (deleted?)" -ForegroundColor Red; $ok = $false }
        elseif ($live -ne $want) { Write-Host "NOT OK  $($name): the chart asks for $want replicas, the cluster has $live (scaled by hand? scripts\k8s-helm.ps1 puts the chart's number back)" -ForegroundColor Red; $ok = $false }
    }
    $pods = kubectl @kc get pods --no-headers -o 'custom-columns=NAME:.metadata.name,PHASE:.status.phase,READY:.status.containerStatuses[*].ready,DEL:.metadata.deletionTimestamp'
    foreach ($line in $pods) {
        $f = $line -split '\s+'
        if ($f[1] -eq 'Succeeded') { continue }
        if ($f[3] -ne '<none>') { Write-Host "(pod $($f[0]) is being removed; not counted)"; continue }
        if ($f[1] -ne 'Running' -or $f[2] -match 'false') { Write-Host "NOT OK  pod $($f[0]): $($f[1]), ready $($f[2])" -ForegroundColor Red; $ok = $false }
    }
    $jobs = kubectl @kc get jobs --no-headers -o 'custom-columns=NAME:.metadata.name,SUCCEEDED:.status.succeeded'
    foreach ($line in $jobs) {
        $f = $line -split '\s+'
        if ($f[1] -ne '1') { Write-Host "NOT OK  job $($f[0]): not succeeded" -ForegroundColor Red; $ok = $false }
    }
    kubectl @kc wait kafka/eai kafkaconnect/eai-connect --for=condition=Ready --timeout=5s 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Host 'NOT OK  Kafka or Kafka Connect not Ready' -ForegroundColor Red; $ok = $false }
    kubectl @kc wait kafkaconnector --all --for=condition=Ready --timeout=5s 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Host 'NOT OK  a connector is not Ready' -ForegroundColor Red; $ok = $false }
    if ($ok) { Write-Host "OK  everything in namespace $Namespace is healthy" -ForegroundColor Green; exit 0 }
    exit 1
}

# ---------------------------------------------------------------------------------------------- main
if ($Check) { Invoke-Check }
if ($Reveal) {
    if (Test-Path $blindFile) { Write-Host "The blind drill was: $(Get-Content $blindFile)" } else { Write-Host 'No blind drill is open.' }
    exit 0
}
if ($Blind) {
    if (Test-Path $blindFile) { Write-Host "A blind drill is still open; repair it first (-Fix blind), or see it (-Reveal)." -ForegroundColor Red; exit 1 }
    $pick = Get-Random -InputObject $blindable
    Set-Content -Path $blindFile -Value $pick -Encoding ASCII
    $script:quiet = $true
    Invoke-Break $pick
    $script:quiet = $false
    Write-Host "Something in namespace $Namespace has been broken. Find it with the triage routine: kubectl -n $Namespace get pods" -ForegroundColor Yellow
    Write-Host 'When found and repaired: -Check. Stuck: -Reveal, then -Fix blind.'
    exit 0
}
if ($Break) { Invoke-Break $Break; exit 0 }
if ($Fix) {
    if ($Fix -eq 'blind') {
        if (-not (Test-Path $blindFile)) { Write-Host 'No blind drill is open.' -ForegroundColor Red; exit 1 }
        $Fix = (Get-Content $blindFile).Trim()
        Write-Host "The blind drill was: $Fix"
    }
    Invoke-Fix $Fix
    if ((Test-Path $blindFile) -and ((Get-Content $blindFile).Trim() -eq $Fix)) { Remove-Item $blindFile }
    exit 0
}
Write-Host 'Give -Break <drill>, -Fix <drill> (or -Fix blind), -Blind, -Reveal or -Check (see the top of this script).'
