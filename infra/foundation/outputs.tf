# What the session and EKS layers (and CI) read from the foundation.

output "vpc_id" {
  value = aws_vpc.main.id
}

output "subnet_ids" {
  description = "Subnet ids by name: public-a, public-b, private-a, private-b."
  value       = { for k, s in aws_subnet.this : k => s.id }
}

output "security_group_ids" {
  value = {
    machine  = aws_security_group.machine.id
    database = aws_security_group.database.id
    vpc_link = aws_security_group.vpc_link.id
  }
}

output "ecr_registry" {
  description = "The registry's address, the part before the repository name in every image reference."
  value       = split("/", aws_ecr_repository.this["eai-aws-poc/eai-java-gateway"].repository_url)[0]
}

output "ecr_repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

# Stage 5: the public address (also the token issuer's base) and where the session layer registers the machine.
output "api_endpoint" {
  description = "The backend's only public address (API Gateway, AWS's certificate), without a trailing slash."
  value       = aws_apigatewayv2_api.front.api_endpoint
}

output "cloud_map_service_id" {
  description = "The Cloud Map service the API's integration sends to; the session layer adds the machine to it."
  value       = aws_service_discovery_service.traefik.id
}

output "deploy_document" {
  value = aws_ssm_document.deploy.name
}
