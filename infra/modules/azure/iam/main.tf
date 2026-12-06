# Workload identities, the counterpart of the IRSA roles on EKS. Each federated
# credential names exactly one Kubernetes service account, so a pod elsewhere in
# the cluster cannot get the identity's token. Each grant is scoped to one
# vault or one container, not to the resource group.
#
# `make aks` hands Loki's identity, account and container to the root
# Application (gitops/apps/values.yaml, logStorage), and External Secrets' identity
# and vault with them (secretStore). The remediator has no cloud identity: the
# live loop runs beside the cluster with the operator's credentials
# (docs/design.md, section 13).

data "azurerm_client_config" "current" {}

locals {
  service_accounts = {
    external-secrets = { namespace = "external-secrets", service_account = "external-secrets" }
    loki             = { namespace = "monitoring", service_account = "loki" }
  }

  # Key Vault and storage account names are global, hence the suffix.
  key_vault_name    = "${var.name}-${var.name_suffix}"
  loki_account_name = "${replace(var.name, "-", "")}loki${var.name_suffix}"
}

resource "azurerm_user_assigned_identity" "workload" {
  for_each = local.service_accounts

  name                = "${var.name}-${each.key}"
  resource_group_name = var.resource_group_name
  location            = var.location
}

resource "azurerm_federated_identity_credential" "workload" {
  for_each = local.service_accounts

  name                      = "kubernetes"
  user_assigned_identity_id = azurerm_user_assigned_identity.workload[each.key].id
  issuer                    = var.oidc_issuer_url
  subject                   = "system:serviceaccount:${each.value.namespace}:${each.value.service_account}"
  audience                  = ["api://AzureADTokenExchange"]
}

# --- secrets ------------------------------------------------------------------

# tflint-ignore: azurerm_resources_missing_prevent_destroy # session resource, `make aks-destroy` must remove it
resource "azurerm_key_vault" "secrets" {
  #checkov:skip=CKV_AZURE_110:A session vault; purge protection would block its name for 90 days after every destroy.
  #checkov:skip=CKV_AZURE_42:Same as above: soft delete stays on, purge protection does not.
  #checkov:skip=CKV_AZURE_109:Pods reach the vault from the cluster's outbound IP, which changes every session; access is by RBAC, not network.
  #checkov:skip=CKV_AZURE_189:Same as above.
  #checkov:skip=CKV2_AZURE_32:A private endpoint and DNS zone per session cost more than the vault holds.
  name                       = local.key_vault_name
  resource_group_name        = var.resource_group_name
  location                   = var.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  soft_delete_retention_days = 7
  purge_protection_enabled   = false
}

resource "azurerm_role_assignment" "external_secrets" {
  scope                = azurerm_key_vault.secrets.id
  role_definition_name = "Key Vault Secrets User" # read secret values, nothing else
  principal_id         = azurerm_user_assigned_identity.workload["external-secrets"].principal_id
  principal_type       = "ServicePrincipal"
}

# scripts/store-secrets.sh writes the values as whoever runs `make aks`, so they
# are never in the state. The vault's creator cannot do that without this role.
resource "azurerm_role_assignment" "secrets_writer" {
  scope                = azurerm_key_vault.secrets.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# --- Loki chunks --------------------------------------------------------------

# tflint-ignore: azurerm_resources_missing_prevent_destroy # session resource, `make aks-destroy` must remove it
resource "azurerm_storage_account" "loki" {
  #checkov:skip=CKV_AZURE_206:Logs are disposable; no copy in a second zone or region.
  #checkov:skip=CKV_AZURE_59:Pods reach the account from the cluster's outbound IP, which changes every session; access is by Entra ID role, and shared keys are off.
  #checkov:skip=CKV2_AZURE_33:A private endpoint and DNS zone per session cost more than the logs are worth.
  #checkov:skip=CKV2_AZURE_1:Platform-managed keys are enough for synthetic workload logs.
  #checkov:skip=CKV2_AZURE_38:Chunks are immutable and expire; soft delete would only keep deleted data around.
  #checkov:skip=CKV_AZURE_33:The account has no queues.
  name                             = local.loki_account_name
  resource_group_name              = var.resource_group_name
  location                         = var.location
  account_kind                     = "StorageV2"
  account_tier                     = "Standard"
  account_replication_type         = "LRS"
  min_tls_version                  = "TLS1_2"
  https_traffic_only_enabled       = true
  allow_nested_items_to_be_public  = false
  shared_access_key_enabled        = false
  default_to_oauth_authentication  = true
  cross_tenant_replication_enabled = false
}

# tflint-ignore: azurerm_resources_missing_prevent_destroy # session resource, `make aks-destroy` must remove it
resource "azurerm_storage_container" "loki" {
  #checkov:skip=CKV2_AZURE_21:No access logging on a log store used for a few hours.
  name                  = "chunks"
  storage_account_id    = azurerm_storage_account.loki.id
  container_access_type = "private"
}

resource "azurerm_storage_management_policy" "loki" {
  storage_account_id = azurerm_storage_account.loki.id

  rule {
    name    = "expire-chunks"
    enabled = true

    filters {
      blob_types = ["blockBlob"]
    }

    actions {
      base_blob {
        delete_after_days_since_creation_greater_than = var.loki_retention_days
      }
    }
  }
}

resource "azurerm_role_assignment" "loki" {
  scope                = azurerm_storage_container.loki.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.workload["loki"].principal_id
  principal_type       = "ServicePrincipal"
}
