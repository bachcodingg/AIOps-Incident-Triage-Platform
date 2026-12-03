output "client_id" {
  description = "Value of the AZURE_PLAN_CLIENT_ID repository variable."
  value       = azurerm_user_assigned_identity.plan.client_id
}

output "tenant_id" {
  description = "Value of the AZURE_TENANT_ID repository variable."
  value       = azurerm_user_assigned_identity.plan.tenant_id
}
