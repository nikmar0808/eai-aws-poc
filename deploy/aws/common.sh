# Shared by every step scripts\aws-stack.ps1 runs ON THE MACHINE (through Systems Manager Run Command, as root).
# scripts\aws-stack.ps1 puts two lines before this file: TAG=<the 12-character image tag> (the build to install) and
# DBHOST=<the RDS database's address> (the session layer's output db_address; Stage 3).
# Nothing here prints a password: values are only measured (length) and compared (MD5), inside variables.
# Prints to the Run Command output and appends everything to /var/log/eai-stack.log on the machine.
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml          # k3s's own kubeconfig (root only)
export PATH=$PATH:/usr/local/bin                     # k3s's kubectl and Helm live here
REG=591019227587.dkr.ecr.ap-south-1.amazonaws.com    # the account's ECR registry
CHART_VERSION=0.1.0-sha-$TAG                         # CI publishes the chart as <version>-sha-<tag> (Stage 1B)
STRIMZI_VERSION=1.3.1                                # as scripts/k8s-strimzi.ps1 and CI
KPS_VERSION=94.5.0                                   # kube-prometheus-stack, as scripts/k8s-monitoring.ps1
ESO_VERSION=3.0.0                                    # the External Secrets Operator (Stage 4; newest on 19 Dec 2026)
PARAMS=/eai-aws-poc/session                          # where the session layer keeps the passwords (Stage 4)
# The Secret eai-secrets: its seven keys (the chart's, as in .env) and the parameter under $PARAMS each comes from.
SECRET_KEYS="POSTGRES_PASSWORD:db-master-password API_SECURITY_TOKEN:api-security-token KEYCLOAK_ADMIN_PASSWORD:keycloak-admin-password KEYCLOAK_CLIENT_SECRET:keycloak-client-secret DEBEZIUM_DB_PASSWORD:debezium-db-password USAGE_DB_PASSWORD:usage-db-password NOTIFICATION_DB_PASSWORD:notification-db-password"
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

# kubectl apply of a file, retried for up to 2 minutes (Stage 4): just after the External Secrets Operator starts, its
# webhook may not answer yet (its certificate is still being made), and the API server then refuses the object. The
# pre-check never needed a retry; this is the safety net.
apply_retry() {
  for i in $(seq 1 24); do
    kubectl apply -f "$1" && return 0
    echo "  apply of $1 refused (the operator's webhook not ready yet?), try $i of 24"; sleep 5
  done
  return 1
}

# The Secret eai-secrets as the External Secrets Operator keeps it (Stage 4), checked without printing a value: the
# operator's pods, the store and the ExternalSecret with their status, who owns the Secret, and for each key its length
# and whether it equals its parameter (read again here with the machine's role; both sides compared by MD5, inside
# variables). Then the checksum the chart wrote from the live Secret into java-gateway's pod template: an empty or
# missing Secret hashes to 44136fa3..., which would mean the chart rendered before the Secret existed.
secretcheck() {
  echo "-- operator pods"; kubectl -n external-secrets get pods --no-headers
  echo "-- store";          kubectl get clustersecretstore eai-parameter-store --no-headers
  echo "-- externalsecret"; kubectl -n eai get externalsecret eai-secrets --no-headers
  echo "-- Secret eai-secrets: made by $(kubectl -n eai get secret eai-secrets -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}'), $(kubectl -n eai get secret eai-secrets -o go-template='{{len .data}}') keys"
  echo "-- each key: length, and whether it equals its parameter (compared by MD5 on the machine; nothing printed)"
  local bad=0 kv k p s a r
  for kv in $SECRET_KEYS; do
    k=${kv%%:*}; p=$PARAMS/${kv#*:}
    s=$(kubectl -n eai get secret eai-secrets -o jsonpath="{.data.$k}" | base64 -d)
    a=$(aws ssm get-parameter --region ap-south-1 --name "$p" --with-decryption --query Parameter.Value --output text 2>/dev/null)
    if [ -n "$s" ] && [ "$(printf %s "$s" | md5sum)" = "$(printf %s "$a" | md5sum)" ]; then r=same; else r=DIFFERENT; bad=1; fi
    echo "  $k: ${#s} characters, $r as $p"
  done
  s=; a=
  [ $bad = 0 ] && echo "OK  all 7 keys equal their parameters" || echo "NOT OK  a key is empty or differs from its parameter"
  echo "-- operator log lines naming error or denied (last 10; none expected)"
  kubectl -n external-secrets logs deploy/external-secrets --tail=1000 2>&1 | grep -iE 'error|denied' | tail -10
  echo "-- checksum/secrets of java-gateway's pod template (44136fa355b3678a... would mean: no Secret seen at render)"
  kubectl -n eai get deploy java-gateway -o go-template='{{index .spec.template.metadata.annotations "checksum/secrets"}}{{"\n"}}' 2>&1
  return $bad
}
