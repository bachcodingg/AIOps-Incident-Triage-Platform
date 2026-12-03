mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000001"
      object_id = "00000000-0000-0000-0000-000000000002"
    }
  }
}

variables {
  name                 = "test"
  resource_group_name  = "test"
  location             = "germanywestcentral"
  subnet_id            = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.Network/virtualNetworks/test/subnets/nodes"
  authorized_ip_ranges = ["203.0.113.10/32"]
}

run "sign_in_is_entra_id_only" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.this.local_account_disabled
    error_message = "a static admin kubeconfig must not exist"
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.azure_active_directory_role_based_access_control[0].azure_rbac_enabled
    error_message = "authorisation must come from Azure RBAC role assignments"
  }

  assert {
    condition     = azurerm_role_assignment.admin.role_definition_name == "Azure Kubernetes Service RBAC Cluster Admin"
    error_message = "without this assignment nobody can use the cluster"
  }
}

run "api_is_restricted" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.this.api_server_access_profile[0].authorized_ip_ranges == toset(["203.0.113.10/32"])
    error_message = "API access must be limited to the given ranges"
  }
}

run "refuses_an_api_open_to_the_internet" {
  command = plan

  variables {
    authorized_ip_ranges = ["0.0.0.0/0"]
  }

  expect_failures = [var.authorized_ip_ranges]
}

run "pods_can_use_workload_identity" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.this.oidc_issuer_enabled && azurerm_kubernetes_cluster.this.workload_identity_enabled
    error_message = "the iam module's federated credentials need the issuer and the webhook"
  }
}

run "control_plane_may_join_the_subnet" {
  command = plan

  assert {
    condition     = azurerm_role_assignment.control_plane_subnet.scope == var.subnet_id
    error_message = "the grant must be on the node subnet, not wider"
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.identity[0].type == "UserAssigned"
    error_message = "a system-assigned identity cannot be granted the subnet before the cluster exists"
  }
}

run "logs_are_capped_and_expire" {
  command = plan

  assert {
    condition     = azurerm_log_analytics_workspace.this.retention_in_days == 30
    error_message = "logs must expire so nothing billable accumulates"
  }

  assert {
    condition     = azurerm_log_analytics_workspace.this.daily_quota_gb == 0.5
    error_message = "ingestion must be capped"
  }
}

run "everything_kubernetes_creates_lands_in_a_known_group" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.this.node_resource_group == "test-nodes"
    error_message = "make aks-verify-destroyed checks for this exact group"
  }
}
