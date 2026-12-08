# Opens the same addresses on this machine that the Compose stack publishes, by kubectl port-forward, so that every
# existing script (get-token.ps1, Invoke-RestMethod lines, psql through Docker, kafka_lag.py) works unchanged:
#   127.0.0.1:8081 -> java-gateway   127.0.0.1:8082 -> python-validator
#   127.0.0.1:8180 -> keycloak:8080  127.0.0.1:5432 -> postgres-db
#   127.0.0.1:8083 -> Kafka Connect's REST API (Stage 2)
#   127.0.0.1:8085 -> schema-registry:8080 (Stage 2)
#   127.0.0.1:9092 -> the Kafka broker pod's "laptop" listener, port 9094 (Stage 2; see deploy\helm\eai\templates\kafka\kafka.yaml)
#   127.0.0.1:8084 -> usage-service's read endpoint and health (Stage 3)
#   127.0.0.1:8087 -> notification-service's read endpoint and health (Stage 3)
#   127.0.0.1:3000 -> Grafana, 127.0.0.1:9090 -> Prometheus, both in the namespace monitoring (Stage 5; they report
#                     NOT open on a cluster without scripts\k8s-monitoring.ps1)
# Each forward runs as a hidden kubectl process; their process numbers are kept in a file in %TEMP%, so -Stop can end
# exactly those. A forward follows ONE pod: when that pod is replaced, the forward stops working; run this again.
# Forwards whose Service or pod does not exist (for example Kafka before Stage 2 is deployed, or the two consumers
# before Stage 3) report NOT open.
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1          # (re)open all
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1 -Stop    # close them
# The Compose stack must be stopped: it publishes the same ports.
param(
    [string]$Namespace = 'eai',
    [string]$Context = 'kind-eai',
    [switch]$Stop
)
$ErrorActionPreference = 'Continue'
$pidFile = Join-Path $env:TEMP "eai-port-forward-$Namespace.txt"
# Target: a Service (kubectl picks one of its pods), or for Kafka the broker pod itself: the client must reach the
# broker it was told about, and Strimzi names that pod <cluster>-<pool>-<node id>.
$forwards = @(
    @{ Target = 'service/java-gateway';          Local = 8081; Remote = 8081 },
    @{ Target = 'service/python-validator';      Local = 8082; Remote = 8082 },
    @{ Target = 'service/keycloak';              Local = 8180; Remote = 8080 },
    @{ Target = 'service/postgres-db';           Local = 5432; Remote = 5432 },
    @{ Target = 'service/eai-connect-connect-api'; Local = 8083; Remote = 8083 },
    @{ Target = 'service/schema-registry';       Local = 8085; Remote = 8080 },
    @{ Target = 'pod/eai-dual-role-0';           Local = 9092; Remote = 9094 },
    @{ Target = 'service/usage-service';         Local = 8084; Remote = 8084 },
    @{ Target = 'service/notification-service';  Local = 8087; Remote = 8087 },
    # Ns: these two live in another namespace than the backend's.
    @{ Target = 'service/monitoring-grafana';    Local = 3000; Remote = 80;   Ns = 'monitoring' },
    @{ Target = 'service/monitoring-kube-prometheus-prometheus'; Local = 9090; Remote = 9090; Ns = 'monitoring' }
)

# Close forwards opened earlier by this script (always first, so that running it again replaces them).
if (Test-Path $pidFile) {
    foreach ($id in Get-Content $pidFile) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    Remove-Item $pidFile
    Write-Host 'earlier port-forwards closed'
}
if ($Stop) { exit 0 }

$kubectl = (Get-Command kubectl).Source
foreach ($f in $forwards) {
    $ns = if ($f.Ns) { $f.Ns } else { $Namespace }
    # --address 127.0.0.1: listen on IPv4 loopback only, never on the network.
    $p = Start-Process -FilePath $kubectl -PassThru -WindowStyle Hidden -ArgumentList @(
        '--context', $Context, '-n', $ns, 'port-forward', $f.Target,
        "$($f.Local):$($f.Remote)", '--address', '127.0.0.1')
    Add-Content -Path $pidFile -Value $p.Id
}
Start-Sleep -Seconds 3
# Check each port by opening a TCP connection to it, as a client would.
foreach ($f in $forwards) {
    $client = New-Object System.Net.Sockets.TcpClient
    try { $client.Connect('127.0.0.1', $f.Local); Write-Host "127.0.0.1:$($f.Local) -> $($f.Target):$($f.Remote)  open" -ForegroundColor Green }
    catch { Write-Host "127.0.0.1:$($f.Local) -> $($f.Target):$($f.Remote)  NOT open" -ForegroundColor Red }
    finally { $client.Close() }
}
