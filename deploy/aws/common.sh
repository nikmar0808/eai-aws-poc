# Shared by every step scripts\aws-stack.ps1 runs ON THE MACHINE (through Systems Manager Run Command, as root).
# scripts\aws-stack.ps1 puts one line before this file: TAG=<the 12-character image tag> (the build to install).
# Prints to the Run Command output and appends everything to /var/log/eai-stack.log on the machine.
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml          # k3s's own kubeconfig (root only)
export PATH=$PATH:/usr/local/bin                     # k3s's kubectl and Helm live here
REG=591019227587.dkr.ecr.ap-south-1.amazonaws.com    # the account's ECR registry
CHART_VERSION=0.1.0-sha-$TAG                         # CI publishes the chart as <version>-sha-<tag> (Stage 1B)
STRIMZI_VERSION=1.3.1                                # as scripts/k8s-strimzi.ps1 and CI
KPS_VERSION=94.5.0                                   # kube-prometheus-stack, as scripts/k8s-monitoring.ps1
exec > >(tee -a /var/log/eai-stack.log) 2>&1
T0=$(date +%s)
step() { echo "## $(( $(date +%s) - T0 ))s  $*"; }   # a numbered milestone: seconds since this step began

# The health check of scripts/k8s-drill.ps1 -Check, in bash, for namespace eai: every Deployment and StatefulSet has
# all its replicas ready and up to date; every pod is Running and Ready (or a finished Job's pod); every Job has
# succeeded; Kafka, Kafka Connect and both connectors are Ready. Returns 0 when all is well.
health() {
  local ok=0 k="kubectl -n eai"
  while read -r n want ready upd; do
    [ "$ready" = "<none>" ] && ready=0; [ "$upd" = "<none>" ] && upd=0
    if [ "$want" != "$ready" ] || [ "$want" != "$upd" ]; then echo "NOT OK  $n: want $want, ready $ready, up to date $upd"; ok=1; fi
  done < <($k get deploy,sts --no-headers -o custom-columns=N:.metadata.name,W:.spec.replicas,R:.status.readyReplicas,U:.status.updatedReplicas)
  while read -r n phase ready del; do
    [ "$phase" = "Succeeded" ] && continue; [ "$del" != "<none>" ] && continue
    if [ "$phase" != "Running" ] || [[ "$ready" == *false* ]]; then echo "NOT OK  pod $n: $phase, ready $ready"; ok=1; fi
  done < <($k get pods --no-headers -o custom-columns=N:.metadata.name,P:.status.phase,R:.status.containerStatuses[*].ready,D:.metadata.deletionTimestamp)
  while read -r n s; do [ "$s" != "1" ] && { echo "NOT OK  job $n: not succeeded"; ok=1; }; done < <($k get jobs --no-headers -o custom-columns=N:.metadata.name,S:.status.succeeded)
  $k wait kafka/eai kafkaconnect/eai-connect --for=condition=Ready --timeout=5s >/dev/null 2>&1 || { echo "NOT OK  Kafka or Kafka Connect not Ready"; ok=1; }
  $k wait kafkaconnector --all --for=condition=Ready --timeout=5s >/dev/null 2>&1 || { echo "NOT OK  a connector is not Ready"; ok=1; }
  [ $ok = 0 ] && echo "OK  everything in namespace eai is healthy"
  return $ok
}

# What the machine uses now (the sizing evidence): memory and disk, the node and the 25 largest pods, and what the
# pods REQUEST (the scheduler places a pod only if its request still fits; that is what ran out in the pre-check).
measure() {
  echo "-- free -m"; free -m | head -2
  echo "-- disk /"; df -h / | tail -1
  echo "-- kubectl top node"; kubectl top node --no-headers
  echo "-- top 25 pods by memory"; kubectl top pods -A --sort-by=memory --no-headers | head -25
  echo "-- requested and limited on the node"
  kubectl describe node | sed -n '/Allocated resources/,/Events/p' | grep -E 'cpu|memory'
}
