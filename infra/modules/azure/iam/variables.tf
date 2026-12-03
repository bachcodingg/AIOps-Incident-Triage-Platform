variable "name" {
  description = "Prefix for resource names."
  type        = string
}

variable "name_suffix" {
  description = "Makes the global names (Key Vault, storage account) unique. Six lowercase letters or digits."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{6}$", var.name_suffix))
    error_message = "Use six lowercase letters or digits."
  }
}

variable "resource_group_name" {
  description = "Resource group of the session (network module)."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "oidc_issuer_url" {
  description = "The cluster's OIDC issuer, trusted by every federated credential."
  type        = string
}

variable "loki_retention_days" {
  description = "Age at which Loki chunks are deleted."
  type        = number
  default     = 14
}
