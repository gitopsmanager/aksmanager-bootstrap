# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
# -----------------------------------------------------------------------------
# One environment's DNS zones: a public and a private zone of the same name,
# <env>.azure.<domain>, as the README's "DNS is yours to provide" asks of a
# client who brings their own. Each is made only when the environment file
# switches it on:
#
#   dns.public_zone.create    the public zone. Its name servers (an output,
#                             printed by the workflow) must be added at the
#                             registrar or the parent zone by hand: until
#                             then nothing resolves and no certificate can be
#                             issued
#   dns.private_zone.create   the private zone, linked to the environment's
#                             VNet (no auto-registration: external-dns writes
#                             the records)
#
# Off, nothing is made and the outputs carry the existing zone the file names
# (or nothing). An existing private zone is never linked here: it is yours.
#
# No identities and no role assignments, on purpose. In this repo they are
# made elsewhere, and making them here too would give this run's identity
# roleAssignments/write:
#   - the certificate job's DNS-01 role (AKSManagerCertManager) on the public
#     zone: setup-pipeline.ps1 step 7, or the Let's Encrypt workflow's grant
#     step with ZONE_GRANTS=1, for every zone in hosted-zones.json -- where
#     environment-dns.yml lists this one
#   - external-dns's identity and its DNS Zone Contributor / Private DNS Zone
#     Contributor: per cluster, at the cluster create (the ASO identity's
#     platform grant on the zone, found by name) or through
#     bootstrap-cluster-identities.yml (terraform/cluster-identities)
#
# The resource group is made by the workflow before this unit when it is
# missing, so it is never in this state and no destroy can delete it.
#
# Nothing here is protected from destroy: environment-dns.yml's destroy is
# this unit's teardown, and it refuses while a zone still holds records other
# than its own NS and SOA, or a clusters/*.json still names the zone.
# -----------------------------------------------------------------------------

locals {
  create_public  = var.environment.dns.public_zone.create
  create_private = var.environment.dns.private_zone.create
}

resource "azurerm_dns_zone" "public" {
  count               = local.create_public ? 1 : 0
  name                = var.environment.zone
  resource_group_name = var.environment.dns.resource_group
  tags                = local.tags
}

resource "azurerm_private_dns_zone" "private" {
  count               = local.create_private ? 1 : 0
  name                = var.environment.zone
  resource_group_name = var.environment.dns.resource_group
  tags                = local.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "network" {
  count                 = local.create_private ? 1 : 0
  name                  = "link-${var.environment.name}"
  resource_group_name   = var.environment.dns.resource_group
  private_dns_zone_name = azurerm_private_dns_zone.private[0].name
  virtual_network_id    = var.environment.vnet_id
  registration_enabled  = false
  tags                  = local.tags
}
