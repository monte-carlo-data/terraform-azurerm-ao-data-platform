locals {
  # Base name for module-created resources. Uses the configured cluster name
  # (not the resolved AKS name, which doesn't exist until the cluster is created).
  name_prefix = var.cluster.name

  # Resource group + location for everything the module creates. For a new
  # cluster the module owns the RG; for an existing cluster it deploys into the
  # cluster's RG. Location is always var.location (must match the existing
  # cluster's region when create = false).
  effective_resource_group_name = var.cluster.create ? azurerm_resource_group.main[0].name : var.cluster.existing_resource_group_name
  effective_location            = var.location

  # Networking: created VNet/subnet vs. caller-supplied. The cluster + both node
  # pools share the AKS subnet (existing_subnet_ids[0]).
  effective_vnet_id   = var.networking.create_vnet ? azurerm_virtual_network.main[0].id : var.networking.existing_vnet_id
  effective_subnet_id = var.networking.create_vnet ? azurerm_subnet.aks[0].id : try(var.networking.existing_subnet_ids[0], null)
}

data "azurerm_client_config" "current" {}

# Resource group — created only for a new cluster; an existing cluster's RG is
# referenced by name (var.cluster.existing_resource_group_name).
resource "azurerm_resource_group" "main" {
  count    = var.cluster.create ? 1 : 0
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}
