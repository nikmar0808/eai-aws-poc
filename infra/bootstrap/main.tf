# infra/bootstrap: the one layer run from the learner's laptop, signed in as a person (aws login, MFA).
# It creates what every other layer needs before it can run without stored keys:
#   - the account's two OIDC providers (adopted, not created: they already exist; see oidc.tf),
#   - the role GitHub Actions assumes (roles.tf, "ci"),
#   - the role HCP Terraform's runs assume (roles.tf, "terraform"),
#   - HCP Terraform's project, workspaces and the variables that switch on dynamic credentials (hcp.tf).
# Its state lives in HCP Terraform (workspace eai-aws-bootstrap, execution mode "local"): Terraform runs on the laptop,
# with the laptop's AWS sign-in, but the state is kept safely off the laptop.

terraform {
  required_version = ">= 1.15.0"

  # Where the state is kept. The workspace must already exist with execution mode "local"
  # (scripts/hcp-bootstrap-workspace.ps1 creates it): otherwise HCP would run this layer on its own machines,
  # which have no AWS credentials until this very layer has created the role they use.
  cloud {
    organization = "MyOtg"
    workspaces {
      name = "eai-aws-bootstrap"
    }
  }

  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.75" } # 6.75.0 on 9 Dec 2026
    tfe = { source = "hashicorp/tfe", version = "~> 0.84" } # HCP Terraform's own provider; 0.84.0 on 9 Dec 2026
  }
}

# AWS: credentials come from `aws login` on the laptop (the default profile). No keys are written anywhere.
# IAM is global; the Region only says where API calls are sent.
provider "aws" {
  region = "ap-south-1"
}

# HCP Terraform: the token comes from `terraform login` (the CLI's credentials file).
provider "tfe" {
  hostname     = "app.terraform.io"
  organization = "MyOtg"
}

# Who is running this: used to build ARNs without typing the account number into policies.
data "aws_caller_identity" "current" {}
