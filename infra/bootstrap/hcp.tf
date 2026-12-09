# HCP Terraform, as code: one project, its three run workspaces, and the variables that make their runs assume the
# Terraform role (roles.tf) instead of needing stored AWS keys ("dynamic provider credentials").

resource "tfe_project" "poc" {
  name = var.hcp_project # its name is part of every run's OIDC token, which the Terraform role's trust checks
}

# The three layers that run in HCP Terraform. Each is one folder of the repository and one workspace.
locals {
  workspaces = {
    foundation = "Kept for the whole POC; costs almost nothing: network, ECR, budget"
    session    = "Exists only while the learner works: the machine, the database, the front door"
    eks        = "The EKS proof: created and destroyed the same day"
  }
}

resource "tfe_workspace" "layer" {
  for_each = local.workspaces

  name              = "eai-aws-${each.key}"
  description       = each.value
  project_id        = tfe_project.poc.id
  working_directory = "infra/${each.key}" # the layer's folder; a run from the laptop uploads the repository root
  terraform_version = var.terraform_version
  auto_apply        = false # every apply waits for a person to confirm the plan
  queue_all_runs    = false # creating the workspace starts no run
}

# Where runs execute: "remote" = on HCP Terraform's machines (the organisation's default, written down here so
# that a change of the default cannot move these workspaces).
resource "tfe_workspace_settings" "layer" {
  for_each       = tfe_workspace.layer
  workspace_id   = each.value.id
  execution_mode = "remote"
}

# Dynamic credentials: two environment variables, set once for the whole project. With them, each run asks HCP
# Terraform for an OIDC token, presents it to AWS, and receives one-hour credentials of the Terraform role.
resource "tfe_variable_set" "aws" {
  name        = "eai-aws-poc-aws-credentials"
  description = "Dynamic AWS credentials: runs assume eai-aws-poc-terraform. No keys are stored."
}

resource "tfe_variable" "aws_provider_auth" {
  variable_set_id = tfe_variable_set.aws.id
  category        = "env"
  key             = "TFC_AWS_PROVIDER_AUTH" # switches dynamic credentials on for the AWS provider
  value           = "true"
}

resource "tfe_variable" "aws_run_role" {
  variable_set_id = tfe_variable_set.aws.id
  category        = "env"
  key             = "TFC_AWS_RUN_ROLE_ARN" # which role the runs assume (both plan and apply)
  value           = aws_iam_role.terraform.arn
}

resource "tfe_project_variable_set" "aws" {
  project_id      = tfe_project.poc.id
  variable_set_id = tfe_variable_set.aws.id
}

# The foundation's one input: the budget's alert address (infra/foundation/budget.tf).
resource "tfe_variable" "alert_email" {
  workspace_id = tfe_workspace.layer["foundation"].id
  category     = "terraform"
  key          = "alert_email"
  value        = var.alert_email
  sensitive    = true # write-only in HCP's screens and API; the run itself still uses the value normally
}
