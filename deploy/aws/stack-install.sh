# The whole stack onto the machine's empty k3s, in the order the Stage 2 pre-check proved (round 2, phase D: healthy
# 326 seconds after the start). Run by scripts\aws-stack.ps1 -Step Install, after deploy/aws/common.sh. Expects the
# two values files scripts\aws-stack.ps1 copied first: /root/values-aws.yaml and /root/kube-prometheus-stack.yaml.
# Order matters on a 2-vCPU machine: the operators (small, with their CPU requests already lowered) first, the chart
# last, so every hook Job finds room. An upgrade from larger requests could NOT shrink itself (pre-check, phase C).
step "INSTALL START (tag $TAG, database $DBHOST, public address $API)"

step "ECR sign-in for Helm, with the machine's role"
aws ecr get-login-password --region ap-south-1 | helm registry login --username AWS --password-stdin $REG || { step "FAILED registry login"; exit 1; }

step "namespaces strimzi, eai"
kubectl create namespace strimzi --dry-run=client -o yaml | kubectl apply -f -
kubectl create namespace eai --dry-run=client -o yaml | kubectl apply -f -

# The Strimzi operator, watching namespace eai. Its CPU request lowered from 200m to 100m from measurement.
step "Strimzi $STRIMZI_VERSION (CPU request 100m)"
helm upgrade --install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator --version $STRIMZI_VERSION \
  -n strimzi --set 'watchNamespaces={eai}' --set resources.requests.cpu=100m --wait --timeout 5m || { step "FAILED strimzi"; exit 1; }

# The monitoring stack with the repository's own settings (deploy/monitoring/kube-prometheus-stack.yaml).
step "kube-prometheus-stack $KPS_VERSION"
md5sum /root/kube-prometheus-stack.yaml
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install monitoring oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version $KPS_VERSION \
  -n monitoring -f /root/kube-prometheus-stack.yaml --wait --timeout 10m || { step "FAILED monitoring"; kubectl -n monitoring get pods; exit 1; }

# The Secret the chart expects (secretName in values.yaml: eai-secrets), with the same seven keys as .env. Stage 4: made
# by the External Secrets Operator from Parameter Store, BEFORE the chart, because the chart's hook Jobs create the
# database users with these passwords and its checksum/secrets annotations are computed from the live Secret when Helm
# renders. The session layer made the seven values (ephemeral, written through write-only arguments: none is in
# Terraform's state); the operator reads them with the machine's role through the metadata service, so no credential
# is stored in the cluster. Proven in the Stage 4 pre-check (round 1). Small CPU and memory requests: the operator's three
# pods used 1-12m CPU and 25-55 MiB each.
step "External Secrets Operator $ESO_VERSION"
helm upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets --version $ESO_VERSION \
  -n external-secrets --create-namespace \
  --set resources.requests.cpu=10m --set resources.requests.memory=64Mi \
  --set webhook.resources.requests.cpu=10m --set webhook.resources.requests.memory=32Mi \
  --set certController.resources.requests.cpu=10m --set certController.resources.requests.memory=64Mi \
  --wait --timeout 5m || { step "FAILED external-secrets"; kubectl -n external-secrets get pods; exit 1; }

# One store for the whole cluster: Parameter Store in Mumbai. No auth block: the operator's AWS SDK takes its default
# credential chain, which on this machine ends at the instance metadata service (IMDSv2, hop limit 2): the machine's role.
step "ClusterSecretStore eai-parameter-store (Parameter Store, the machine's role)"
cat > /root/eai-secret-store.yaml <<'YAML'
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata:
  name: eai-parameter-store
spec:
  provider:
    aws:
      service: ParameterStore
      region: ap-south-1
YAML
apply_retry /root/eai-secret-store.yaml || { step "FAILED applying the store"; exit 1; }
kubectl wait clustersecretstore/eai-parameter-store --for=condition=Ready --timeout=120s \
  || { kubectl describe clustersecretstore eai-parameter-store | tail -25; step "FAILED store not Ready"; exit 1; }

