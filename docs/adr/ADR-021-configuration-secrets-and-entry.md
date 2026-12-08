# ADR-021: On Kubernetes, settings come from one ConfigMap, passwords from one Secret made from .env outside the chart, and the laptop reaches the services by port-forward

- Status: Accepted
- Date: 7 December 2026

## Context

Under Compose, every service reads its settings and passwords as environment variables, from the Compose files and
from `.env`, which Git ignores. On Kubernetes the same values must reach the pods without being written into the
images, the chart or Git, and the services must be reachable from the laptop for the existing scripts and the
end-to-end tests, at the addresses they already use.

A Kubernetes Secret is only base64-encoded, not encrypted, so where its values come from and who can read it matter
more than its format. Tokens fetched on the laptop name `http://localhost:8180/realms/eai` as their issuer, while the
gateway reaches Keycloak inside the cluster by its Service name.

## Decision

1. **Ordinary settings live in one ConfigMap, `eai-config`,** rendered from the chart's values. Because the Services
   carry the Compose service names, the connection settings keep the values they have under Compose. Whole files (the
   Keycloak realm, the SQL the hook Jobs run) are ConfigMaps of their own.
2. **Passwords live in one Secret, `eai-secrets`,** made by `scripts/k8s-helm.ps1` from the same `.env` file Compose
   reads, before Helm runs. The Secret is not part of the chart, so no password is in Git, in a values file or in
   Helm's stored record of a release. The pods read its keys as environment variables; Kafka Connect reads the
   connectors' password through Strimzi's `strimzienv` provider. In CI, the job makes random values that exist only
   on the runner and are masked in the log.
3. **A changed setting or password reaches the pods at the next deploy**: the checksums in the pod templates
   ([ADR-019](ADR-019-kubernetes-packaging-and-portability.md)) change, so exactly the pods that read them are
   replaced.
4. **The token issuer stays a name.** Keycloak writes `http://localhost:8180/realms/eai` into tokens (`KC_HOSTNAME`);
   the gateway demands that issuer and fetches the signing keys from `http://keycloak:8080` inside the cluster, as it
   does inside Compose ([ADR-005](ADR-005-gateway-oauth2-resource-server.md)).
5. **Inside the cluster, every service is a ClusterIP Service**, reachable only from other pods.
6. **The laptop reaches the cluster by `kubectl port-forward`**, on `127.0.0.1` and the same ports as Compose
   (`scripts/k8s-forward.ps1`: the two REST services, Keycloak, PostgreSQL, Kafka, Kafka Connect, the registry, both
   consumers, Prometheus and Grafana). There is no ingress controller or Gateway API route on the local cluster.
7. **Grafana's administrator password is random,** made by its chart and kept in its own Secret; the stack's
   well-known default is never used.

## Alternatives considered

- **Passwords in a values file, or in `--set` arguments.** They would end up in Git or in Helm's release record,
  which anyone allowed to read Secrets in the namespace can decode.
- **External Secrets Operator** (values copied from AWS Secrets Manager, Parameter Store, Azure Key Vault or Vault),
  **Sealed Secrets** (encrypted values that are safe in Git) or **SOPS**. The production choices; each needs a vault
  or a controller the laptop does not have. The cloud deployment is where one of them comes in.
- **ingress-nginx.** Retired in March 2026, with no further security fixes.
- **Gateway API with an implementation such as Envoy Gateway.** The current way into a cluster; left out of the
  local cluster to save memory and keep the scope to the application. One HTTPRoute in front of the gateway would be
  the first step on a cloud cluster.
- **NodePort or LoadBalancer Services.** NodePort needs kind's port mappings fixed when the cluster is created; a
  LoadBalancer needs a cloud provider (or a local stand-in) and costs money by the hour on AWS.

## Consequences

- Anyone allowed to read Secrets in the namespace can read every password. On this single-user cluster that is the
  administrator; on a shared cluster, access rules (RBAC) and encryption of etcd on disk are what protect them.
- A port-forward goes to one pod and stays with it. When that pod is replaced the forward breaks, and
  `scripts/k8s-forward.ps1` must be run again. It also ignores readiness, so it can reach a pod its Service would
  not send traffic to.
- The services are reachable only from the laptop that runs the cluster. Nothing on it is exposed to a network.
- Production alternatives: External Secrets Operator with the cloud's secret store, access rules per team, and etcd
  encryption; a Gateway API implementation or the cloud's load-balancer controller in front of the gateway, with TLS
  certificates from cert-manager and a DNS name; workload identity instead of passwords where the platform offers it.
