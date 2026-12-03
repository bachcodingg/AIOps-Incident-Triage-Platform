variable "resource_group_name" {
  description = "Resource group that holds the state account. It outlives every session."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "storage_account_name" {
  description = "Globally unique, 3 to 24 lowercase letters and digits."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{3,24}$", var.storage_account_name))
    error_message = "Storage account names are 3 to 24 lowercase letters and digits."
  }
}

variable "container_name" {
  description = "Blob container for the state files."
  type        = string
  default     = "tfstate"
}
