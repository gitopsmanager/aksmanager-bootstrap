# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
# Both come from build/environment/network.auto.tfvars.json, written by
# scripts/environment.py tfvars from environments/<env>.json after it has
# validated the file.

variable "environment" {
  description = "The network part of the validated environments/<name>.json."
  type = object({
    name            = string
    subscription_id = string
    location        = string
    network = object({
      create         = bool
      resource_group = string # made here: the file's; existing: the VNet's own (for the NAT gateway)
      cidr           = string # made here: the VNet's address space
      subnet_cidr    = string # made here: the node subnet
      vnet_id        = string # existing: the VNet, or "" for none
      subnet_id      = string # existing: the node subnet, or "" for none
    })
    nat = object({
      create = bool
    })
  })

  validation {
    condition     = !var.environment.nat.create || var.environment.network.create || var.environment.network.subnet_id != ""
    error_message = "nat.create needs a network: network.create true, or an existing network.subnet_id."
  }
}

variable "runtime" {
  description = "What the workflow knows: the tenant, and the client's cost tag (setup's pinned.auto.tfvars.json)."
  type = object({
    tenant_id      = string
    cost_tag_name  = string
    cost_tag_value = string
  })
}
