variable "name" {
  description = "Prefix for resource names."
  type        = string
}

variable "resource_group_name" {
  description = "Long-lived resource group for the identity (the state group)."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "github_repository" {
  description = "owner/name of the repository allowed to use the plan identity."
  type        = string
}

variable "state_container_id" {
  description = "Terraform state container."
  type        = string
}
