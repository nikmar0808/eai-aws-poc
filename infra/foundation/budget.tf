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
}
