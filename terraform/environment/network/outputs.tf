# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
# What environment-network.yml records in environments/<env>.outputs.json
# (scripts/environment.py record), for environment-dns.yml (the VNet the
# private zone is linked to) and environment-cluster-file.yml (the subnet).

output "network_created" {
  description = "true: the VNet and subnet are this unit's. false: the file's existing network, or none."
  value       = local.create_network
}

output "resource_group" {
  value = var.environment.network.resource_group
}

output "vnet_id" {
  value = local.vnet_id
}

output "subnet_id" {
  description = "The node subnet: clusters/<cluster>.json network.subnet_id."
  value       = local.subnet_id
}

output "subnet_cidr" {
  description = "The node subnet's range when it was made here; empty for an existing one (the cluster create reads it from Azure)."
  value       = local.create_network ? var.environment.network.subnet_cidr : ""
}

output "nat_created" {
  value = local.create_nat
}

output "nat_gateway_id" {
  value = local.create_nat ? azurerm_nat_gateway.this[0].id : ""
}

output "nat_public_ip" {
  description = "The address the nodes' outbound traffic comes from, for allow lists."
  value       = local.create_nat ? azurerm_public_ip.nat[0].ip_address : ""
}
