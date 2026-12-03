mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000001"
      object_id = "00000000-0000-0000-0000-000000000002"
    }
  }
}

variables {
  resource_group_name  = "test-tfstate"
  location             = "germanywestcentral"
  storage_account_name = "testtfabc123"
}

run "state_is_private_and_keyless" {
  command = plan

  assert {
    condition     = azurerm_storage_account.state.shared_access_key_enabled == false
    error_message = "state access must go through Entra ID, not an account key"
  }

  assert {
    condition     = azurerm_storage_account.state.allow_nested_items_to_be_public == false
    error_message = "no blob in the state account may be public"
  }

  assert {
    condition     = azurerm_storage_container.state.container_access_type == "private"
    error_message = "the state container must be private"
  }

  assert {
    condition     = azurerm_storage_account.state.min_tls_version == "TLS1_2"
    error_message = "old TLS versions must be refused"
  }
}

run "old_versions_are_kept_then_expire" {
  command = plan

  assert {
    condition     = azurerm_storage_account.state.blob_properties[0].versioning_enabled
    error_message = "versioning is what makes a bad apply recoverable"
  }

  assert {
    condition     = azurerm_storage_management_policy.state.rule[0].actions[0].version[0].delete_after_days_since_creation == 30
    error_message = "old versions must expire, or they accumulate forever"
  }
}

run "refuses_an_invalid_account_name" {
  command = plan

  variables {
    storage_account_name = "Incident-Lens"
  }

  expect_failures = [var.storage_account_name]
}
