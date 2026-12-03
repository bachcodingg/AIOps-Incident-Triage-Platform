variable "name" {
  description = "Name of the resource group and the virtual network."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "address_space" {
  description = "Virtual network range. It must not overlap the cluster's pod and service ranges."
  type        = string
  default     = "10.20.0.0/16"

  validation {
    condition     = can(cidrhost(var.address_space, 0)) && tonumber(split("/", var.address_space)[1]) <= 16
    error_message = "Use a /16 or larger, so that the /22 node subnet fits."
  }
}
