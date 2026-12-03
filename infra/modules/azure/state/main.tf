# Remote state for the Azure units, applied once with a local backend. Like the
# AWS bucket, it survives every session: it costs cents and holds the record.
#
# The azurerm backend locks with a blob lease, so there is no lock table.
# Shared keys are off: Terraform reaches the blobs with Entra ID tokens
# (`use_azuread_auth`), and a role assignment, not a key, grants that access.

data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "state" {
  name     = var.resource_group_name
  location = var.location
}

resource "azurerm_storage_account" "state" {
  #checkov:skip=CKV_AZURE_206:One region is enough for a portfolio project; state can be rebuilt from Git.
  #checkov:skip=CKV_AZURE_59:Terraform runs from a laptop and from GitHub runners whose addresses change; access is by Entra ID role, and shared keys are off.
  #checkov:skip=CKV2_AZURE_33:Same as above; a private endpoint would need a VPN to reach.
  #checkov:skip=CKV2_AZURE_1:Platform-managed keys are enough here; a customer key would need a Key Vault that outlives the account.
  #checkov:skip=CKV_AZURE_33:The account has no queues.
  name                             = var.storage_account_name
  resource_group_name              = azurerm_resource_group.state.name
  location                         = azurerm_resource_group.state.location
  account_kind                     = "StorageV2"
  account_tier                     = "Standard"
  account_replication_type         = "LRS"
  min_tls_version                  = "TLS1_2"
  https_traffic_only_enabled       = true
  allow_nested_items_to_be_public  = false
  shared_access_key_enabled        = false
  default_to_oauth_authentication  = true
  cross_tenant_replication_enabled = false

  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = 30
    }

    container_delete_retention_policy {
      days = 30
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_storage_container" "state" {
  #checkov:skip=CKV2_AZURE_21:Read logging would need a diagnostic setting and a workspace for a single-user state store; versioning keeps the history that matters.
  name                  = var.container_name
  storage_account_id    = azurerm_storage_account.state.id
  container_access_type = "private"

  lifecycle {
    prevent_destroy = true
  }
}

# The counterpart of the S3 bucket's noncurrent-version expiry.
resource "azurerm_storage_management_policy" "state" {
  storage_account_id = azurerm_storage_account.state.id

  rule {
    name    = "expire-old-state-versions"
    enabled = true

    filters {
      blob_types = ["blockBlob"]
    }

    actions {
      version {
        delete_after_days_since_creation = 30
      }
    }
  }
}

# Whoever bootstraps the account may read and write state. Without shared keys,
# being Owner of the subscription is not enough: blob data needs a data role.
resource "azurerm_role_assignment" "state_writer" {
  scope                = azurerm_storage_container.state.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}
