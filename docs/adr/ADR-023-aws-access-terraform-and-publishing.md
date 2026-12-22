# ADR-023: AWS is reached without stored keys; Terraform runs in HCP Terraform; CI publishes images and the chart to ECR

## Status
Accepted — 2026-12-09

## Context
This repository builds its AWS infrastructure with Terraform and needs its images and Helm chart in a registry that a
cloud machine can pull from. Three programs act on the AWS account: a person setting up the account, Terraform, and
GitHub Actions. The repository it was copied from had none of this; an older AWS repository did, with Terraform run from
a laptop as an administrator, wildcard trusts, and images built on every push.

The AWS account is on the Free plan, and HCP Terraform's free plan allows remote runs, a GitHub connection and dynamic
provider credentials, with one run at a time.

## Decision
1. **No AWS key is stored anywhere.** A person signs in with `aws login` (MFA). Terraform's runs and GitHub Actions
   present OIDC tokens and receive one-hour credentials of their own roles: `eai-aws-poc-terraform` (trusts only this
   organisation's HCP project `eai-aws-poc`) and `eai-aws-poc-ci` (trusts only this repository's `develop`, `main` and
   environment `production`, by GitHub's immutable repository subject).
2. **Terraform is split into layers.** `infra/bootstrap` holds what cannot create itself (the OIDC providers, the two
   roles, HCP Terraform's project, workspaces and variables); a person runs it from a laptop, and its state is kept in
   HCP Terraform. Every other layer runs on HCP Terraform's machines. `infra/foundation` (budget, network, ECR) follows
   `develop` through the HCP Terraform GitHub App: every pull request that touches it gets a plan, and a merge is
   applied only after a person confirms. Layers switched on and off by hand stay CLI-driven.
3. **CI checks infrastructure code and publishes artefacts.** `iac-check` runs `terraform fmt` and `validate` on each
   layer and Trivy's configuration scan, failing on HIGH and CRITICAL; an accepted finding is ignored inline beside its
   resource, with its reason and an expiry date. After a merge into `develop` that changed the application, `publish`
   pushes the five images, tagged with the commit SHA, and the chart, as an OCI artefact versioned
   `<chart version>-sha-<tag>`, to ECR, whose tags are immutable.
4. **CI runs on pull requests and on pushes to `develop` and `main`**, not on feature-branch pushes, and a path filter
   (`changes`) lets the heavy jobs skip when only `infra/`, Markdown or the AWS/HCP scripts changed.

## Alternatives considered
- **Access keys in GitHub secrets and on the laptop.** Simple, and the most common cause of leaked cloud credentials;
  a key does not expire, and a copy cannot be traced.
- **Terraform run from the laptop with state in HCP Terraform only** (the Azure repository's choice). No credentials in
  HCP, but every apply depends on one machine's sign-in, and nothing records which code was applied.
- **One Terraform configuration for everything.** Fewer folders, but the network and registry, which last the whole
  POC, would be planned with the machine and database, which exist only during a working session.
- **Publishing on every push, or building images only on the machine.** More registry storage and slower pushes, or
  images that CI never built and scanned.

## Consequences
- Terraform's role is broad (PowerUserAccess, IAM limited to the path `/eai-aws-poc/`); production narrows it per layer
  and adds a permissions boundary.
- The foundation can no longer be applied from the laptop: its changes arrive by pull request.
- Two checks are added to the required list (`changes`, `iac-check`); `scripts/set-required-checks.ps1` holds it.
- HCP Terraform's free plan runs one run at a time: a plan of a pull request and a manual run wait for each other.
- Images and the chart exist in ECR only for commits that changed the application; a deployment uses the newest one.
