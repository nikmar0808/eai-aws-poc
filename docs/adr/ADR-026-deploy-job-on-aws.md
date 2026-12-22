# ADR-026: On AWS, a build is deployed by a CI job after a person approves it, through one Systems Manager document that upgrades, judges health and rolls back by itself

## Status
Accepted - 2026-12-20

## Context
CI builds and publishes each merged build once (images and chart in ECR, tagged with the develop commit; ADR-023).
Until Stage 5 the learner installed a build on the session's machine from the laptop (`scripts\aws-stack.ps1`). The
machine accepts no inbound connection except the front door's (ADR-025); its Kubernetes API is not reachable from
outside. The CI role already trusts one GitHub environment subject, `environment:production`.

## Decision
1. **A separate workflow, `deploy.yml`**, runs after every promotion into `main` and by hand. Its first job finds the
   build (the newest published build that is part of `main`, or one asked for) and the running machine; with no machine
   it ends green with a notice.
2. **The deploy job uses the GitHub environment `production`**: one required reviewer, branch `main` only
   (`scripts\set-environment.ps1`). Its OIDC token names the environment, which is what the CI role trusts for deploying.
3. **The machine is reached by Systems Manager Run Command**, with the account's own document `eai-aws-poc-deploy`
   (`infra/foundation/deploy.tf`): parameter `Tag` (12 hexadecimal characters, checked by Systems Manager). The CI role
   may send only this document and only to the instance tagged `eai-aws-poc-machine`; it cannot run any other command.
4. **On the machine (`deploy/aws/deploy.sh`)**: `helm upgrade --wait --timeout 5m` from the chart in ECR, with the
   chart's own `values-aws.yaml` and the session's settings kept (database and public address); health judged for up to
   5 minutes with the same check as the install; on failure `helm rollback` to the revision that ran before, judged
   again. Exit code 0, 3 (rolled back, healthy) or 4 (rollback unhealthy).
5. **A smoke test from outside** after the deploy, with no secret: health 200, ingest without a token 401, a closed
   path 404, and the issuer equal to the public address.

## Alternatives considered
- **`AWS-RunShellScript` with the script in the workflow.** Fewer pieces, but the CI role could then run any command as
  root on the machine. Rejected.
- **`helm upgrade` from the runner against the Kubernetes API** (exposed, or through a tunnel). Needs an open port or a
  long-lived credential. Rejected.
- **Argo CD on the machine (GitOps)**: the cluster pulls its desired state from Git. The production pattern; memory on
  one 8 GiB machine and the POC's days decide against it now (the Overview's optional stage).
- **`--rollback-on-failure` alone.** Helm's own rollback judges only Kubernetes readiness, not Kafka, the connectors or
  the hook Jobs; the explicit health check covers all of them.

## Consequences
- What runs is what CI tested and `main` contains, by its commit tag; a rollback is a revision of the same release.
- The deploy needs a running session; outside one it does nothing.
- The CI role gained four read actions with `*` resources (they accept no narrower one) and two narrow send rights.

## Production alternatives
GitOps (Argo CD, Flux) with automated sync and drift detection; blue/green or canary releases (Argo Rollouts, weighted
targets) with automatic analysis of error rates; images signed (cosign) and verified at admission; promotion of the
same artifacts through separate environment accounts.
