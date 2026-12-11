# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
# Both come from build/environment/dns.auto.tfvars.json, written by
# scripts/environment.py tfvars from environments/<env>.json after it has
# validated the file, and from environments/<env>.outputs.json (the VNet).

variable "environment" {
  description = "The DNS part of the validated environments/<name>.json."
  type = object({
    name            = string
    subscription_id = string
    location        = string
    zone            = string # <name>.azure.<domain>: the public and the private zone share it
    vnet_id         = string # the VNet the private zone is linked to, or "" for none
    dns = object({
      resource_group = string # where zones made here go
      public_zone = object({
        create = bool
        id     = string # existing: the zone's resource ID, or "" for none
      })
      private_zone = object({
        create = bool
        id     = string
      })
    })
  })

  validation {
    condition     = !var.environment.dns.private_zone.create || var.environment.vnet_id != ""
    error_message = "dns.private_zone.create needs a network to link the zone to (environment-network.yml's record, or the existing network the file names)."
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
