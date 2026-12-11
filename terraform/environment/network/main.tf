# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
# -----------------------------------------------------------------------------
# One environment's network: what bootstrap-create-cluster.yml needs to exist
# before it can make a cluster (clusters/<cluster>.json network.subnet_id).
# Each piece is made only when the environment file switches it on:
#
#   network.create   vnet-<env>, with the node subnet snet-aks. The cluster
#                    create puts the nodes there and gives Traefik the
#                    subnet's address with the last octet 100
#   nat.create       natgw-<env> with one static public IP (pip-natgw-<env>),
#                    associated with the node subnet: made here, or the
#                    existing one the file names
#
# Off, nothing is made and the outputs carry the existing network the file
# names (or nothing), so environment-dns.yml and environment-cluster-file.yml
# read one record either way.
#
# The resource group is made by the workflow before this unit when it is
# missing, as the cluster create makes its own, so it is never in this state
# and no destroy can delete it.
#
# Nothing here is protected from destroy: environment-network.yml's destroy
# is this unit's teardown. Its apply refuses a plan that deletes or replaces
# anything (scripts/plan_guard.py) unless the run is forced.
# -----------------------------------------------------------------------------

locals {
  create_network = var.environment.network.create
  create_nat     = var.environment.nat.create

  vnet_id   = local.create_network ? azurerm_virtual_network.this[0].id : var.environment.network.vnet_id
  subnet_id = local.create_network ? azurerm_subnet.nodes[0].id : var.environment.network.subnet_id
}

# --------------------------------------------------------------------- network
resource "azurerm_virtual_network" "this" {
  count               = local.create_network ? 1 : 0
  name                = "vnet-${var.environment.name}"
  location            = var.environment.location
  resource_group_name = var.environment.network.resource_group
  address_space       = [var.environment.network.cidr]
  tags                = local.tags
}

resource "azurerm_subnet" "nodes" {
  count                = local.create_network ? 1 : 0
  name                 = "snet-aks"
  resource_group_name  = var.environment.network.resource_group
  virtual_network_name = azurerm_virtual_network.this[0].name
  address_prefixes     = [var.environment.network.subnet_cidr]
}

# ------------------------------------------------------------------------- NAT
resource "azurerm_public_ip" "nat" {
  count               = local.create_nat ? 1 : 0
  name                = "pip-natgw-${var.environment.name}"
  location            = var.environment.location
  resource_group_name = var.environment.network.resource_group
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
}

resource "azurerm_nat_gateway" "this" {
  count               = local.create_nat ? 1 : 0
  name                = "natgw-${var.environment.name}"
  location            = var.environment.location
  resource_group_name = var.environment.network.resource_group
  sku_name            = "Standard"
  tags                = local.tags
}

resource "azurerm_nat_gateway_public_ip_association" "this" {
  count                = local.create_nat ? 1 : 0
  nat_gateway_id       = azurerm_nat_gateway.this[0].id
  public_ip_address_id = azurerm_public_ip.nat[0].id
}

resource "azurerm_subnet_nat_gateway_association" "nodes" {
  count          = local.create_nat ? 1 : 0
  subnet_id      = local.subnet_id
  nat_gateway_id = azurerm_nat_gateway.this[0].id

  # Outbound through the gateway only once it has its address.
  depends_on = [azurerm_nat_gateway_public_ip_association.this]
}
