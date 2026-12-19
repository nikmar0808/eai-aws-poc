# The whole stack onto the machine's empty k3s, in the order the Stage 2 pre-check proved (round 2, phase D: healthy
# 326 seconds after the start). Run by scripts\aws-stack.ps1 -Step Install, after deploy/aws/common.sh. Expects the
# two values files scripts\aws-stack.ps1 copied first: /root/values-aws.yaml and /root/kube-prometheus-stack.yaml.
# Order matters on a 2-vCPU machine: the operators (small, with their CPU requests already lowered) first, the chart
# last, so every hook Job finds room. An upgrade from larger requests could NOT shrink itself (pre-check, phase C).
step "INSTALL START (tag $TAG, database $DBHOST)"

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

# The Secret the chart expects (secretName in values.yaml), with the same seven keys as .env.
# POSTGRES_PASSWORD (Stage 3): the RDS master password, which the session layer generated and stored in Parameter
# Store; read here with the machine's role (foundation, machine.tf). The six others: until Stage 4 brings Parameter
# Store for them too, random values made ON THE MACHINE; the services' own database users take theirs from here (the
# hook Jobs create those users on RDS with them). None is printed; all are gone with the session.
step "Secret eai-secrets: the database password from Parameter Store, the rest random; none printed"
DBPASS=$(aws ssm get-parameter --region ap-south-1 --name /eai-aws-poc/session/db-master-password --with-decryption --query Parameter.Value --output text) \
  && [ -n "$DBPASS" ] || { step "FAILED reading /eai-aws-poc/session/db-master-password"; exit 1; }
echo "database password read: ${#DBPASS} characters (expected 32)"
gen() { openssl rand -hex "$1"; }
kubectl -n eai create secret generic eai-secrets --dry-run=client -o yaml \
  --from-literal=POSTGRES_PASSWORD="$DBPASS" --from-literal=API_SECURITY_TOKEN=$(gen 24) \
  --from-literal=KEYCLOAK_ADMIN_PASSWORD=$(gen 16) --from-literal=KEYCLOAK_CLIENT_SECRET=$(gen 24) \
  --from-literal=DEBEZIUM_DB_PASSWORD=$(gen 16) --from-literal=USAGE_DB_PASSWORD=$(gen 16) \
  --from-literal=NOTIFICATION_DB_PASSWORD=$(gen 16) | kubectl apply -f -

# The chart, straight from ECR, as CI published it, with the database's address (postgres.enabled is false in
# values-aws.yaml, so the chart makes no PostgreSQL of its own). No --wait at a first install (as scripts/k8s-helm.ps1):
# the hook Jobs must run before the services can become ready. The waits follow, as in CI's k8s-kind job.
step "helm install eai from oci://$REG/eai-aws-poc/charts/eai --version $CHART_VERSION"
md5sum /root/values-aws.yaml
helm upgrade --install eai oci://$REG/eai-aws-poc/charts/eai --version $CHART_VERSION -n eai -f /root/values-aws.yaml \
  --set-string image.tag=$TAG --set-string postgres.host=$DBHOST --timeout 15m || { step "FAILED helm install"; kubectl -n eai get pods,jobs; exit 1; }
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
echo "-- the database: connections and replication slots"
dbcheck
echo "-- pods not Running or Succeeded (expected: none)"
kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
step "INSTALL END"
