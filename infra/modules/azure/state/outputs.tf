output "resource_group_name" {
  value = azurerm_resource_group.state.name
}

output "storage_account_name" {
  value = azurerm_storage_account.state.name
}

output "container_id" {
  description = "Scope for role assignments on the state blobs."
  value       = azurerm_storage_container.state.id
}
