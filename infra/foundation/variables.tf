variable "alert_email" {
  description = "Where the budget's alerts are e-mailed. Set as a workspace variable by infra/bootstrap (hcp.tf)."
  type        = string
  # Not sensitive in code (see the bootstrap's variables.tf): HCP Terraform hides the value in its screens.

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.alert_email))
    error_message = "alert_email must be one e-mail address with no spaces or line breaks."
  }
}
