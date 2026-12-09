# What later layers and CI need from the bootstrap.

output "ci_role_arn" {
  description = "Role for GitHub Actions: becomes the repository variable AWS_CI_ROLE_ARN (Stage 1B)."
  value       = aws_iam_role.ci.arn
}

output "terraform_role_arn" {
  description = "Role HCP Terraform runs assume in project eai-aws-poc."
  value       = aws_iam_role.terraform.arn
}

output "github_oidc_provider_arn" {
  value = aws_iam_openid_connect_provider.github.arn
}

output "hcp_workspaces" {
  description = "The run workspaces: name to id."
  value       = { for k, w in tfe_workspace.layer : w.name => w.id }
}
