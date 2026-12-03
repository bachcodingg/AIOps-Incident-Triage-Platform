include "azure" {
  path   = find_in_parent_folders("azure.hcl")
  expose = true
}

include "backend" {
  path = find_in_parent_folders("backend.hcl")
}

terraform {
  source = "${get_terragrunt_dir()}/../../../modules/azure/iam"
}

dependency "network" {
  config_path = "../network"

  mock_outputs = {
    resource_group_name = "incidentlens"
    location            = "germanywestcentral"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan"]
}

dependency "cluster" {
  config_path = "../cluster"

  mock_outputs = {
    oidc_issuer_url = "https://germanywestcentral.oic.prod-aks.azure.com/00000000-0000-0000-0000-000000000000/00000000-0000-0000-0000-000000000000/"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan"]
}

inputs = {
  name                = include.azure.locals.name
  name_suffix         = include.azure.locals.suffix
  resource_group_name = dependency.network.outputs.resource_group_name
  location            = dependency.network.outputs.location
  oidc_issuer_url     = dependency.cluster.outputs.oidc_issuer_url
}
