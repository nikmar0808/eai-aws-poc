# The monthly cost budget, created by hand in Stage 0 (it had to exist before anything could cost money) and adopted
# here, so that from now on it changes only through code. The Stage 1 pre-check (round 4) proved this code plans
# "1 to import, 0 to add, 0 to change".

import {
  to = aws_budgets_budget.monthly
  id = "591019227587:eai-poc6-monthly" # account ID and budget name, joined by a colon
}

resource "aws_budgets_budget" "monthly" {
  name         = "eai-poc6-monthly"
  budget_type  = "COST"
  limit_amount = "20.0" # as AWS stores it: "20" would be read back as "20.0" and show as a change
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # What counts as spend: the charges BEFORE credits and refunds. A budget that counts credits sees USD 0 on the Free
  # plan, whatever runs (why November 2026's USD 30 went unnoticed; Stage 0, A3).
  cost_types {
    include_credit             = false
    include_refund             = false
    include_discount           = true
    include_other_subscription = true
    include_recurring          = true
    include_subscription       = true
    include_support            = true
    include_tax                = true
    include_upfront            = true
    use_amortized              = false
    use_blended                = false
  }

  # Four alerts: actual spend above 25, 50 and 100% of the limit (USD 5, 10, 20), and a forecast above 100%.
  dynamic "notification" {
    for_each = [
      { type = "ACTUAL", threshold = 25 },
      { type = "ACTUAL", threshold = 50 },
      { type = "ACTUAL", threshold = 100 },
      { type = "FORECASTED", threshold = 100 },
    ]
    content {
      notification_type          = notification.value.type
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value.threshold
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = [var.alert_email]
    }
  }

  # Since about 15 Dec 2026, AWS's answer to "which notifications does this budget have?" leaves out each one's
  # threshold type (PERCENTAGE). The AWS provider (6.75.0) then cannot match AWS's four alerts with these four, reads
  # them as missing, and plans to create them again, which would fail or duplicate them. The alerts were checked with
  # the AWS CLI on 15 Dec: all four present, state OK, the right address. So Terraform keeps managing the budget
  # (limit, cost types) but stops comparing its alerts. A change to the alerts now needs this line removed for that
  # change, or a newer provider that reads the answer correctly; check after each provider upgrade.
  lifecycle {
    ignore_changes = [notification]
  }
}
