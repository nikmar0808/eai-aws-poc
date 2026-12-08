# ADR-022: POC 6 (the backend on AWS) is carried out in a separate repository, created from eai-backend-poc

## Status
Accepted — 2026-12-08

## Context
`eai-backend-poc` is finished: its last stage ended with the tag `poc5-kubernetes`, and it proves the backend with
Docker Compose and on a local kind cluster, at no cloud cost. The next step deploys the same backend on AWS: Terraform
for the account's infrastructure, images and the chart in Amazon ECR, a cloud machine with k3s, Amazon RDS, Parameter
Store, API Gateway, a deploy job that needs AWS roles, and a proof on Amazon EKS. The AWS account is on the Free plan,
which ends on 6 February 2027.

An older repository, `enterprise-integration-aws`, already deploys an early version of the application to AWS. Its
application code predates every change made in `eai-backend-poc` (tests, contracts, security, data layer, events,
Kubernetes), and several of its pipeline and infrastructure choices are the ones this work sets out to correct.

## Decision
POC 6 is carried out in `eai-aws-poc`, created from `eai-backend-poc`'s `main` at commit `d7ef76c` with a fresh history
(the technique of ADR-001, as ADR-010 did for `eai-backend-poc`). Everything is carried across; the AWS work is added on
top. Repository settings, which Git does not carry, are copied from `eai-backend-poc` by a script.

`eai-backend-poc` stays as it is: the Compose and kind proof of concept. `enterprise-integration-aws` is used only as a
reference for its working AWS patterns (the OIDC trusts, ECR's rules, the deploy through Systems Manager, the RDS set-up),
which are rewritten here; it is archived, with a pointer to this repository, when POC 6 closes.

## Alternatives considered
- **Continue in `eai-backend-poc`.** One repository fewer, but its pipeline would gain jobs and roles that need a
  temporary cloud account, and its finished state, linked from the résumé, would change under it.
- **Rework `enterprise-integration-aws` in place.** It keeps one link, but its history would mix two generations of the
  application, and today's code would have to be pasted over its own.

## Consequences
- `eai-backend-poc` remains a stable, finished artefact, and keeps running its own CI and nightly scan.
- This repository starts with the same sixteen required checks, so the chart and the services stay proved on every
  pull request at no AWS cost; AWS-specific checks are added beside them.
- The two repositories share no history. `docs/ORIGIN.md` is the link between them.
- Dependabot opens update pull requests in both repositories; this one is where they are triaged while POC 6 runs.
