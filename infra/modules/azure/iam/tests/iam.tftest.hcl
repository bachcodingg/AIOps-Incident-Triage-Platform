mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000001"
      object_id = "00000000-0000-0000-0000-000000000002"
    }
  }
}

variables {
  name                = "incidentlens"
  name_suffix         = "abc123"
  resource_group_name = "incidentlens"
  location            = "germanywestcentral"
  oidc_issuer_url     = "https://germanywestcentral.oic.prod-aks.azure.com/00000000-0000-0000-0000-000000000000/11111111-1111-1111-1111-111111111111/"
}

run "each_identity_trusts_exactly_one_service_account" {
  command = plan

  assert {
    condition     = azurerm_federated_identity_credential.workload["loki"].subject == "system:serviceaccount:monitoring:loki"
    error_message = "Loki's identity must be bound to Loki's service account only"
  }

  assert {
    condition     = azurerm_federated_identity_credential.workload["external-secrets"].subject == "system:serviceaccount:external-secrets:external-secrets"
    error_message = "External Secrets' identity must be bound to its own service account only"
  }

  assert {
    condition = alltrue([
      for c in azurerm_federated_identity_credential.workload : c.issuer == var.oidc_issuer_url
    ])
    error_message = "only this cluster's issuer may be trusted"
  }
}

run "grants_are_narrow" {
  command = plan

  assert {
    condition     = azurerm_role_assignment.external_secrets.role_definition_name == "Key Vault Secrets User"
    error_message = "External Secrets may read secrets, not manage the vault"
  }

  assert {
    condition = (
      azurerm_role_assignment.secrets_writer.role_definition_name == "Key Vault Secrets Officer"
      && azurerm_role_assignment.secrets_writer.principal_id == data.azurerm_client_config.current.object_id
    )
    error_message = "only whoever runs `make aks` may write secrets"
  }

  assert {
    condition     = !strcontains(lower(azurerm_role_assignment.loki.role_definition_name), "owner")
    error_message = "Loki may write blobs, not change who else can"
  }
}

run "global_names_fit_azure_limits" {
  command = plan

  assert {
    condition     = length(azurerm_key_vault.secrets.name) <= 24
    error_message = "Key Vault names are at most 24 characters"
  }

  assert {
    condition     = can(regex("^[a-z0-9]{3,24}$", azurerm_storage_account.loki.name))
    error_message = "storage account names are 3 to 24 lowercase letters and digits"
  }
}

run "chunks_expire" {
  command = plan

  assert {
    condition     = azurerm_storage_management_policy.loki.rule[0].actions[0].base_blob[0].delete_after_days_since_creation_greater_than == 14
    error_message = "logs must expire so nothing billable accumulates"
  }
}
