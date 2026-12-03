include "azure" {
  path   = find_in_parent_folders("azure.hcl")
  expose = true
}

include "backend" {
  path = find_in_parent_folders("backend.hcl")
}

terraform {
  source = "${get_terragrunt_dir()}/../../../modules/azure/cluster"
}

dependency "network" {
  config_path = "../network"

  mock_outputs = {
    resource_group_name = "incidentlens"
    location            = "germanywestcentral"
    node_subnet_id      = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/incidentlens/providers/Microsoft.Network/virtualNetworks/incidentlens/subnets/nodes"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan"]
}

inputs = {
  name                = include.azure.locals.name
  resource_group_name = dependency.network.outputs.resource_group_name
  location            = dependency.network.outputs.location
  subnet_id           = dependency.network.outputs.node_subnet_id
  # For example ADMIN_CIDR=203.0.113.10/32. There is deliberately no default.
  authorized_ip_ranges = [get_env("ADMIN_CIDR")]
}
