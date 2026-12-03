# Keyless Azure access for the `terraform plan` pull request comment, the
# counterpart of the GitHub OIDC role on AWS. GitHub's token is exchanged for
# an Entra ID token of this managed identity: no client secret is stored.
# The identity can read the subscription and the state blobs. It cannot apply.

data "azurerm_subscription" "current" {}

resource "azurerm_user_assigned_identity" "plan" {
  name                = "${var.name}-github-plan"
  resource_group_name = var.resource_group_name
  location            = var.location
}

resource "azurerm_federated_identity_credential" "github" {
  name                      = "pull-requests"
  user_assigned_identity_id = azurerm_user_assigned_identity.plan.id
  issuer                    = "https://token.actions.githubusercontent.com"
  subject                   = "repo:${var.github_repository}:pull_request"
  audience                  = ["api://AzureADTokenExchange"]
}

locals {
  subscription_roles = toset([
    "Reader",
    # Terraform reads the cluster's user kubeconfig while refreshing it. With
    # local accounts disabled that file holds no credentials, and Kubernetes
    # access still needs an RBAC role this identity does not have.
    "Azure Kubernetes Service Cluster User Role",
  ])
}

resource "azurerm_role_assignment" "subscription" {
  for_each = local.subscription_roles

  scope                = data.azurerm_subscription.current.id
  role_definition_name = each.key
  principal_id         = azurerm_user_assigned_identity.plan.principal_id
  principal_type       = "ServicePrincipal"
}

# The plan runs with -lock=false, so reading the blobs is enough.
resource "azurerm_role_assignment" "state" {
  scope                = var.state_container_id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_user_assigned_identity.plan.principal_id
  principal_type       = "ServicePrincipal"
}
