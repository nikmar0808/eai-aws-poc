# The e2e suite on AWS (Stage 5), run by scripts\aws-stack.ps1 -Step E2E after deploy/aws/common.sh (TAG, DBHOST, API).
# A Job in namespace eai, image python:3.14-slim (already on the machine: the chart's schema-register Job uses it):
#   - the code: the repository at the build's commit, downloaded from GitHub (the repository is public; no key);
#   - the way to the system under test: the gateway and Keycloak through the PUBLIC address (API Gateway, VPC Link,
#     Traefik), exactly as an outside client; validator, usage, notification, Kafka Connect and Kafka inside the cluster;
#     the database is RDS (the tests check rows directly);
#   - the passwords from the Secret eai-secrets, as environment variables; never printed;
#   - all tests except the resilience ones (they stop Compose containers by name), as in CI's k8s-kind job.
step "E2E START: commit $TAG, public address $API"
kubectl -n eai delete job e2e --ignore-not-found --wait=true >/dev/null
kubectl -n eai apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: e2e
spec:
  backoffLimit: 0                    # one attempt: a failure is a result, not something to retry
  ttlSecondsAfterFinished: 3600      # removed by Kubernetes an hour after it ends
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: e2e
          image: python:3.14-slim
          env:
            - { name: TAG, value: "$TAG" }
            - { name: GATEWAY_URL, value: "$API" }
            - { name: KEYCLOAK_URL, value: "$API" }
            - { name: TOKEN_ISSUER, value: "$API/realms/eai" }
            - { name: VALIDATOR_URL, value: "http://python-validator:8082" }
            - { name: USAGE_URL, value: "http://usage-service:8084" }
            - { name: NOTIFICATION_URL, value: "http://notification-service:8087" }
            - { name: CONNECT_URL, value: "http://eai-connect-connect-api:8083" }
            - { name: KAFKA_BOOTSTRAP, value: "eai-kafka-bootstrap:9092" }
            - { name: POSTGRES_HOST, value: "$DBHOST" }
            - { name: PIP_DISABLE_PIP_VERSION_CHECK, value: "1" }
            - { name: POSTGRES_PASSWORD, valueFrom: { secretKeyRef: { name: eai-secrets, key: POSTGRES_PASSWORD } } }
            - { name: API_SECURITY_TOKEN, valueFrom: { secretKeyRef: { name: eai-secrets, key: API_SECURITY_TOKEN } } }
            - { name: KEYCLOAK_CLIENT_SECRET, valueFrom: { secretKeyRef: { name: eai-secrets, key: KEYCLOAK_CLIENT_SECRET } } }
          command: ["sh", "-c"]
          args:
            - |
              set -e
              python -c "import io, tarfile, urllib.request, os; d = urllib.request.urlopen('https://codeload.github.com/nikmar0808/eai-aws-poc/tar.gz/' + os.environ['TAG'], timeout=60).read(); tarfile.open(fileobj=io.BytesIO(d)).extractall('/work', filter='data'); print('code: %d bytes' % len(d))"
              cd /work/*/
              pip install -q --root-user-action=ignore -r e2e/requirements.txt
              python -m pytest e2e -m "not resilience" -p no:cacheprovider
          resources:
            requests: { cpu: 100m, memory: 256Mi }
            limits: { memory: 1Gi }
YAML
for i in $(seq 1 120); do
  s=$(kubectl -n eai get job e2e -o jsonpath='{.status.succeeded}{"/"}{.status.failed}')
  [ "$s" = "1/" ] || [ "$s" = "/1" ] && break; sleep 10
done
kubectl -n eai logs job/e2e --tail=80
step "E2E END: succeeded/failed = $s (expected 1/)"
[ "$s" = "1/" ]
