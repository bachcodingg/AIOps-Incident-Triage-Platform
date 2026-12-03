# AKS with Entra ID sign-in, workload identity (the counterpart of IRSA) and
# control plane logs that expire. One node pool, on-demand: see the note on
# spot at the node pool below.

data "azurerm_client_config" "current" {}

# --- logs ---------------------------------------------------------------------

# Control plane logs only. Container logs already go to Loki; Container
# Insights would bill per GB for a second copy of them.
resource "azurerm_log_analytics_workspace" "this" {
  name                = var.name
  resource_group_name = var.resource_group_name
  location            = var.location
  sku                 = "PerGB2018"
  retention_in_days   = 30 # the smallest value this SKU accepts
  # A hard cap: an audit log storm stops being ingested instead of being billed.
  daily_quota_gb = var.log_daily_quota_gb
}

# --- control plane identity ----------------------------------------------------

# User-assigned rather than system-assigned, so that it can be granted the
# subnet before the cluster exists. AKS needs it to attach load balancer
# frontends and node NICs to a network it does not own.
resource "azurerm_user_assigned_identity" "control_plane" {
  name                = "${var.name}-control-plane"
  resource_group_name = var.resource_group_name
  location            = var.location
}

resource "azurerm_role_assignment" "control_plane_subnet" {
  scope                = var.subnet_id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.control_plane.principal_id
  principal_type       = "ServicePrincipal"
}

# --- cluster ------------------------------------------------------------------

resource "azurerm_kubernetes_cluster" "this" {
  #checkov:skip=CKV_AZURE_170:The free tier has no uptime SLA, which a cluster that lives for a few hours does not need.
  #checkov:skip=CKV_AZURE_115:kubectl and the GitOps bootstrap run from a laptop; there is no VPN, so the API stays public but allow-listed.
  #checkov:skip=CKV_AZURE_6:Checkov cannot see through the variable; its validation rejects 0.0.0.0/0, and a test proves it.
  #checkov:skip=CKV_AZURE_4:Container Insights would bill per GB for logs Loki already holds; control plane logs go to Log Analytics through the diagnostic setting.
  #checkov:skip=CKV_AZURE_116:Kyverno is the admission controller here (gitops/policies); Azure Policy would be a second one.
  #checkov:skip=CKV_AZURE_117:Platform-managed disk keys; a disk encryption set needs a Key Vault key per session.
  #checkov:skip=CKV_AZURE_227:Encryption at host needs a subscription feature registration; the managed OS disk is already encrypted at rest.
  #checkov:skip=CKV_AZURE_226:Ephemeral OS disks need a VM size with a large enough cache or temp disk; the small sizes used here have neither.
  #checkov:skip=CKV_AZURE_232:One pool for a session cluster; a dedicated system pool would add a node to every session.
  #checkov:skip=CKV_AZURE_172:The Key Vault CSI driver is not used; External Secrets reads the vault (see the iam module).
  name                = var.name
  resource_group_name = var.resource_group_name
  location            = var.location
  dns_prefix          = var.name
  # Named, so that `make aks-verify-destroyed` knows what to look for.
  node_resource_group = "${var.name}-nodes"
  sku_tier            = "Free"

  # null lets AKS pick its default version; the channel then keeps patches current.
  kubernetes_version        = var.kubernetes_version
  automatic_upgrade_channel = "patch"
  node_os_upgrade_channel   = "NodeImage"

  # Sign-in through Entra ID only, authorised by Azure RBAC: the counterpart of
  # EKS access entries. No static admin kubeconfig exists.
  local_account_disabled            = true
  role_based_access_control_enabled = true

  azure_active_directory_role_based_access_control {
    azure_rbac_enabled = true
    tenant_id          = data.azurerm_client_config.current.tenant_id
  }

  api_server_access_profile {
    authorized_ip_ranges = var.authorized_ip_ranges
  }

  # Workload identity: pods exchange their service account token for an Entra
  # ID token through this issuer, as IRSA does on EKS.
  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  image_cleaner_enabled        = true
  image_cleaner_interval_hours = 48

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.control_plane.id]
  }

  # On-demand nodes. AKS taints every spot pool with
  # kubernetes.azure.com/scalesetpriority=spot:NoSchedule and does not let the
  # taint be removed, so every chart in gitops/ would need a toleration. For a
  # port that runs a few hours, two small on-demand nodes cost less than that.
  default_node_pool {
    name                        = "default"
    vm_size                     = var.node_vm_size
    vnet_subnet_id              = var.subnet_id
    os_sku                      = "AzureLinux"
    os_disk_size_gb             = 64
    max_pods                    = 110
    auto_scaling_enabled        = true
    node_count                  = var.node_count
    min_count                   = var.node_count
    max_count                   = var.node_max_count
    temporary_name_for_rotation = "rotation"

    upgrade_settings {
      max_surge = "1"
    }
  }

  # Required since azurerm 5. Manual keeps the node pool below and its cluster
  # autoscaler; Auto would hand node choice to node auto-provisioning (Karpenter).
  node_provisioning_profile {
    mode = "Manual"
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    load_balancer_sku   = "standard"
    outbound_type       = "loadBalancer"
    pod_cidr            = "10.244.0.0/16"
    service_cidr        = "10.0.0.0/16"
    dns_service_ip      = "10.0.0.10"
  }

  # F14 (node loss) removes a node; the scale set, not Terraform, replaces it.
  lifecycle {
    ignore_changes = [default_node_pool[0].node_count]
  }

  depends_on = [azurerm_role_assignment.control_plane_subnet]
}

resource "azurerm_monitor_diagnostic_setting" "control_plane" {
  name                           = "control-plane"
  target_resource_id             = azurerm_kubernetes_cluster.this.id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.this.id
  log_analytics_destination_type = "Dedicated"

  # kube-audit-admin leaves out get and list, which make up most of the volume.
  dynamic "enabled_log" {
    for_each = toset(["kube-apiserver", "kube-audit-admin", "kube-controller-manager", "kube-scheduler", "guard"])

    content {
      category = enabled_log.value
    }
  }
}

# Whoever runs `terraform apply` becomes cluster admin, as
# bootstrap_cluster_creator_admin_permissions does on EKS.
resource "azurerm_role_assignment" "admin" {
  scope                = azurerm_kubernetes_cluster.this.id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = data.azurerm_client_config.current.object_id
}
