variable "alert_email" {
  description = "Where the budget's alerts are e-mailed. Set as a workspace variable by infra/bootstrap (hcp.tf)."
  type        = string
  # Not sensitive in code (see the bootstrap's variables.tf): HCP Terraform hides the value in its screens.
}
