# infra/session: what exists only while the learner works (Stage 2: the machine; Stage 3: the database; Stage 4: the
# passwords; Stage 5: the machine's entry in the front door's Cloud Map service, so API Gateway can reach it). `terraform apply` starts a session, `terraform destroy` ends it; between sessions nothing here costs
# money. It runs in HCP Terraform (workspace eai-aws-session, CLI-driven: started from the laptop, executed on HCP's
# machines with the role eai-aws-poc-terraform, so no AWS key is involved).
#
#   foundation (kept, found here by name and tag)            session layer (this folder)
#   VPC eai-aws-poc, subnet eai-aws-poc-public-b       -->   the machine: EC2 m7i-flex.large, k3s by cloud-init
#   security group eai-aws-poc-machine (no inbound)    -->     (machine-init.sh), Systems Manager only
#   instance profile eai-aws-poc-machine (Stage 2A)    -->
#   subnet group eai-aws-poc-database, parameter group -->   the database: RDS PostgreSQL 16.16, db.t4g.micro, ap-south-1b
#   eai-aws-poc-postgres16, security group                   (Stage 3)
#   eai-aws-poc-database (5432 from the machine only)        the seven passwords of the Secret eai-secrets (Stage 4),
#                                                            in Parameter Store under /eai-aws-poc/session/
#
# Stage 4: no password is in this workspace's plan or state. Each is made by an ephemeral random_password (a value that
# exists only while a run lasts) and given to AWS through write-only arguments (value_wo, password_wo), which Terraform
# passes to the provider and never stores. Proven in the Stage 4 pre-check, round 2: the state holds none of the seven
# values, and the database accepts the one in its parameter.

terraform {
  required_version = ">= 1.15.0"

  cloud {
    organization = "MyOtg"
    workspaces {
      name = "eai-aws-session" # created by infra/bootstrap; remote execution, CLI-driven
    }
  }

  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 6.75" }   # .terraform.lock.hcl: the foundation's 6.75.0
    random = { source = "hashicorp/random", version = "~> 3.7" } # the passwords (Stage 3; ephemeral since Stage 4)
  }
}

# No credentials here: the project's variable set (TFC_AWS_PROVIDER_AUTH, TFC_AWS_RUN_ROLE_ARN) makes each run assume
# the Terraform role.
provider "aws" {
  region = "ap-south-1"
}

