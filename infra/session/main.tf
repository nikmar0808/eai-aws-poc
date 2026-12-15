# infra/session: what exists only while the learner works (Stage 2: the machine; Stage 3 adds the database, Stage 5 the
# front door). `terraform apply` starts a session, `terraform destroy` ends it; between sessions nothing here costs
# money. It runs in HCP Terraform (workspace eai-aws-session, CLI-driven: started from the laptop, executed on HCP's
# machines with the role eai-aws-poc-terraform, so no AWS key is involved).
#
#   foundation (kept, found here by name and tag)            session layer (this folder)
#   VPC eai-aws-poc, subnet eai-aws-poc-public-b       -->   the machine: EC2 m7i-flex.large, k3s by cloud-init
#   security group eai-aws-poc-machine (no inbound)    -->     (machine-init.sh), Systems Manager only
#   instance profile eai-aws-poc-machine (Stage 2A)    -->

terraform {
  required_version = ">= 1.15.0"

  cloud {
    organization = "MyOtg"
    workspaces {
      name = "eai-aws-session" # created by infra/bootstrap; remote execution, CLI-driven
    }
  }

  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.75" } # .terraform.lock.hcl: the foundation's 6.75.0
  }
}

# No credentials here: the project's variable set (TFC_AWS_PROVIDER_AUTH, TFC_AWS_RUN_ROLE_ARN) makes each run assume
# the Terraform role.
provider "aws" {
  region = "ap-south-1"
}

locals {
  tags = { Project = "eai-aws-poc", ManagedBy = "terraform", Layer = "session" }
}

# ---- The foundation, found by name and tag (the session layer never reads the foundation's state) --------------------
data "aws_vpc" "main" {
  tags = { Name = "eai-aws-poc" }
}

# public-b (ap-south-1b): the database of Stage 3 must be in 1b (db.t4g.micro is not offered in 1a), and the machine
# sits in the same zone, so their traffic never crosses zones (Stage 3 pre-check, decision of 10 Dec).
data "aws_subnet" "public_b" {
  vpc_id = data.aws_vpc.main.id
  tags   = { Name = "eai-aws-poc-public-b" }
}

data "aws_security_group" "machine" {
  vpc_id = data.aws_vpc.main.id
  name   = "eai-aws-poc-machine"
}

# Stage 2A: the machine's identity, created once in the foundation.
data "aws_iam_instance_profile" "machine" {
  name = "eai-aws-poc-machine"
}

# The newest Amazon Linux 2023 for x86_64, read at every start from AWS's public parameter. Never typed in: it moved
# from 2023.12.20261204 to 2023.12.20261209 overnight during the pre-check.
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# ---- The machine ------------------------------------------------------------------------------------------------------
# m7i-flex.large: 2 vCPUs, 8 GiB, the largest type on the Free plan (round 0), USD 0.10075 an hour. The stack with
# monitoring used 70% of its memory and 12% of its CPU (round 2, phase D).
# A public address (USD 0.005 an hour) because the machine must reach ECR, Systems Manager and the downloads, and there
# is no NAT gateway; nothing can come IN, as its security group has no inbound rule.
#trivy:ignore:AVD-AWS-0009:exp:2027-03-31
resource "aws_instance" "machine" {
  ami                         = data.aws_ssm_parameter.al2023.insecure_value
  instance_type               = "m7i-flex.large"
  subnet_id                   = data.aws_subnet.public_b.id
  vpc_security_group_ids      = [data.aws_security_group.machine.id]
  associate_public_ip_address = true
  iam_instance_profile        = data.aws_iam_instance_profile.machine.name

  # IMDSv2 only (a token is needed for every read), and 2 hops: pods are one network hop further from the metadata
  # service than the machine itself, and they need the machine's role (ECR credential helper; later the secrets
  # operator). Proven in round 1: "IMDS-FROM-POD role".
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  # 30 GiB gp3, encrypted, gone with the machine. The stack used 9% of it (round 1).
  root_block_device {
    volume_type           = "gp3"
    volume_size           = 30
    encrypted             = true
    delete_on_termination = true
  }

  # Runs once, as root, at the first start (cloud-init): k3s, the ECR credential helper, Helm.
  user_data                   = file("${path.module}/machine-init.sh")
  user_data_replace_on_change = true

  tags        = merge(local.tags, { Name = "eai-aws-poc-machine" })
  volume_tags = merge(local.tags, { Name = "eai-aws-poc-machine" })
}

output "instance_id" {
  description = "The machine's ID: scripts\\aws-stack.ps1 and Session Manager address it by this."
  value       = aws_instance.machine.id
}

output "image" {
  description = "Which Amazon Linux 2023 image this session started from."
  value       = aws_instance.machine.ami
}
