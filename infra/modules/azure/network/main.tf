# The session's resource group and its network. Everything here goes away with
# `make aks-destroy`; deleting the group is what proves it.
#
# Pods get addresses from the Azure CNI overlay, not from this subnet, so a /22
# is plenty for the nodes. There is no NAT gateway: nodes leave through the
# cluster's Standard load balancer, which a cluster with public services needs
# anyway. On AWS the single NAT gateway is the largest fixed cost; here it is 0.

resource "azurerm_resource_group" "this" {
  name     = var.name
  location = var.location
}

resource "azurerm_virtual_network" "this" {
  name                = var.name
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  address_space       = [var.address_space]
}

resource "azurerm_subnet" "nodes" {
  #checkov:skip=CKV2_AZURE_31:AKS puts its own NSG on the node NICs and opens exactly the LoadBalancer ports; a subnet NSG would have to mirror those rules by hand.
  name                 = "nodes"
  resource_group_name  = azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [cidrsubnet(var.address_space, 6, 0)]

  # Outbound goes through the cluster's load balancer, never through the
  # implicit default outbound IP Azure is retiring.
  default_outbound_access_enabled = false
}
