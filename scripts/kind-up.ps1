# Creates the local Kubernetes cluster and its image registry, or repairs them if they already exist.
# Safe to run again at any time: every step first checks whether its work is already done.
#   1. checks that Docker Desktop is running
#   2. starts a local image registry container on 127.0.0.1:<port> (keeps its images in a Docker volume)
#   3. creates the kind cluster from deploy/kind/kind-config.yaml, unless it exists
#   4. tells every node that "localhost:<port>" means the registry container, and joins the registry to kind's network
#   5. publishes the registry's address in the cluster (ConfigMap local-registry-hosting, a kind convention)
#   6. installs metrics-server with Helm, so that "kubectl top" works
#   7. prints the nodes
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File scripts\kind-up.ps1
# The parameters exist so a throwaway copy can run beside the real one; normally none is given.
param(
    [string]$ClusterName = 'eai',             # must match "name:" in kind-config.yaml for the normal case
    [string]$RegistryName = 'eai-registry',   # the registry container's name, also its name on kind's network
    [int]$RegistryPort = 5001                 # images are pushed to and pulled from localhost:<port>
)
$ErrorActionPreference = 'Continue'           # native tools print progress on stderr; failures are checked by exit code
$repo = Split-Path -Parent $PSScriptRoot      # the repository root: this script lives in <root>\scripts
$config = Join-Path $repo 'deploy\kind\kind-config.yaml'
$context = "kind-$ClusterName"                # kind names the kubectl context "kind-<cluster name>"
$metricsChart = '3.14.0'                      # metrics-server chart version, pinned (app version 0.9.0)

function Fail([string]$message) { Write-Host "FAILED: $message" -ForegroundColor Red; exit 1 }
function Say([string]$message) { Write-Host "== $message" -ForegroundColor Cyan }

# ---- 1. Docker Desktop must be running: kind's nodes are Docker containers.
Say 'Docker Desktop running?'
docker info --format '{{.ServerVersion}}' > $null 2>&1
if ($LASTEXITCODE -ne 0) { Fail 'Docker is not answering. Start Docker Desktop and run this script again.' }
Write-Host 'yes'

# ---- 2. The registry: the official "registry" image, version 2, one container.
#      --restart=always    Docker starts it again after Docker Desktop restarts
#      -p 127.0.0.1:...    reachable only from this machine, never from the network
#      -v <name>-data      the pushed images live in a Docker volume, so they survive the container being replaced
Say "registry $RegistryName on 127.0.0.1:$RegistryPort"
$state = docker inspect -f '{{.State.Running}}' $RegistryName 2>$null
if ($LASTEXITCODE -ne 0) {
    docker run -d --restart=always -p "127.0.0.1:${RegistryPort}:5000" -v "${RegistryName}-data:/var/lib/registry" `
        --name $RegistryName registry:2 | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "could not start the registry container $RegistryName" }
    Write-Host 'created'
} elseif ($state -ne 'true') {
    docker start $RegistryName | Out-Null
    Write-Host 'existed, started'
} else { Write-Host 'already running' }

# ---- 3. The cluster, from the configuration file. --name overrides the file's name only for a throwaway copy.
#      --wait 300s     do not return until the control plane reports Ready (or five minutes have passed)
Say "kind cluster $ClusterName"
$clusters = @(kind get clusters 2>$null)
if ($clusters -contains $ClusterName) { Write-Host 'already exists' }
else {
    kind create cluster --config $config --name $ClusterName --wait 300s
    if ($LASTEXITCODE -ne 0) { Fail "kind create cluster failed for $ClusterName" }
}

# ---- 4. Link the registry. Inside a node, "localhost" is the node itself, not this machine, so each node's
#      containerd (the program that pulls images) is told: for "localhost:<port>", go to the registry container
#      by its name instead. containerd reads this from /etc/containerd/certs.d/<registry>/hosts.toml.
Say 'registry linked to every node'
$hosts = Join-Path $env:TEMP "hosts-$ClusterName.toml"
# LF line ends and no byte-order mark: the file is read by Linux inside the node.
[System.IO.File]::WriteAllText($hosts, "[host.`"http://${RegistryName}:5000`"]`n", (New-Object System.Text.UTF8Encoding($false)))
foreach ($node in @(kind get nodes --name $ClusterName)) {
    docker exec $node mkdir -p "/etc/containerd/certs.d/localhost:$RegistryPort"
    docker cp $hosts "${node}:/etc/containerd/certs.d/localhost:$RegistryPort/hosts.toml"
    if ($LASTEXITCODE -ne 0) { Fail "could not write hosts.toml into $node" }
    Write-Host "$node : localhost:$RegistryPort -> http://${RegistryName}:5000"
}
Remove-Item $hosts
# The nodes reach the registry by name only if both are on the same Docker network, which kind calls "kind".
$networks = docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' $RegistryName
if ($networks -notmatch '\bkind\b') { docker network connect kind $RegistryName; Write-Host 'registry joined the kind network' }
else { Write-Host 'registry already on the kind network' }

# ---- 5. A ConfigMap that tells tools which registry this cluster uses (a convention kind documents; harmless).
Say 'ConfigMap local-registry-hosting'
$cm = @"
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:$RegistryPort"
"@
$cm | kubectl --context $context apply -f -
if ($LASTEXITCODE -ne 0) { Fail 'kubectl apply of the ConfigMap failed' }

# ---- 6. metrics-server, from its Helm chart. kind's kubelets use self-signed certificates, so metrics-server is
#      told not to verify them (--kubelet-insecure-tls). This is for a laptop cluster only; never on a real cluster.
Say "metrics-server (Helm chart $metricsChart)"
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ --force-update > $null
helm upgrade --install metrics-server metrics-server/metrics-server --version $metricsChart `
    --namespace kube-system --kube-context $context --set 'args={--kubelet-insecure-tls}' --wait --timeout 5m
if ($LASTEXITCODE -ne 0) { Fail 'helm install of metrics-server failed' }

# ---- 7. Done: show the nodes.
Say 'nodes'
kubectl --context $context get nodes -o wide
Write-Host "Cluster $ClusterName ready. kubectl context: $context. Registry: localhost:$RegistryPort" -ForegroundColor Green
