include "azure" {
  path   = find_in_parent_folders("azure.hcl")
  expose = true
}

include "backend" {
  path = find_in_parent_folders("backend.hcl")
}

terraform {
  source = "${get_terragrunt_dir()}/../../../modules/azure/ci"
}

inputs = {
  name                = include.azure.locals.name
  resource_group_name = include.azure.locals.state_resource_group
  location            = include.azure.locals.location
  github_repository   = "bachcodingg/AIOps-Incident-Triage-Platform"
  # A fixed path, so that this unit needs no dependency on the local-state `state` unit.
  state_container_id = "/subscriptions/${include.azure.locals.subscription_id}/resourceGroups/${include.azure.locals.state_resource_group}/providers/Microsoft.Storage/storageAccounts/${include.azure.locals.state_storage_account}/blobServices/default/containers/${include.azure.locals.state_container}"
}
