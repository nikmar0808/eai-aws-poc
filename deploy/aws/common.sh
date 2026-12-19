# Shared by every step scripts\aws-stack.ps1 runs ON THE MACHINE (through Systems Manager Run Command, as root).
# scripts\aws-stack.ps1 puts two lines before this file: TAG=<the 12-character image tag> (the build to install) and
# DBHOST=<the RDS database's address> (the session layer's output db_address; Stage 3).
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

# The database, seen from inside (Stage 3), read only: who is connected and whether each connection is encrypted, and
# the two replication slots: whether Debezium reads them (active), how far behind the server's position each confirmed
# reader is (behind_flush), how much change log each holds back (retained; the 2 GB cap invalidates it beyond that) and
# how much more it may hold (safe_left). Runs psql in a short-lived pod with the image the chart's Jobs use (already on
# the machine) and the master password from the Secret, so nothing has to be installed on the machine.
dbcheck() {
  kubectl -n eai delete pod db-check --ignore-not-found --wait=true >/dev/null
  kubectl -n eai apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: db-check
spec:
  restartPolicy: Never
  containers:
    - name: psql
      image: postgres:16-alpine
      env:
        - { name: PGHOST, value: "$DBHOST" }
        - { name: PGUSER, value: smart_meter_admin }
        - { name: PGDATABASE, value: smart_meter_warehouse }
        - { name: PGPASSWORD, valueFrom: { secretKeyRef: { name: eai-secrets, key: POSTGRES_PASSWORD } } }
      args:
        - psql
        - -X
        - -c
        - "SELECT version();"
        - -c
        - "SELECT a.usename, a.datname, count(*) AS conns, bool_and(s.ssl) AS all_tls, min(s.version) AS tls FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid) WHERE a.usename IS NOT NULL GROUP BY 1, 2 ORDER BY 1, 2;"
        - -c
        - "SELECT slot_name, database, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)) AS behind_flush, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained, pg_size_pretty(safe_wal_size) AS safe_left, now()::time(0) AS at FROM pg_replication_slots ORDER BY 1;"
      resources:
        requests: { memory: 16Mi, cpu: 10m }
        limits: { memory: 64Mi }
YAML
  kubectl -n eai wait pod/db-check --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s >/dev/null || echo "NOT OK  the check pod did not finish: $(kubectl -n eai get pod db-check -o jsonpath='{.status.phase}')"
  kubectl -n eai logs db-check
  kubectl -n eai delete pod db-check --wait=false >/dev/null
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
