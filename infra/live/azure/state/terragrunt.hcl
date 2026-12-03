# Bootstrap: run once. Its own state stays local, and a lost copy can be
# re-imported, because the group and the account have fixed names.
include "azure" {
  path   = find_in_parent_folders("azure.hcl")
  expose = true
}

terraform {
  source = "${get_terragrunt_dir()}/../../../modules/azure/state"
}

inputs = {
  resource_group_name  = include.azure.locals.state_resource_group
  location             = include.azure.locals.location
  storage_account_name = include.azure.locals.state_storage_account
  container_name       = include.azure.locals.state_container
}