# The ExternalSecret that makes eai-secrets. creationPolicy Owner: the operator creates the Secret and owns it (it goes
# with the ExternalSecret). refreshInterval 1h: Parameter Store is read again every hour (standard throughput is free);
# a change can be pulled at once with: kubectl -n eai annotate externalsecret eai-secrets force-sync=$(date +%s) --overwrite
step "ExternalSecret eai-secrets (7 keys from $PARAMS/)"
{
  cat <<'YAML'
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: eai-secrets
  namespace: eai
spec:
  refreshInterval: 1h
  secretStoreRef: { kind: ClusterSecretStore, name: eai-parameter-store }
  target: { name: eai-secrets, creationPolicy: Owner }
  data:
YAML
  for kv in $SECRET_KEYS; do echo "    - { secretKey: ${kv%%:*}, remoteRef: { key: $PARAMS/${kv#*:} } }"; done
} > /root/eai-externalsecret.yaml
apply_retry /root/eai-externalsecret.yaml || { step "FAILED applying the ExternalSecret"; exit 1; }
kubectl -n eai wait externalsecret/eai-secrets --for=condition=Ready --timeout=120s || {
  kubectl -n eai describe externalsecret eai-secrets | tail -25
  kubectl -n external-secrets logs deploy/external-secrets --tail=40
  step "FAILED ExternalSecret not Ready"; exit 1; }
step "Secret eai-secrets synced: $(kubectl -n eai get secret eai-secrets -o go-template='{{len .data}}') keys"

# The chart, straight from ECR, as CI published it, with the database's address (postgres.enabled is false in
# values-aws.yaml, so the chart makes no PostgreSQL of its own) and the public address (Stage 5): Keycloak publishes it
# as its name, so every token's issuer is <address>/realms/eai, which the gateway demands. No --wait at a first install
# (as scripts/k8s-helm.ps1): the hook Jobs must run before the services can become ready. The waits follow, as in CI's
# k8s-kind job. The deploy job (deploy/aws/deploy.sh) keeps these three settings when it upgrades.
step "helm install eai from oci://$REG/eai-aws-poc/charts/eai --version $CHART_VERSION"
md5sum /root/values-aws.yaml
helm upgrade --install eai oci://$REG/eai-aws-poc/charts/eai --version $CHART_VERSION -n eai -f /root/values-aws.yaml \
  --set-string image.tag=$TAG --set-string postgres.host=$DBHOST \
  --set-string config.kcHostname=$API --set-string config.jwtIssuer=$API/realms/eai --timeout 15m || { step "FAILED helm install"; kubectl -n eai get pods,jobs; exit 1; }
step "helm returned"
k="kubectl -n eai"
for d in keycloak python-validator java-gateway schema-registry usage-service notification-service; do
  $k rollout status deployment/$d --timeout=600s; step "$d ready"
done
$k wait kafka/eai kafkaconnect/eai-connect --for=condition=Ready --timeout=600s; step "kafka and connect Ready"
$k wait kafkaconnector --all --for=condition=Ready --timeout=300s; step "connectors Ready"
kubectl -n monitoring rollout status statefulset/prometheus-monitoring-kube-prometheus-prometheus --timeout=300s; step "prometheus ready"
health; step "health exit code $?"
helm -n eai history eai
echo "-- the way in (Stage 5): the Ingress rules, and the same paths through Traefik on this machine (expected 200, 200, 401, 404)"
kubectl -n eai get ingress
for p in /health /realms/eai/.well-known/openid-configuration; do echo "  $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1$p)  GET $p"; done
echo "  $(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{}' http://127.0.0.1/api/v1/ingest/bulk)  POST /api/v1/ingest/bulk (no token)"
echo "  $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/realms/master/.well-known/openid-configuration)  GET /realms/master/... (not routed)"
echo "-- the Secret eai-secrets, kept by the External Secrets Operator"
secretcheck
echo "-- the database: connections and replication slots"
dbcheck
echo "-- pods not Running or Succeeded (expected: none)"
kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
step "INSTALL END"
