# Inputs of the bootstrap layer. Only one has no default: the budget's alert address, which is personal and is
# therefore in no file. It is given for each run as an environment variable:  $env:TF_VAR_alert_email = '...'

variable "alert_email" {
  description = "Where the budget alerts are e-mailed. Copied into the foundation workspace as a variable."
  type        = string
  # Not marked sensitive here: it is personal, not secret, and a sensitive value hides the budget's alerts in
  # every plan (Stage 1 pre-check, round 3). HCP Terraform hides it in its own screens instead (hcp.tf).

  # One address, no spaces or line breaks: a line break pasted into $env:TF_VAR_alert_email reached the budget in
  # Stage 1A. Stops the plan here instead.
  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.alert_email))
    error_message = "alert_email must be one e-mail address with no spaces or line breaks."
  }
}

variable "github_repository" {
  description = "The repository whose workflows may assume the CI role, in GitHub's immutable subject format."
  type        = string
  # owner@owner-id/repository@repository-id: read from GitHub in the Stage 1 pre-check (round 0). Repositories
  # created after July 2026 carry this form in their OIDC tokens; the numbers survive a rename, the names do not.
  default = "nikmar0808@217144230/eai-aws-poc@1488579474"
}

variable "github_owner" {
  description = "The GitHub account the HCP Terraform GitHub App is installed on."
  type        = string
  default     = "nikmar0808"
}

variable "github_repository_name" {
  description = "The repository the foundation workspace follows, as owner/name (the GitHub App's form)."
  type        = string
  default     = "nikmar0808/eai-aws-poc"
}

variable "hcp_project" {
  description = "The HCP Terraform project holding this repository's run workspaces."
  type        = string
  default     = "eai-aws-poc"
}

variable "terraform_version" {
  description = "The Terraform version HCP Terraform uses for remote runs: the same as on the laptop."
  type        = string
  default     = "1.15.8"
}
