variable "name" {
  description = "AKS cluster name, also the prefix of the node resource group."
  type        = string
}

variable "resource_group_name" {
  description = "Resource group of the session (network module)."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "subnet_id" {
  description = "Subnet for the nodes."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes minor version, for example 1.34. null takes the AKS default."
  type        = string
  default     = null
}

variable "authorized_ip_ranges" {
  description = "Addresses allowed to reach the API server. Set this to your own IP."
  type        = list(string)

  validation {
    condition     = length(var.authorized_ip_ranges) > 0 && !contains(var.authorized_ip_ranges, "0.0.0.0/0")
    error_message = "Do not open the Kubernetes API to the whole internet."
  }
}

variable "node_vm_size" {
  description = "VM size of the nodes: 2 vCPUs and 8 GiB, like the t3.large on EKS."
  type        = string
  default     = "Standard_D2as_v5"
}

variable "node_count" {
  description = "Number of nodes, also the autoscaler's minimum."
  type        = number
  default     = 2
}

variable "node_max_count" {
  description = "Upper bound of the autoscaler."
  type        = number
  default     = 3
}

variable "log_daily_quota_gb" {
  description = "Daily ingestion cap of the Log Analytics workspace."
  type        = number
  default     = 0.5
}
