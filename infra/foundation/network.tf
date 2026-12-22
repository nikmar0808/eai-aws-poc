# The network every later layer uses. A VPC costs nothing; neither do subnets, route tables, an internet gateway or
# security groups. What costs money (public addresses, load balancers, NAT gateways) is created only in the session
# layer, and there is deliberately no NAT gateway at all (about USD 0.06 an hour plus traffic).
#
#   VPC 10.60.0.0/16, Mumbai
#   +-- public-a  10.60.0.0/24   ap-south-1a   route 0.0.0.0/0 -> internet gateway   (the machine, Stage 2)
#   +-- public-b  10.60.1.0/24   ap-south-1b   route 0.0.0.0/0 -> internet gateway   (second AZ: load balancer, EKS)
#   +-- private-a 10.60.10.0/24  ap-south-1a   no route out                          (RDS, Stage 3)
#   +-- private-b 10.60.11.0/24  ap-south-1b   no route out                          (RDS needs subnets in two AZs)

resource "aws_vpc" "main" {
  cidr_block           = "10.60.0.0/16" # 65,536 addresses; chosen not to overlap the usual home and Docker ranges
  enable_dns_support   = true           # the VPC's own DNS resolver answers ...
  enable_dns_hostnames = true           # ... and gives instances and RDS names that resolve inside the VPC
  tags                 = merge(local.tags, { Name = "eai-aws-poc" })
}

# The VPC's default security group allows all traffic between its members. Nothing should use it by accident, so
# Terraform takes it over and removes every rule (a resource with no ingress or egress blocks means "no rules").
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id
  tags   = merge(local.tags, { Name = "eai-aws-poc-default-unused" })
}

# The VPC's door to the internet, for subnets whose route table points at it.
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = merge(local.tags, { Name = "eai-aws-poc" })
}

locals {
  subnets = {
    public-a  = { cidr = "10.60.0.0/24", az = "ap-south-1a", public = true }
    public-b  = { cidr = "10.60.1.0/24", az = "ap-south-1b", public = true }
    private-a = { cidr = "10.60.10.0/24", az = "ap-south-1a", public = false }
    private-b = { cidr = "10.60.11.0/24", az = "ap-south-1b", public = false }
  }
}

resource "aws_subnet" "this" {
  for_each          = local.subnets
  vpc_id            = aws_vpc.main.id
  cidr_block        = each.value.cidr
  availability_zone = each.value.az
  # No address is handed out automatically, even in the public subnets: the session layer asks for one explicitly on
  # the one machine that needs it, so nothing gets a public address (USD 0.005 an hour each) by default.
  map_public_ip_on_launch = false
  tags                    = merge(local.tags, { Name = "eai-aws-poc-${each.key}", Tier = each.value.public ? "public" : "private" })
}

# Public subnets: everything not inside the VPC goes to the internet gateway.
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = merge(local.tags, { Name = "eai-aws-poc-public" })
}

# Private subnets: only the VPC's own range (AWS adds that "local" route to every table by itself).
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  tags   = merge(local.tags, { Name = "eai-aws-poc-private" })
}

resource "aws_route_table_association" "this" {
  for_each       = aws_subnet.this
  subnet_id      = each.value.id
  route_table_id = local.subnets[each.key].public ? aws_route_table.public.id : aws_route_table.private.id
}

# --- Security groups: a firewall around each resource. Rules are separate resources (the provider's current way). ---

# The machine (Stage 2). The learner reaches it through Systems Manager, which the machine's agent connects to OUTWARD.
# Its only inbound rule is port 80 from API Gateway's VPC Link (Stage 5, frontdoor.tf); nothing from the internet.
resource "aws_security_group" "machine" {
  name        = "eai-aws-poc-machine"
  description = "The k3s machine: no inbound; all outbound (ECR, SSM, packages)"
  vpc_id      = aws_vpc.main.id
  tags        = merge(local.tags, { Name = "eai-aws-poc-machine" })
}

# Accepted Trivy finding AVD-AWS-0104 (CRITICAL, unrestricted egress): the machine needs outbound access to anywhere
# (image pulls, Systems Manager, k3s and Helm downloads), and there is no NAT gateway or proxy to narrow it (Stage 1A,
# A7). The ignore lapses on its date, and iac-check fails again until the decision is renewed or the rule narrowed.
#trivy:ignore:AVD-AWS-0104:exp:2027-03-31
resource "aws_vpc_security_group_egress_rule" "machine_all" {
  security_group_id = aws_security_group.machine.id
  description       = "All outbound: image pulls, Systems Manager, k3s and Helm downloads"
  ip_protocol       = "-1" # every protocol
  cidr_ipv4         = "0.0.0.0/0"
}

# The database (Stage 3): PostgreSQL's port, from the machine's security group only. No outbound rule: a database
# answers connections; it never needs to start one.
resource "aws_security_group" "database" {
  name        = "eai-aws-poc-database"
  description = "RDS PostgreSQL: 5432 from the machine only"
  vpc_id      = aws_vpc.main.id
  tags        = merge(local.tags, { Name = "eai-aws-poc-database" })
}

resource "aws_vpc_security_group_ingress_rule" "database_from_machine" {
  security_group_id            = aws_security_group.database.id
  description                  = "PostgreSQL from the k3s machine"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.machine.id # a group, not an address: follows the machine
}
