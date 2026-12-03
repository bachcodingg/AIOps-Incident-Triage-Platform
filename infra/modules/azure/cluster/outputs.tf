output "name" {
  value = azurerm_kubernetes_cluster.this.name
}

output "node_resource_group" {
  description = "Where AKS puts load balancers, public IPs and disks. It goes away with the cluster."
  value       = azurerm_kubernetes_cluster.this.node_resource_group
}

output "oidc_issuer_url" {
  description = "Issuer for the federated credentials of workload identities."
  value       = azurerm_kubernetes_cluster.this.oidc_issuer_url
}
