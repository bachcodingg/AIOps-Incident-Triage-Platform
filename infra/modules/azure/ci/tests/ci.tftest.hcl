mock_provider "azurerm" {
  mock_data "azurerm_subscription" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000"
    }
  }
}

variables {
  name                = "test"
  resource_group_name = "test-tfstate"
  location            = "germanywestcentral"
  github_repository   = "owner/repo"
  state_container_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test-tfstate/providers/Microsoft.Storage/storageAccounts/testtf/blobServices/default/containers/tfstate"
}

run "only_pull_requests_of_this_repo_can_use_the_identity" {
  command = plan

  assert {
    condition     = azurerm_federated_identity_credential.github.subject == "repo:owner/repo:pull_request"
    error_message = "the credential must be pinned to this repository's pull requests"
  }

  assert {
    condition     = azurerm_federated_identity_credential.github.issuer == "https://token.actions.githubusercontent.com"
    error_message = "only GitHub's issuer may be trusted"
  }
}

run "the_plan_identity_cannot_write" {
  command = plan

  assert {
    condition     = azurerm_role_assignment.state.role_definition_name == "Storage Blob Data Reader"
    error_message = "a plan must not be able to change state"
  }

  assert {
    condition = alltrue([
      for r in azurerm_role_assignment.subscription : !contains(["Owner", "Contributor"], r.role_definition_name)
    ])
    error_message = "the plan identity must not be able to change resources"
  }
}
