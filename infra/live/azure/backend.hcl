# Every Azure unit except `state`, which has to exist before this backend does.
# The blob lease is the lock; Entra ID, not an account key, is the credential.
locals {
  azure = read_terragrunt_config(find_in_parent_folders("azure.hcl"))
}

generate "backend" {
  path      = "backend.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOF
    terraform {
      backend "azurerm" {
        subscription_id      = "${local.azure.locals.subscription_id}"
        resource_group_name  = "${local.azure.locals.state_resource_group}"
        storage_account_name = "${local.azure.locals.state_storage_account}"
        container_name       = "${local.azure.locals.state_container}"
        key                  = "azure/${path_relative_to_include()}/terraform.tfstate"
        use_azuread_auth     = true
      }
    }
  EOF
}
