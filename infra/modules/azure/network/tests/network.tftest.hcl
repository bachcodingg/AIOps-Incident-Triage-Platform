mock_provider "azurerm" {}

variables {
  name     = "test"
  location = "germanywestcentral"
}

run "node_subnet_is_a_slice_of_the_vnet" {
  command = plan

  assert {
    condition     = azurerm_subnet.nodes.address_prefixes[0] == "10.20.0.0/22"
    error_message = "the node subnet must be the first /22 of the network"
  }

  assert {
    condition     = azurerm_subnet.nodes.default_outbound_access_enabled == false
    error_message = "outbound traffic must go through the cluster's load balancer"
  }
}

run "refuses_a_network_too_small_for_the_nodes" {
  command = plan

  variables {
    address_space = "10.20.0.0/24"
  }

  expect_failures = [var.address_space]
}
