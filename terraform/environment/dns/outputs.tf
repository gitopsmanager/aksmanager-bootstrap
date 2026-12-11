# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
# What environment-dns.yml records in environments/<env>.outputs.json
# (scripts/environment.py record) and lists in hosted-zones.json.

output "zone" {
  value = var.environment.zone
}

output "resource_group" {
  value = var.environment.dns.resource_group
}

output "public_zone_created" {
  description = "true: the public zone is this unit's. false: the file's existing zone, or none."
  value       = local.create_public
}

output "public_zone_id" {
  value = local.create_public ? azurerm_dns_zone.public[0].id : var.environment.dns.public_zone.id
}

output "public_zone_name_servers" {
  description = "To add as an NS record for the zone at the registrar or in the parent zone, by hand. Empty for a zone not made here."
  value       = local.create_public ? tolist(azurerm_dns_zone.public[0].name_servers) : []
}

output "private_zone_created" {
  value = local.create_private
}

output "private_zone_id" {
  value = local.create_private ? azurerm_private_dns_zone.private[0].id : var.environment.dns.private_zone.id
}

output "private_zone_vnet_link_id" {
  value = local.create_private ? azurerm_private_dns_zone_virtual_network_link.network[0].id : ""
}
