# Installs (or upgrades) the monitoring stack with Helm: Prometheus, Grafana, the Prometheus Operator and
# kube-state-metrics, from the kube-prometheus-stack chart, trimmed for the laptop by
# deploy\monitoring\kube-prometheus-stack.yaml (Stage 5). Cluster-level work, done once per cluster, like the Strimzi
# operator (scripts\k8s-strimzi.ps1); on a real project the platform team usually owns it, and application teams add
# their own PodMonitors, rules and dashboards (the eai chart does, with monitoring.enabled).
#   1. the namespace monitoring
#   2. helm upgrade --install, chart version pinned; the chart also installs the operator's resource kinds
#      (CustomResourceDefinitions: Prometheus, PodMonitor, ServiceMonitor, PrometheusRule, ...)
#   3. waits until every pod is ready; shows them, and how to read Grafana's administrator password
# Safe to run again: "upgrade --install" installs the first time and changes only what differs afterwards.
# Usage (from the repository root, with the cluster up):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-monitoring.ps1
param(
    [string]$Namespace = 'monitoring',
    [string]$Release = 'monitoring',       # also the first part of every object's name: monitoring-grafana, ...
    [string]$Context = 'kind-eai',
    [string]$Version = '94.5.0'            # the chart's version, pinned: change it on purpose, after reading the chart's
                                           # upgrade notes (major versions change CRDs and values); '' takes the newest
)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
$values = Join-Path $repo 'deploy\monitoring\kube-prometheus-stack.yaml'
# The chart is published as an OCI artifact on GitHub's container registry, like Strimzi's on quay.io: no "helm repo add".
$chart = 'oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack'
function Fail([string]$message) { Write-Host "FAILED: $message" -ForegroundColor Red; exit 1 }
function Say([string]$message) { Write-Host "== $message" -ForegroundColor Cyan }

Say "namespace $Namespace (context $Context)"
kubectl --context $Context create namespace $Namespace --dry-run=client -o yaml | kubectl --context $Context apply -f -
if ($LASTEXITCODE -ne 0) { Fail "no cluster for context $Context? Run scripts\kind-up.ps1 first." }

$versionArgs = @()
if ($Version) { $versionArgs = @('--version', $Version) }
Say "kube-prometheus-stack $(if ($Version) { $Version } else { '(newest)' }) as release $Release"
# --wait: return when every pod is ready (the first time this includes pulling the images: a few minutes).
helm upgrade --install $Release $chart @versionArgs --kube-context $Context -n $Namespace -f $values --wait --timeout 10m
if ($LASTEXITCODE -ne 0) { Fail "helm install of the monitoring stack failed (kubectl -n $Namespace get pods; helm -n $Namespace status $Release)" }

Say 'what runs'
helm list --kube-context $Context -n $Namespace
kubectl --context $Context -n $Namespace get pods -o wide
kubectl --context $Context get crd -o name | Select-String 'monitoring.coreos.com'
Write-Host "Grafana's administrator is admin; its password: kubectl -n $Namespace get secret $Release-grafana -o jsonpath='{.data.admin-password}' (base64-encoded)" -ForegroundColor Green
Write-Host "Next: scripts\k8s-helm.ps1 (the eai chart adds its PodMonitor, alert rule and dashboard), then scripts\k8s-forward.ps1" -ForegroundColor Green