locals {
  tags = { Project = "eai-aws-poc", ManagedBy = "terraform", Layer = "session" }

  # Stage 4: the seven passwords of the Secret eai-secrets, by their names in Parameter Store under
  # /eai-aws-poc/session/ (each with its description). Which key of the Secret each becomes is set by the
  # ExternalSecret in deploy/aws/stack-install.sh.
  secrets = {
    "db-master-password"       = "POSTGRES_PASSWORD: master password of the session's RDS database (user smart_meter_admin)"
    "api-security-token"       = "API_SECURITY_TOKEN: the token java-gateway sends to python-validator"
    "keycloak-admin-password"  = "KEYCLOAK_ADMIN_PASSWORD: Keycloak's bootstrap administrator"
    "keycloak-client-secret"   = "KEYCLOAK_CLIENT_SECRET: shared by the realm's three clients"
    "debezium-db-password"     = "DEBEZIUM_DB_PASSWORD: database user debezium"
    "usage-db-password"        = "USAGE_DB_PASSWORD: database user usage_app"
    "notification-db-password" = "NOTIFICATION_DB_PASSWORD: database user notification_app"
  }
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

# ---- The database (Stage 3) -------------------------------------------------------------------------------------------
# Its two fixed pieces are in the foundation (infra/foundation/database.tf), found here by name: the data source fails
# the plan at once, with a clear message, if the foundation has not been applied.
data "aws_db_subnet_group" "database" {
  name = "eai-aws-poc-database"
}

data "aws_security_group" "database" {
  vpc_id = data.aws_vpc.main.id
  name   = "eai-aws-poc-database" # 5432 in, from the machine's security group only (foundation, network.tf)
}

# ---- The passwords (Stage 4) ------------------------------------------------------------------------------------------
# One ephemeral random_password per secret: 32 letters and digits (RDS refuses / @ " and spaces, and the passwords also
# sit inside connection URLs, where other characters would need escaping). An ephemeral resource is opened in every
# plan and apply and forgotten when the run ends, so each run sees NEW values. That changes nothing in a running
# session: a write-only argument is sent only when its resource is created or its *_wo_version changes (pre-check
# round 2: a second plan of the running session showed No changes).
ephemeral "random_password" "secret" {
  for_each = local.secrets
  length   = 32
  special  = false
}

# Each password in Parameter Store, encrypted (SecureString, AWS's own key aws/ssm), where the machine's role may read
# it (foundation, machine.tf: ssm:GetParameter on /eai-aws-poc/session/* only). The External Secrets Operator, with that
# role, copies the seven into the Secret eai-secrets (deploy/aws/stack-install.sh). value_wo: written at creation,
# never stored in the state. To change one from Terraform: raise its value_wo_version and apply (A6). Removed with the
# session.
resource "aws_ssm_parameter" "secret" {
  for_each         = local.secrets
  name             = "/eai-aws-poc/session/${each.key}"
  description      = each.value
  type             = "SecureString"
  value_wo         = ephemeral.random_password.secret[each.key].result
  value_wo_version = 1
  tags             = local.tags
}

# The database. Every setting below was tried on this account in the Stage 3 pre-check (rounds 1 and 2): creation
# about 9 minutes, removal about 2.
resource "aws_db_instance" "db" {
  identifier     = "eai-aws-poc-db"
  engine         = "postgres"
  engine_version = "16.16"        # exact, so AWS cannot pick another minor version; standard support to February 2029
  instance_class = "db.t4g.micro" # 2 burstable vCPUs (Graviton), 1 GiB; USD 0.021 an hour (pre-check, round 0)

  availability_zone      = "ap-south-1b" # the machine's zone: their traffic never crosses zones
  db_subnet_group_name   = data.aws_db_subnet_group.database.name
  vpc_security_group_ids = [data.aws_security_group.database.id]
  publicly_accessible    = false                    # no public address: reachable only inside the VPC
  parameter_group_name   = "eai-aws-poc-postgres16" # foundation, database.tf: logical replication, 2 GB slot cap

  allocated_storage = 20 # GB, gp3's minimum; USD 0.131 per GB-month while the database exists
  storage_type      = "gp3"
  storage_encrypted = true # with AWS's own key aws/rds

  db_name  = "smart_meter_warehouse" # created with the database, as the container's POSTGRES_DB did on kind
  username = "smart_meter_admin"     # the master user, with the name the chart's Jobs use; NOT a superuser on RDS
  # The same value as the parameter db-master-password: both take it from the same ephemeral value in the same apply.
  password_wo         = ephemeral.random_password.secret["db-master-password"].result
  password_wo_version = 1

  backup_retention_period    = 1     # one day: the least that keeps point-in-time restore available
  delete_automated_backups   = true  # nothing kept after destroy (a kept backup would be charged)
  skip_final_snapshot        = true  # a session's data is throw-away: no snapshot at destroy
  deletion_protection        = false # the session's destroy must be able to remove it
  auto_minor_version_upgrade = false # stay on 16.16 for the whole POC
  apply_immediately          = true  # a change applies now, not in the next maintenance window

  performance_insights_enabled = false # not needed here; would add its own charges after the free period
  monitoring_interval          = 0     # no Enhanced Monitoring (it needs another role, and writes to CloudWatch Logs)

  tags = merge(local.tags, { Name = "eai-aws-poc-db" })
}

# ---- The front door (Stage 5) -----------------------------------------------------------------------------------------
# The API, its VPC Link and the Cloud Map service are the foundation's (infra/foundation/frontdoor.tf: free while
# idle, and a permanent address). A session adds only this: the machine's PRIVATE address and Traefik's port as the one
# entry of the service, which API Gateway looks up for every request. About USD 0.10 a month while it exists, by the
# hour. Without it the address answers 503.
data "aws_service_discovery_http_namespace" "front" {
  name = "eai-aws-poc"
}

data "aws_service_discovery_service" "traefik" {
  name         = "traefik"
  namespace_id = data.aws_service_discovery_http_namespace.front.id
}

resource "aws_service_discovery_instance" "machine" {
  instance_id = "machine"
  service_id  = data.aws_service_discovery_service.traefik.id
  attributes = {
    AWS_INSTANCE_IPV4 = aws_instance.machine.private_ip # the attribute names are Cloud Map's own
    AWS_INSTANCE_PORT = "80"
  }
}

# The public address, read here so that scripts\aws-stack.ps1 finds it beside the machine and the database.
data "aws_apigatewayv2_apis" "front" {
  name          = "eai-aws-poc"
  protocol_type = "HTTP"
}

data "aws_apigatewayv2_api" "front" {
  api_id = one(data.aws_apigatewayv2_apis.front.ids) # exactly one API of that name, or the plan stops here
}

output "api_endpoint" {
  description = "The public address: scripts\\aws-stack.ps1 gives it to the chart as Keycloak's name and the token issuer."
  value       = data.aws_apigatewayv2_api.front.api_endpoint
}

output "instance_id" {
  description = "The machine's ID: scripts\\aws-stack.ps1 and Session Manager address it by this."
  value       = aws_instance.machine.id
}

output "image" {
  description = "Which Amazon Linux 2023 image this session started from."
  value       = aws_instance.machine.ami
}

output "db_address" {
  description = "The database's address: scripts\\aws-stack.ps1 passes it to the chart as postgres.host."
  value       = aws_db_instance.db.address
}
