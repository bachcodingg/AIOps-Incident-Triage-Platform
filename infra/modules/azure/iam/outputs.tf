output "client_ids" {
  description = "Per service account, the value of its azure.workload.identity/client-id annotation."
  value       = { for k, v in azurerm_user_assigned_identity.workload : k => v.client_id }
}

output "external_secrets_client_id" {
  description = "Passed to the root Application as secretStore.identity by `make aks`."
  value       = azurerm_user_assigned_identity.workload["external-secrets"].client_id
}

output "key_vault_uri" {
  description = "Passed to the root Application as secretStore.vaultUri by `make aks`."
  value       = azurerm_key_vault.secrets.vault_uri
}

output "loki_storage_account" {
  value = azurerm_storage_account.loki.name
}

output "loki_container" {
  value = azurerm_storage_container.loki.name
}

output "loki_client_id" {
  description = "Passed to the root Application as logStorage.identity by `make aks`."
  value       = azurerm_user_assigned_identity.workload["loki"].client_id
}
