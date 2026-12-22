# The deploy, run ON THE MACHINE as root by the Systems Manager document eai-aws-poc-deploy (infra/foundation/deploy.tf),
# which puts two lines before this file: TAG=<12 characters> (the build: chart 0.1.0-sha-<TAG>) and IMAGE_TAG=<12
# characters or empty> (the images; empty means TAG; another value exists only for the failed-release drill).
# CI's deploy job (.github/workflows/deploy.yml) and scripts\aws-stack.ps1 -Step Deploy both send that document; the
# CI role may send ONLY that document, ONLY to the machine (infra/bootstrap/roles.tf).
# What it does: upgrades the release eai to the build, keeping the session's own settings (database address, public
# address); judges health for up to 5 minutes; on failure rolls back to the revision that ran before and judges again.
# Exit codes: 0 deployed and healthy; 3 deploy failed, rolled back, healthy; 4 deploy failed and the rollback is not
# healthy either; 2 could not start (no release, no chart, no sign-in).
# NOTE: this file must not contain two opening braces in a row: Systems Manager reads them as a parameter.
set -uo pipefail
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml           # k3s's kubeconfig (root only)
export PATH=$PATH:/usr/local/bin                      # k3s's kubectl and Helm
export HOME=/root                                     # Run Command starts with no HOME; Helm keeps its registry login there
REG=591019227587.dkr.ecr.ap-south-1.amazonaws.com     # the account's ECR registry
[ -n "$IMAGE_TAG" ] || IMAGE_TAG=$TAG
CHART_VERSION=0.1.0-sha-$TAG                          # as CI publishes it (Stage 1B)
WORK=/root/deploy                                     # the pulled chart and the release's previous values
exec > >(tee -a /var/log/eai-deploy.log) 2>&1         # everything also to the machine's log
T0=$(date +%s)
step() { echo "## $(( $(date +%s) - T0 ))s  $*"; }

# The health check of deploy/aws/common.sh (scripts/k8s-drill.ps1 -Check in bash), copied: common.sh cannot be part of a
# Systems Manager document (see the NOTE above). Returns 0 when everything in namespace eai is healthy.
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

# Health, asked every 10 seconds for up to 5 minutes; the last answer is printed in full.
judge() {
  local i
  for i in $(seq 1 30); do health > /tmp/eai-health.txt 2>&1 && { cat /tmp/eai-health.txt; return 0; }; sleep 10; done
  cat /tmp/eai-health.txt; return 1
}

step "DEPLOY START: chart $CHART_VERSION, images $IMAGE_TAG"
mkdir -p $WORK
# The revision running now, and the settings this session gave it at install (database and public address).
PREV=$(helm -n eai history eai --max 1 -o json 2>/dev/null | python3 -c 'import json,sys; h=json.load(sys.stdin); print(h[-1]["revision"], h[-1]["status"], h[-1]["chart"])') \
  || { step "FAILED: no release eai on this machine (install the stack first)"; exit 2; }
echo "running now: revision, status, chart = $PREV"; PREV=${PREV%% *}
helm -n eai get values eai -o json > $WORK/prev-values.json || { step "FAILED: cannot read the release's values"; exit 2; }
val() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); [v := v.get(k, {}) for k in sys.argv[2].split(".")]; print(v if isinstance(v, str) else "")' $WORK/prev-values.json "$1"; }
DBHOST=$(val postgres.host); API=$(val config.kcHostname)
echo "kept from the running release: postgres.host=$DBHOST, config.kcHostname=$API"
[ -n "$DBHOST" ] && [ -n "$API" ] || { step "FAILED: the running release lacks postgres.host or config.kcHostname"; exit 2; }

step "ECR sign-in with the machine's role; the chart's values-aws.yaml from the build itself"
aws ecr get-login-password --region ap-south-1 | helm registry login --username AWS --password-stdin $REG >/dev/null \
  || { step "FAILED registry login"; exit 2; }
rm -rf $WORK/chart && helm pull oci://$REG/eai-aws-poc/charts/eai --version $CHART_VERSION --untar --untardir $WORK/chart \
  || { step "FAILED: no chart $CHART_VERSION in ECR"; exit 2; }
md5sum $WORK/chart/eai/values-aws.yaml

step "helm upgrade eai (wait up to 5 minutes for each operation)"
helm upgrade eai oci://$REG/eai-aws-poc/charts/eai --version $CHART_VERSION -n eai -f $WORK/chart/eai/values-aws.yaml \
  --set-string image.tag=$IMAGE_TAG --set-string postgres.host=$DBHOST \
  --set-string config.kcHostname=$API --set-string config.jwtIssuer=$API/realms/eai \
  --wait --timeout 5m
UP=$?
step "helm returned $UP"
if [ $UP = 0 ] && judge; then
  step "DEPLOY OK: chart $CHART_VERSION, images $IMAGE_TAG"; helm -n eai history eai --max 3; exit 0
fi

step "DEPLOY FAILED: rolling back to revision $PREV"
kubectl -n eai get pods --no-headers | awk '$3!="Running" && $3!="Completed"' | head -15
helm rollback eai $PREV -n eai --wait --timeout 10m
step "rollback returned $?"
if judge; then step "ROLLED BACK to revision $PREV, healthy"; helm -n eai history eai --max 3; exit 3; fi
step "ROLLBACK NOT HEALTHY"; helm -n eai history eai --max 3; exit 4
