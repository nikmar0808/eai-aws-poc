# Origin of this repository

`eai-aws-poc` was created in December 2026 as a fresh-history copy of
[`eai-backend-poc`](https://github.com/nikmar0808/eai-backend-poc), taken with `git archive` from its `main` branch at
commit `d7ef76c0b93c467719ef13e1e09ea318f09f39b4` (the promotion of 8 December 2026, one maintenance promotion after
the tag `poc5-kubernetes`). No commit of the original repository is reachable from this one (ADR-001, ADR-022).

`eai-backend-poc` itself was created from [`eai-azure-poc`](https://github.com/nikmar0808/eai-azure-poc) at tag
`v1.0.0` in the same way; its own `docs/ORIGIN.md` records that step.

## Carried across

Everything in `eai-backend-poc` at that commit: the four services, the three Compose files, the Helm chart, the kind
configuration, the Kafka Connect image, the monitoring set, the scripts, the CI workflows, Dependabot's rules, the
documents and the decision records ADR-001 to ADR-006, ADR-010 to ADR-012 and ADR-015 to ADR-021.

## Changed in the first pull request

| Path | Change |
|---|---|
| `README.md` | A status banner for the AWS work; this repository added to the table of related repositories |
| `docs/ORIGIN.md` | This file, replacing the copied one |
| `docs/adr/ADR-022-poc6-separate-repository.md`, `docs/adr/README.md` | Why this repository exists |
| `scripts/set-required-checks.ps1` | Its default repository is this one |
| `scripts/aws-billable-check.ps1` | New: lists everything in the AWS account that can cost money, in every enabled Region |
| `deploy/helm/eai/values.yaml`, `deploy/monitoring/eai-alerts.test.yaml` | Alerts link to this repository's runbook |

## Kept on purpose

- The event schemas' `$id` values and the API documents' contact entries still name `eai-backend-poc`. They identify
  where the contracts were first published; changing them would be a contract change with no benefit.
- `ARCHITECTURE.md`, `RETROSPECTIVE.md` and the runbook describe the backend as copied. They are brought up to date as
  the AWS work lands, and in full when it closes.

## Not copied by `git archive`

Repository settings live on GitHub, not in Git, so they were set again: the rulesets of `develop` and `main` with their
required checks, the merge methods, the labels (including `breaking-change-approved`), the Actions permissions, the
security alerts, and the repository secret `GITLEAKS_PROJECT_REGEX`.
