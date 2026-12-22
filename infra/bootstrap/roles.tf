# The two roles programs assume. A role has no password and no key: a program presents a token from a trusted OIDC
# provider, AWS checks the token against the role's TRUST policy (who may assume it), and hands back credentials that
# expire within the hour. What the credentials may do is the role's PERMISSIONS policy.

locals {
  account_id = data.aws_caller_identity.current.account_id
  # The OIDC subject prefix of every token eai-aws-poc's workflows receive (GitHub's immutable format).
  github_sub = "repo:${var.github_repository}"
  # Every repository this POC creates in ECR is named eai-aws-poc/<something> (infra/foundation/ecr.tf).
  ecr_repositories = "arn:aws:ecr:ap-south-1:${local.account_id}:repository/eai-aws-poc/*"
  tags             = { Project = "eai-aws-poc", ManagedBy = "terraform", Layer = "bootstrap" }
}

# ---------------------------------------------------------------------------------------------------------------
# 1. The CI role: assumed by eai-aws-poc's GitHub Actions workflows.
# ---------------------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"] # the call that trades an OIDC token for AWS credentials

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    # The token must have been issued for AWS ...
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # ... and for exactly these places in exactly this repository. StringEquals, not StringLike: no wildcards.
    # A pull request's workflow, a feature branch, a fork or any other repository gets no credentials at all.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values = [
        "${local.github_sub}:ref:refs/heads/develop", # runs after a merge into develop: publish images and chart
        "${local.github_sub}:ref:refs/heads/main",    # runs on main (promotions, the nightly scan if it needs AWS)
        "${local.github_sub}:environment:production", # the approval-gated deploy job (Stage 5); see note below
      ]
    }
  }
}
# Note: a job that names `environment: production` receives a token whose subject names the environment instead of the
# branch, whatever branch it runs on. The environment's own protection rules (who may approve, which branches may
# deploy) are therefore what guards that line; they are set up in Stage 5.

resource "aws_iam_role" "ci" {
  name                 = "eai-aws-poc-ci"
  description          = "Assumed by GitHub Actions in nikmar0808/eai-aws-poc (OIDC, no stored keys)"
  assume_role_policy   = data.aws_iam_policy_document.ci_trust.json
  max_session_duration = 3600 # one hour: longer than any job that uses it
  tags                 = local.tags
}

# What CI may do: publish images and the Helm chart to this POC's ECR repositories (Stage 1B), and deploy a build to the
# session's machine (Stage 5: the deploy job of .github/workflows/deploy.yml).
# Accepted Trivy finding AVD-AWS-0057 (wildcard resource): ecr:GetAuthorizationToken, ec2:DescribeInstances and
# Systems Manager's command-status reads accept no narrower resource; every action that changes something is limited.
#trivy:ignore:AVD-AWS-0057:exp:2027-03-31
data "aws_iam_policy_document" "ci_permissions" {
  # Signing in to ECR. This action cannot be limited to a repository: it returns a registry-wide login token.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Pushing and reading images and charts, only in repositories named eai-aws-poc/*.
  statement {
    sid = "EcrPushPull"
    actions = [
      "ecr:BatchCheckLayerAvailability", # does the registry already have this layer?
      "ecr:InitiateLayerUpload",         # the three upload steps of a layer
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",               # write the manifest: the tag now points at the image
      "ecr:BatchGetImage",          # read a manifest (also used to check "is this tag already there?")
      "ecr:GetDownloadUrlForLayer", # pull layers
      "ecr:DescribeImages",         # list tags, used by the publish job's "already published?" check
      "ecr:DescribeRepositories",
    ]
    resources = [local.ecr_repositories]
  }

  # Stage 5, the deploy. Sending a command needs permission on BOTH the document and the target. The document: only
  # eai-aws-poc-deploy (infra/foundation/deploy.tf), so CI cannot run any other command on the machine (AWS's general
  # AWS-RunShellScript is not allowed).
  statement {
    sid       = "DeployDocumentOnly"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:aws:ssm:ap-south-1:${local.account_id}:document/eai-aws-poc-deploy"]
  }

  # The target: only an instance tagged Name=eai-aws-poc-machine (the session layer's machine). A separate statement,
  # because the tag condition would fail on the document, which has no such tag.
  statement {
    sid       = "DeployToTheMachineOnly"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:aws:ec2:ap-south-1:${local.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Name"
      values   = ["eai-aws-poc-machine"]
    }
  }

  # Reading: which machine is running (by tag), how the command went, and the public address for the smoke test.
  statement {
    sid       = "DeployReads"
    actions   = ["ec2:DescribeInstances", "ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
    resources = ["*"]
  }

  statement {
    sid       = "ApiAddress"
    actions   = ["apigateway:GET"]
    resources = ["arn:aws:apigateway:ap-south-1::/apis", "arn:aws:apigateway:ap-south-1::/apis/*"]
  }
}

resource "aws_iam_role_policy" "ci" {
  name   = "eai-aws-poc-ci-permissions"
  role   = aws_iam_role.ci.id
  policy = data.aws_iam_policy_document.ci_permissions.json
}

# ---------------------------------------------------------------------------------------------------------------
# 2. The Terraform role: assumed by HCP Terraform's remote runs in the project eai-aws-poc (foundation, session, eks).
# ---------------------------------------------------------------------------------------------------------------

data "aws_iam_policy_document" "terraform_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.tfc.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "app.terraform.io:aud"
      values   = ["aws.workload.identity"]
    }

    # Any workspace in THIS project, in both run phases (plan and apply). The project's name is in the token, so a
    # workspace in another project of the same organisation (the Azure ones, the old eai-aws-prod) gets nothing.
    condition {
      test     = "StringLike"
      variable = "app.terraform.io:sub"
      values   = ["organization:MyOtg:project:${var.hcp_project}:workspace:*:run_phase:*"]
    }
  }
}

