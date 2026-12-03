# A budget alerts, it does not stop spending. `make aks-destroy` is what stops it.
#
# Azure budgets are in the billing currency (EUR on most German accounts) and
# their thresholds are percentages of the amount. The amount is the highest
# alert, so 20 and 50 become 40 % and 100 % of 50.

data "azurerm_subscription" "current" {}

locals {
  amount = max(var.alert_thresholds...)
}

resource "azurerm_consumption_budget_subscription" "monthly" {
  name            = var.name
  subscription_id = data.azurerm_subscription.current.id
  amount          = local.amount
  time_grain      = "Monthly"

  # A budget must start on the first of a month. The start is set once, at
  # the first apply, and kept after that.
  time_period {
    start_date = formatdate("YYYY-MM-01'T'00:00:00Z", plantimestamp())
  }

  dynamic "notification" {
    for_each = toset(var.alert_thresholds)

    content {
      enabled        = true
      operator       = "GreaterThan"
      threshold      = floor(notification.value / local.amount * 100)
      threshold_type = "Actual"
      contact_emails = [var.alert_email]
    }
  }

  lifecycle {
    ignore_changes = [time_period]
  }
}
