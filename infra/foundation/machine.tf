# The machine's identity (Stage 2A): an IAM role that EC2 hands to the one k3s machine of the session layer, and the
# instance profile that attaches it. It lives here, in the foundation, not in the session layer, for two reasons:
#   1. An identity outlives the machines that use it. A session creates and destroys only the machine; its role stays,
#      as a service account stays when the server it runs on is rebuilt.
#   2. A brand-new role is not served to a machine at once. In the Stage 2 pre-check (round 2) a machine started 10
#      seconds after its role was created; its Systems Manager agent found no credentials, gave up for a long time, and
#      the machine could not be reached. A role made days before the machine cannot have that problem.
# Cost: none. IAM roles, policies and instance profiles are free.
#
#   EC2 machine (session layer) --instance profile--> role eai-aws-poc-machine --> SSM: register, shell, run command
#                                                                              --> ECR: pull images and the chart
#                                                                              --> Parameter Store: read the session's
#                                                                                  passwords (Stage 3: the database's;
#                                                                                  Stage 4: all seven)
#   pods on the machine (ECR credential helper, the External Secrets Operator) reach the same role through the machine's
#   metadata service (hop limit 2, set on the machine).

# Who may take the role: only the EC2 service, on behalf of a machine the role is attached to.
data "aws_iam_policy_document" "machine_trust" {
  statement {
    # EC2 assumes the role and serves its short-lived credentials to the machine.
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

# path: the only path the Terraform role may create roles in (infra/bootstrap/roles.tf).
# max_session_duration: one hour; EC2 renews the machine's credentials by itself, well before they expire.
resource "aws_iam_role" "machine" {
  name                 = "eai-aws-poc-machine"
  path                 = "/eai-aws-poc/"
  description          = "The k3s machine of the session layer: Systems Manager, ECR pull"
  assume_role_policy   = data.aws_iam_policy_document.machine_trust.json
  max_session_duration = 3600
  tags                 = merge(local.tags, { Name = "eai-aws-poc-machine" })
}

# AWS's own policy for machines managed by Systems Manager: the agent registers, opens Session Manager shells and
# port-forwards, and runs commands sent with Run Command (the deploy job, Stage 5). Managed by AWS, kept up to date by
# AWS; version v2 on 9 Dec 2026 (Stage 2 pre-check, round 0).
resource "aws_iam_role_policy_attachment" "machine_ssm_core" {
  role       = aws_iam_role.machine.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Pulling images and the Helm chart, from this POC's six ECR repositories only. Used by the kubelet's ECR credential
# helper (images) and by `helm pull` on the machine (the chart). Pushing is CI's job, not the machine's.
data "aws_iam_policy_document" "machine_ecr_pull" {
  # ECR's login call returns a registry-wide pass, so it cannot be limited to repositories. (Trivy accepts this: the
  # CI role in infra/bootstrap has the same statement.)
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  # Pull only. BatchGetImage: read an image's manifest (which layers it is made of); GetDownloadUrlForLayer: download
  # a layer; BatchCheckLayerAvailability: which layers exist. Resources: the six repositories of ecr.tf, by their exact
  # ARNs, not a wildcard.
  statement {
    sid       = "EcrPullOwnRepositories"
    actions   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
    resources = [for r in aws_ecr_repository.this : r.arn]
  }
}

resource "aws_iam_role_policy" "machine_ecr_pull" {
  name   = "eai-aws-poc-machine-ecr-pull"
  role   = aws_iam_role.machine.id
  policy = data.aws_iam_policy_document.machine_ecr_pull.json
}

# The session's passwords. The session layer makes them and stores them in Parameter Store as SecureStrings under
# /eai-aws-poc/session/ (Stage 3: the database's master password; Stage 4: all seven of the Secret eai-secrets). On the
# machine, the External Secrets Operator reads them with this role and copies them into eai-secrets (Stage 3's install
# script read the one password itself). Read only, and only under that path. Decryption needs no KMS grant here: a
# SecureString encrypted with AWS's own key aws/ssm is decrypted by Parameter Store on the caller's behalf (Stage 3
# pre-check, rounds 1 and 2). The operator needs nothing more: in the Stage 4 pre-check (round 1) CloudTrail recorded
# only GetParameter calls from this role, all allowed.
data "aws_caller_identity" "current" {}

data "aws_iam_policy_document" "machine_parameters" {
  statement {
    sid       = "ReadSessionParameters"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:aws:ssm:ap-south-1:${data.aws_caller_identity.current.account_id}:parameter/eai-aws-poc/session/*"]
  }
}

resource "aws_iam_role_policy" "machine_parameters" {
  name   = "eai-aws-poc-machine-parameters"
  role   = aws_iam_role.machine.id
  policy = data.aws_iam_policy_document.machine_parameters.json
}

# How a role is attached to a machine. The session layer names this profile when it starts the machine. Its path is
# the only one the Terraform role may create instance profiles in.
resource "aws_iam_instance_profile" "machine" {
  name = "eai-aws-poc-machine"
  path = "/eai-aws-poc/"
  role = aws_iam_role.machine.name
  tags = merge(local.tags, { Name = "eai-aws-poc-machine" })
}