resource "aws_iam_role" "terraform" {
  name                 = "eai-aws-poc-terraform"
  description          = "Assumed by HCP Terraform runs in project eai-aws-poc (dynamic credentials)"
  assume_role_policy   = data.aws_iam_policy_document.terraform_trust.json
  max_session_duration = 3600
  tags                 = local.tags
}

# Permissions, part 1: everything except IAM, AWS Organizations and account settings. This is AWS's managed policy
# PowerUserAccess. It is narrower than administrator, but still broad: see the stage document's "what production
# would do" for the tighter alternatives.
resource "aws_iam_role_policy_attachment" "terraform_power_user" {
  role       = aws_iam_role.terraform.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

# Permissions, part 2: IAM, but only for roles, instance profiles and policies under the path /eai-aws-poc/.
# Later layers need roles of their own (the machine's role, EKS's roles). Confined to one path, the Terraform role
# can create those, but cannot touch any other role: not its own, not the CI role, not the OIDC providers, not the
# learner's other projects, and it cannot create users or keys.
data "aws_iam_policy_document" "terraform_iam" {
  statement {
    sid = "RolesUnderOwnPath"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
      "iam:TagRole", "iam:UntagRole", "iam:ListRoleTags",
      "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:GetRolePolicy", "iam:ListRolePolicies",
      "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole",
      "iam:PassRole", # hand a role to a service (a machine, EKS): only roles under the path
    ]
    resources = ["arn:aws:iam::${local.account_id}:role/eai-aws-poc/*"]
  }

  statement {
    sid = "InstanceProfilesUnderOwnPath"
    actions = [
      "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:GetInstanceProfile",
      "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
      "iam:TagInstanceProfile", "iam:UntagInstanceProfile",
    ]
    resources = ["arn:aws:iam::${local.account_id}:instance-profile/eai-aws-poc/*"]
  }

  statement {
    sid = "PoliciesUnderOwnPath"
    actions = [
      "iam:CreatePolicy", "iam:DeletePolicy", "iam:GetPolicy", "iam:GetPolicyVersion",
      "iam:ListPolicyVersions", "iam:CreatePolicyVersion", "iam:DeletePolicyVersion",
      "iam:TagPolicy", "iam:UntagPolicy",
    ]
    resources = ["arn:aws:iam::${local.account_id}:policy/eai-aws-poc/*"]
  }

  # Services such as load balancing and RDS create a "service-linked role" the first time they are used in an
  # account. Only AWS's own path aws-service-role/ is allowed.
  statement {
    sid       = "ServiceLinkedRoles"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:aws:iam::${local.account_id}:role/aws-service-role/*"]
  }
}

resource "aws_iam_role_policy" "terraform_iam" {
  name   = "eai-aws-poc-terraform-iam"
  role   = aws_iam_role.terraform.id
  policy = data.aws_iam_policy_document.terraform_iam.json
}
