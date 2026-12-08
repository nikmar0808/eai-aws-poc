# Installs (or upgrades) the Strimzi operator with Helm: the program that runs Kafka, Kafka Connect, topics and
# connectors from their resources (Overview, lesson A11). Cluster-level work, done once per cluster, like
# metrics-server in scripts\kind-up.ps1; on a real project the platform team would usually own it.
#   1. the operator's namespace (strimzi) and the namespace it looks after (eai)
#   2. helm upgrade --install from Strimzi's chart, version pinned; the chart also installs Strimzi's resource kinds
#      (CustomResourceDefinitions: Kafka, KafkaNodePool, KafkaTopic, KafkaConnect, KafkaConnector, ...)
#   3. waits until the operator runs, and lists the resource kinds it added
# Safe to run again: "upgrade --install" installs the first time and changes only what differs afterwards.
# Usage (from the repository root, with the cluster up):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-strimzi.ps1
param(
    [string]$Namespace = 'strimzi',        # where the operator itself runs
    [string]$Watch = 'eai',                # the namespace(s) whose Kafka resources it acts on; several: 'eai,other'
    [string]$Context = 'kind-eai',
    [string]$Version = '1.3.1'             # Strimzi release, pinned; must match the Kafka image in deploy\kafka-connect
)
$ErrorActionPreference = 'Continue'
function Fail([string]$message) { Write-Host "FAILED: $message" -ForegroundColor Red; exit 1 }
function Say([string]$message) { Write-Host "== $message" -ForegroundColor Cyan }

# ---- 1. Namespaces. The operator gets permissions inside each watched namespace, so those must exist first.
foreach ($ns in @($Namespace) + $Watch.Split(',')) {
    Say "namespace $ns"
    kubectl --context $Context create namespace $ns --dry-run=client -o yaml | kubectl --context $Context apply -f -
    if ($LASTEXITCODE -ne 0) { Fail "no cluster for context $Context? Run scripts\kind-up.ps1 first." }
}

# ---- 2. The chart. Strimzi publishes it as an OCI artifact on quay.io (a container registry also stores charts), so
#      no "helm repo add" is needed. watchNamespaces={eai}: act on Kafka resources in eai only (the braces are Helm's
#      way of writing a list on the command line). --wait: return when the operator's pod is ready.
Say "Strimzi operator $Version (Helm release strimzi in namespace $Namespace, watching $Watch)"
helm upgrade --install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator --version $Version `
    --kube-context $Context -n $Namespace --set "watchNamespaces={$Watch}" --wait --timeout 5m
if ($LASTEXITCODE -ne 0) { Fail 'helm install of the Strimzi operator failed' }

# ---- 3. What was installed.
Say 'operator pod and the resource kinds Strimzi added'
kubectl --context $Context -n $Namespace get pods -o wide
kubectl --context $Context get crd -o name | Select-String 'strimzi.io'
Write-Host "Strimzi $Version is running. Next: scripts\k8s-images.ps1, then scripts\k8s-helm.ps1" -ForegroundColor Green
