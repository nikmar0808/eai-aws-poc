# The front door (Stage 5): the only public way in to the backend.
#
#   client --HTTPS--> API Gateway HTTP API eai-aws-poc ($default stage: throttling, access log)
#            --VPC Link eai-aws-poc (network interfaces in private-a and private-b, group eai-aws-poc-vpc-link)-->
#          Cloud Map: namespace eai-aws-poc (HTTP), service traefik  --one entry per session: the machine's
#          private address and port 80 (infra/session)-->  the machine (group eai-aws-poc-machine: port 80 from the VPC
#          Link's group only) --> k3s's Traefik --> Ingress (chart): /health, /api -> java-gateway; /realms/eai -> Keycloak
#
# Why no load balancer: AWS refuses to create one on this account ("This AWS account currently does not support
# creating load balancers", OperationNotPermitted; Stage 5 pre-check, round 1). API Gateway's VPC Link can also send to
# a Cloud Map service, which round 1 proved end to end. See ADR-025.
#
# Why here and not in the session layer: nothing below costs money while idle (the API is charged per request, USD
# 1.05 a million in Mumbai; the VPC Link, the namespace and the service are free), and keeping them makes the public
# address permanent, so it can be the token issuer and a fixed setting in CI. Between sessions the address answers 503
# (no machine registered). Only the Cloud Map entry (about USD 0.10 a month, by the hour) is per session.

# ---- Security groups: each hop accepts only the hop before it ------------------------------------------------------
# The VPC Link's network interfaces only SEND, to the machine's port 80; nothing may come in.
resource "aws_security_group" "vpc_link" {
  name        = "eai-aws-poc-vpc-link"
  description = "API Gateway VPC Link: sends to the k3s machine on 80; no inbound"
  vpc_id      = aws_vpc.main.id
  tags        = merge(local.tags, { Name = "eai-aws-poc-vpc-link" })
}

resource "aws_vpc_security_group_egress_rule" "vpc_link_to_machine" {
  security_group_id            = aws_security_group.vpc_link.id
  description                  = "HTTP to the k3s machine (Traefik)"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.machine.id # a group, not addresses: follows every new machine
}

# The machine's only inbound rule. Nothing from the internet (pre-check round 1: its public address answered nothing).
resource "aws_vpc_security_group_ingress_rule" "machine_from_vpc_link" {
  security_group_id            = aws_security_group.machine.id
  description                  = "HTTP from the API Gateway VPC Link only (Traefik)"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.vpc_link.id
}

# ---- Cloud Map: where API Gateway finds the machine ------------------------------------------------------------------
# An HTTP namespace is looked up through Cloud Map's API only: no DNS zone, so no Route 53 charge.
resource "aws_service_discovery_http_namespace" "front" {
  name        = "eai-aws-poc"
  description = "POC 6 front door: API Gateway finds the k3s machine here"
  tags        = local.tags
}

# The service the API's integration names. Its entries are made by the session layer (one: the machine).
resource "aws_service_discovery_service" "traefik" {
  name         = "traefik"
  namespace_id = aws_service_discovery_http_namespace.front.id
  tags         = local.tags
}

# ---- API Gateway ----------------------------------------------------------------------------------------------------------
# The VPC Link for HTTP APIs: network interfaces API Gateway keeps in the two private subnets. No charge. (AWS may mark
# one INACTIVE after about 60 days without traffic; it is used every session.)
resource "aws_apigatewayv2_vpc_link" "front" {
  name               = "eai-aws-poc"
  security_group_ids = [aws_security_group.vpc_link.id]
  subnet_ids         = [aws_subnet.this["private-a"].id, aws_subnet.this["private-b"].id]
  tags               = merge(local.tags, { Name = "eai-aws-poc" })
}

# The HTTP API: https://<id>.execute-api.ap-south-1.amazonaws.com, with AWS's certificate.
resource "aws_apigatewayv2_api" "front" {
  name          = "eai-aws-poc"
  protocol_type = "HTTP"
  description   = "POC 6 front door: VPC Link -> Cloud Map -> Traefik on the k3s machine"
  tags          = local.tags
}

# Access log: one JSON line per routed request, without the client's address. Requests that match no route are not
# logged (pre-check round 1); they show only in API Gateway's metrics. 7 days, within CloudWatch Logs' free 5 GB.
# Accepted Trivy finding AVD-AWS-0017 (log group not encrypted with a customer-managed key): AWS's own encryption,
# no customer key on the Free plan (as for ECR).
#trivy:ignore:AVD-AWS-0017:exp:2027-03-31
resource "aws_cloudwatch_log_group" "api" {
  name              = "/aws/apigateway/eai-aws-poc"
  retention_in_days = 7
  tags              = local.tags
}

# $default: served at the address's root; auto_deploy publishes route changes at once. Throttling for every route: 50
# requests a second on average, bursts of 100 (room for the e2e suite, which runs from inside AWS with little latency);
# above that API Gateway answers 429 itself, before anything reaches the VPC.
resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.front.id
  name        = "$default"
  auto_deploy = true
  default_route_settings {
    throttling_burst_limit = 100
    throttling_rate_limit  = 50
  }
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api.arn
    format = jsonencode({
      requestId          = "$context.requestId"
      time               = "$context.requestTime"
      method             = "$context.httpMethod"
      path               = "$context.path"
      routeKey           = "$context.routeKey"
      status             = "$context.status"
      integrationStatus  = "$context.integrationStatus"
      integrationLatency = "$context.integrationLatency"
      responseLatency    = "$context.responseLatency"
      integrationError   = "$context.integrationErrorMessage"
    })
  }
  tags = local.tags
}

# One integration: through the VPC Link to whatever the Cloud Map service lists, path unchanged (round 1).
resource "aws_apigatewayv2_integration" "traefik" {
  api_id                 = aws_apigatewayv2_api.front.id
  integration_type       = "HTTP_PROXY"
  integration_method     = "ANY"
  connection_type        = "VPC_LINK"
  connection_id          = aws_apigatewayv2_vpc_link.front.id
  integration_uri        = aws_service_discovery_service.traefik.arn
  payload_format_version = "1.0"
}

# Only these paths are public. Anything else (/realms/master, /admin, /v3/api-docs, /) gets API Gateway's own 404 and
# never reaches the VPC (round 1).
resource "aws_apigatewayv2_route" "public" {
  for_each  = toset(["GET /health", "ANY /api/{proxy+}", "ANY /realms/eai/{proxy+}"])
  api_id    = aws_apigatewayv2_api.front.id
  route_key = each.key
  target    = "integrations/${aws_apigatewayv2_integration.traefik.id}"
}
