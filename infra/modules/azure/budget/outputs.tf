output "amount" {
  description = "Monthly amount, in the billing currency."
  value       = azurerm_consumption_budget_subscription.monthly.amount
}
