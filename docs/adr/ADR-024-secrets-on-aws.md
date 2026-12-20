# ADR-024: On AWS, the passwords live in Parameter Store, made by Terraform without entering its state, and reach the cluster through the External Secrets Operator with the machine's role

## Status
Accepted - 2026-12-19

## Context
[ADR-021](ADR-021-configuration-secrets-and-entry.md) keeps every password of the backend in one Kubernetes Secret,
`eai-secrets`, made outside the chart: from `.env` on the laptop's kind cluster, from random values in CI. It names the
External Secrets Operator with a cloud secret store as the production choice once the backend runs in a cloud.

On AWS (POC 6) the backend runs on one k3s machine per working session, with its PostgreSQL on RDS. Until Stage 4 the
RDS master password was made by Terraform and kept in Parameter Store, and the six other passwords were random values
made on the machine at install time. That left three gaps: six passwords existed nowhere but in the cluster; the master
password was stored in Terraform's state; and the install script, not the platform, decided where passwords came from.

The account is on AWS's Free plan. Parameter Store's standard parameters and standard throughput are free; Secrets
Manager costs USD 0.40 per secret a month (Mumbai, 19 Dec 2026).

## Decision
1. **All seven passwords live in Parameter Store**, as SecureStrings encrypted with AWS's own key `aws/ssm`, under
   `/eai-aws-poc/session/`. They are created and removed with the session layer (`infra/session`).
2. **Terraform makes them without storing them.** Each is an ephemeral `random_password` (it exists only while a run
   lasts) passed through the write-only arguments `aws_ssm_parameter.value_wo` and `aws_db_instance.password_wo`. The
   plan and the state hold no password. A password changes only when its `*_wo_version` is raised.
3. **The External Secrets Operator makes `eai-secrets`** from the seven parameters: one `ClusterSecretStore` for
   Parameter Store and one `ExternalSecret` that owns the Secret, refreshed every hour. Both are applied by
   `deploy/aws/stack-install.sh` before the chart, so the chart, the kind cluster and CI are unchanged.
4. **The operator uses the machine's role**, through the instance metadata service (IMDSv2, hop limit 2). No credential
   is stored in the cluster, and the role keeps its single read permission, `ssm:GetParameter` on
   `/eai-aws-poc/session/*`.
5. **A changed password reaches the services through `helm upgrade`.** The operator updates the Secret; the upgrade's
   hook Jobs set the new database passwords, and the Secret's checksum rolls the pods that read it.

## Alternatives considered
- **Secrets Manager instead of Parameter Store.** Built-in rotation, and RDS can keep its own master password there
  (`manage_master_user_password`), so no tool ever sees it. The production choice for passwords that must rotate on a
  schedule; it costs money per secret, and a session that lives an hour has nothing to rotate.
- **A role per pod (IRSA or EKS Pod Identity) instead of the machine's role.** Only the operator's service account could
  read the passwords; today any pod on the machine can reach the role. Needs EKS, or a self-hosted OIDC issuer for k3s.
- **The store and the ExternalSecret as chart templates.** One place for every object, but the chart would depend on
  the operator's CRDs everywhere, including kind and CI, and the objects would have to be Helm hooks to exist before
  the database Jobs.
- **Passwords in Terraform's state** (Stage 3's way). Simple and still encrypted by HCP Terraform, but anyone who can
  read the state can read them.
- **Sealed Secrets or SOPS** (encrypted values in Git). Suit a long-lived cluster; here every session is new and the
  values are new each time.

## Consequences
- The session's passwords exist in two places only: Parameter Store and the Secret on the machine. Neither Git, nor
  Helm's release record, nor Terraform's plan or state holds them.
- Installing the stack takes about 40 seconds more (the operator), and the operator's three pods use about 110 MiB.
- Every pod on the machine can use the machine's role, so any pod could read the passwords; acceptable on a
  single-user machine, not on a shared cluster (see the alternatives).
- A change made directly in Parameter Store reaches the Secret within an hour, or at once with the `force-sync`
  annotation, but the services see it only after the next `helm upgrade`.
