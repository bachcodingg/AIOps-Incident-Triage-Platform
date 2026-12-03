include "azure" {
  path   = find_in_parent_folders("azure.hcl")
  expose = true
}

include "backend" {
  path = find_in_parent_folders("backend.hcl")
}

terraform {
  source = "${get_terragrunt_dir()}/../../../modules/azure/budget"
}

inputs = {
  name        = include.azure.locals.name
  alert_email = get_env("BUDGET_ALERT_EMAIL")
}
