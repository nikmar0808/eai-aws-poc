# Removes the local Kubernetes cluster. The image registry and its images are KEPT by default, so the next
# kind-up.ps1 does not need every image pushed again; -All removes the registry and its images as well.
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File scripts\kind-down.ps1          # cluster only
#   powershell -ExecutionPolicy Bypass -File scripts\kind-down.ps1 -All     # cluster, registry and its images
# Everything inside the cluster (pods, databases, Kafka topics) is lost with the cluster: it is throwaway by design.
param(
    [string]$ClusterName = 'eai',
    [string]$RegistryName = 'eai-registry',
    [switch]$All                               # also remove the registry container and its volume
)
$ErrorActionPreference = 'Continue'

# kind delete removes the node containers and the cluster's entry in the kubectl configuration. It succeeds,
# and says so, even when there is no such cluster.
Write-Host "== kind cluster $ClusterName" -ForegroundColor Cyan
kind delete cluster --name $ClusterName

if ($All) {
    Write-Host "== registry $RegistryName and its images" -ForegroundColor Cyan
    docker rm -f $RegistryName 2>$null | Out-Null                 # the container (no error if it is not there)
    docker volume rm "${RegistryName}-data" 2>$null | Out-Null    # the volume holding the pushed images
    Write-Host 'removed'
} else {
    Write-Host "Registry $RegistryName kept (run with -All to remove it and its images)."
}
