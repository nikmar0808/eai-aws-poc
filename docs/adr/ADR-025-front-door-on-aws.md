# ADR-025: On AWS, the public reaches the backend only through API Gateway, which reaches the machine through a VPC Link and AWS Cloud Map; Keycloak publishes that address as its token issuer

## Status
Accepted - 2026-12-20

## Context
On AWS (POC 6) the backend runs on one k3s machine per working session. The machine has a public address only to reach
AWS and the internet outward; its security group had no inbound rule. The old `enterprise-integration-aws` repository
let API Gateway call the machine's public address on an open port.

The intended pattern (Overview B1, decision 4) was API Gateway -> VPC Link -> an internal Network Load Balancer ->
the machine. In the Stage 5 pre-check (round 1, 20 Dec 2026) AWS refused the load balancer: "This AWS account currently
does not support creating load balancers" (`OperationNotPermitted`). The VPC Link, a target group and Cloud Map were
allowed.

The gateway checks every token's issuer (`iss`) against one configured text. Keycloak writes into each token the name
it is told to publish (`KC_HOSTNAME`). On the laptop that name is `http://localhost:8180`.

## Decision
1. **One public address: an API Gateway HTTP API**, `$default` stage, AWS's certificate, throttling (50 a second,
   bursts of 100), a JSON access log without client addresses (7 days).
2. **Only three routes**: `GET /health`, `ANY /api/{proxy+}`, `ANY /realms/eai/{proxy+}`. Everything else (Keycloak's
   master realm and administration, the OpenAPI document, actuator paths) is answered 404 by API Gateway and never
   reaches the VPC.
3. **The private integration goes VPC Link -> AWS Cloud Map -> the machine's port 80**, without a load balancer. The
   VPC Link's network interfaces sit in the two private subnets; the machine's only inbound rule is port 80 from the VPC
   Link's security group. Cloud Map's HTTP namespace `eai-aws-poc`, service `traefik`, holds one entry per session: the
   machine's private address and port 80.
4. **Traefik (k3s's ingress controller) routes inside the machine** by the chart's Ingress rules (`ingress.enabled`,
   on in `values-aws.yaml` only): `/health` and `/api` to `java-gateway`, `/realms/eai` to Keycloak.
5. **The token issuer is the public address**: `KC_HOSTNAME` and the gateway's `SECURITY_JWT_ISSUER` are set from it at
   install. Keycloak's discovery document then names endpoints a client can actually call.
6. **What is permanent and what is per session**: the API, its stage, integration and routes, the VPC Link, the
   security group and rule, and Cloud Map's namespace and service are in the foundation (free while idle; a permanent
   address). The session layer adds only the machine's Cloud Map entry. Between sessions the address answers 503.

## Alternatives considered
- **API Gateway -> VPC Link -> internal NLB -> the machine.** The common pattern, with health checks and several
  targets. Refused by this account (above). It remains the first production alternative, as does an ALB.
- **API Gateway -> the machine's public address.** Simple; but the port is then open to the whole internet, as in the
  old repository. Rejected.
- **Keep the issuer a fixed name (`http://localhost:8180`).** Works (round 1, option A: 200/403/401), since the realm's
  clients use only the client-credentials grant. Rejected: the discovery document would advertise addresses nobody
  outside can reach, and any browser flow would break.
- **CloudFront with a VPC origin to the instance.** Adds caching and DDoS protection; more pieces than a POC needs.

## Consequences
- The machine accepts nothing from the internet; each hop accepts only the one before it.
- Cloud Map has no health checks here: if the machine stops answering, API Gateway returns 503 until it does.
- Requests that match no route are not in the access log, only in API Gateway's metrics.
- The kind cluster and CI are unchanged (`ingress.enabled` false; issuer default kept).
- The token issuer differs per environment; the e2e suite reads it from `TOKEN_ISSUER`.

## Production alternatives
A custom domain with an ACM certificate; AWS WAF on API Gateway, or an ALB with WAF; CloudFront in front; TLS on every
hop inside the VPC; on EKS, the AWS Load Balancer Controller making ALBs and NLBs from Ingress and Service objects, or
the Kubernetes Gateway API (Traefik 3.7 supports it).
