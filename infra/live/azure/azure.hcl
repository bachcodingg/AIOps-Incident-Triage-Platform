# Shared by every Azure unit: provider and the environment's values.
# Authentication comes from `az login`, or from GitHub OIDC in CI.
locals {
  name     = "incidentlens"
  location = get_env("AZURE_LOCATION", "germanywestcentral")
  # From the environment, as AWS_ACCOUNT_ID is: CI renders these units without
  # an Azure login. The Makefile reads it from `az account show`.
  subscription_id = get_env("ARM_SUBSCRIPTION_ID")
  # Storage account and Key Vault names are global. Six characters of the
  # subscription's hash keep them unique, and stable, without a random provider.
  suffix = substr(sha1(local.subscription_id), 0, 6)

  state_resource_group  = "${local.name}-tfstate"
  state_storage_account = "${local.name}tf${local.suffix}"
  state_container       = "tfstate"
}

generate "provider" {
  path      = "provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOF
    provider "azurerm" {
      subscription_id = "${local.subscription_id}"
      # Storage accounts have shared keys disabled.
      storage_use_azuread = true

      features {
        # Session resources must free their names for the next session.
        key_vault {
          purge_soft_delete_on_destroy = true
        }
        log_analytics_workspace {
          permanently_delete_on_destroy = true
        }
        # Everything is managed through Azure Resource Manager, never through
        # a storage data plane the CI identity cannot read.
        storage {
          data_plane_available = false
        }
      }
    }
  EOF
}
