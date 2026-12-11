# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
# The environment's subscription, signed in with az (ARM_USE_CLI):
# environment-network.yml signs in through workload identity federation as
# id-aksmanager-env-network, its own identity, which setup-pipeline.ps1 (ENVIRONMENTS=1)
# gives the role AKSManagerEnvironmentNetworkOperator on each AKS subscription.
provider "azurerm" {
  features {}
  tenant_id       = var.runtime.tenant_id
  subscription_id = var.environment.subscription_id
  # Registers nothing: setup (ENVIRONMENTS=1) registers Microsoft.Network in
  # every AKS subscription.
  resource_provider_registrations = "none"
}

locals {
  # The tags of everything the cluster create makes (terraform/create-cluster/
  # 1-cluster): managed_by names Terraform, the creator, so the GUI and the
  # agent treat these as another tool's. environment is the environment's
  # name, which is also its zone prefix.
  cost_tag = var.runtime.cost_tag_name == "" ? {} : { (var.runtime.cost_tag_name) = var.runtime.cost_tag_value }
  tags = merge(
    {
      "AKSManager"  = "Managed"
      "deployed_by" = "GitOpsManager"
      "managed_by"  = "Terraform"
      "environment" = var.environment.name
    },
    local.cost_tag,
  )
}
