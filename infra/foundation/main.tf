# infra/foundation: what stays for the whole POC and costs (almost) nothing while idle:
#   budget.tf   the monthly budget created by hand in Stage 0, adopted here (import)
#   network.tf  the VPC, its four subnets, the internet gateway, route tables and two security groups
#   ecr.tf      six ECR repositories: the five images and the Helm chart
#   machine.tf  the machine's IAM role and instance profile (Stage 2), and what it may read in Parameter Store (Stage 3)
#   database.tf the database's subnet group and parameter group (Stage 3); the database itself is in infra/session
# It runs in HCP Terraform (workspace eai-aws-foundation), assuming the role eai-aws-poc-terraform through dynamic
# credentials: nothing on the laptop or in this folder holds an AWS key.

terraform {
  required_version = ">= 1.15.0"

  cloud {
    organization = "MyOtg"
    workspaces {
      name = "eai-aws-foundation" # created by infra/bootstrap; "remote" execution
    }
  }

  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.75" }
  }
}

# No credentials here: the workspace's variables TFC_AWS_PROVIDER_AUTH and TFC_AWS_RUN_ROLE_ARN make each run assume
# the role. No default_tags either: they would add tags to the adopted budget, which must import with no change;
# every new resource is tagged explicitly with local.tags instead.
provider "aws" {
  region = "ap-south-1"
}

locals {
  tags = { Project = "eai-aws-poc", ManagedBy = "terraform", Layer = "foundation" }
}
