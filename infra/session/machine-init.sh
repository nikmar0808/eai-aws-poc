#!/bin/bash
# The machine's start-up script (EC2 "user data"): cloud-init runs it once, as root, at the first start. It installs
# what the machine needs to run the chart, and nothing of the application itself (scripts\aws-stack.ps1 does that).
# Proven in the Stage 2 pre-check (rounds 1 and 2): about 20 seconds from start to a Ready node.
# Everything it prints goes to /var/log/eai-init.log; its last act is to write the time to /var/lib/eai-init-done,
# which scripts\aws-stack.ps1 -Step Ready waits for.
set -euxo pipefail
exec > >(tee -a /var/log/eai-init.log) 2>&1
echo "EAI-INIT START $(date -u +%FT%TZ)"

K3S_VERSION="v1.36.7+k3s1"          # the same Kubernetes minor version as the kind cluster CI tests on (1.36)
ECR_CP_VERSION="v1.36.2"            # cloud-provider-aws release for Kubernetes 1.36 (its binary is downloadable)
HELM_VERSION="v4.3.0"               # the laptop's Helm and CI's

# 1. The ECR credential provider: a program the kubelet runs to get a 12-hour ECR pass with the machine's role.
mkdir -p /var/lib/rancher/credentialprovider/bin
curl -fsSL -o /var/lib/rancher/credentialprovider/bin/ecr-credential-provider \
  "https://artifacts.k8s.io/binaries/cloud-provider-aws/${ECR_CP_VERSION}/linux/amd64/ecr-credential-provider-linux-amd64"
chmod 0755 /var/lib/rancher/credentialprovider/bin/ecr-credential-provider
cat > /var/lib/rancher/credentialprovider/config.yaml <<'CFG'
apiVersion: kubelet.config.k8s.io/v1
kind: CredentialProviderConfig
providers:
  - name: ecr-credential-provider            # must equal the program's file name in the bin folder
    matchImages:
      - "*.dkr.ecr.*.amazonaws.com"          # any private ECR registry
    defaultCacheDuration: "12h"              # ECR passes last 12 hours
    apiVersion: credentialprovider.kubelet.k8s.io/v1
CFG

# 2. k3s's own settings file, read at start. The two lines name the folder and file above. They are also k3s's
#    defaults (the pre-check read them from `k3s server --help`), so they document rather than change anything.
mkdir -p /etc/rancher/k3s
cat > /etc/rancher/k3s/config.yaml <<'CFG'
image-credential-provider-bin-dir: /var/lib/rancher/credentialprovider/bin
image-credential-provider-config: /var/lib/rancher/credentialprovider/config.yaml
CFG

# 3. k3s, pinned. Amazon Linux 2023 runs SELinux in permissive mode and has no k3s-selinux package, so the install
#    script is told not to look for one.
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="${K3S_VERSION}" INSTALL_K3S_SKIP_SELINUX_RPM=true sh -

# 4. Helm (for the chart, round 2 and the deploy job).
curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" | tar -xz -C /tmp linux-amd64/helm
install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm

# 5. Wait until the node is Ready.
/usr/local/bin/k3s kubectl wait --for=condition=Ready node --all --timeout=300s

# 6. Restart the Systems Manager agent: a safety net. In the pre-check (round 2) the agent started seconds after boot,
#    found no credentials yet, and backed off for a long time ("unable to acquire credentials"). Stage 2A removed the
#    cause (the role now exists long before any machine); a restart here costs a second and rules it out entirely.
systemctl restart amazon-ssm-agent

echo "EAI-INIT END $(date -u +%FT%TZ)"
date -u +%FT%TZ > /var/lib/eai-init-done
