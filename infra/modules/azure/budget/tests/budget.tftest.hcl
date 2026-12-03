mock_provider "azurerm" {
  mock_data "azurerm_subscription" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000"
    }
  }
}

variables {
  name        = "test"
  alert_email = "alerts@example.com"
}

run "alerts_at_20_and_50_on_actual_spend" {
  command = plan

  assert {
    condition     = azurerm_consumption_budget_subscription.monthly.amount == 50
    error_message = "the amount must be the highest alert"
  }

  assert {
    condition     = toset([for n in azurerm_consumption_budget_subscription.monthly.notification : n.threshold]) == toset([40, 100])
    error_message = "20 and 50 must become 40 % and 100 % of the amount"
  }

  assert {
    condition     = alltrue([for n in azurerm_consumption_budget_subscription.monthly.notification : n.threshold_type == "Actual"])
    error_message = "alert on money spent, not on a forecast"
  }
}

run "starts_on_the_first_of_a_month" {
  command = plan

  assert {
    condition     = endswith(azurerm_consumption_budget_subscription.monthly.time_period[0].start_date, "-01T00:00:00Z")
    error_message = "Azure rejects a budget that does not start on the first of a month"
  }
}
