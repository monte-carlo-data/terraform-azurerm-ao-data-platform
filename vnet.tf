# -----------------------------------------------------------------------------
# VNet + subnets (conditional — created only when networking.create_vnet = true)
# -----------------------------------------------------------------------------
#
# One subnet for the AKS node pools. BYO-VNet deployments (create_vnet = false)
# supply it via networking.existing_subnet_ids[0].

resource "azurerm_virtual_network" "main" {
  count               = var.networking.create_vnet ? 1 : 0
  name                = "${local.name_prefix}-vnet"
  address_space       = var.networking.vnet_address_space
  location            = local.effective_location
  resource_group_name = local.effective_resource_group_name
  tags                = var.tags
}

resource "azurerm_subnet" "aks" {
  count                = var.networking.create_vnet ? 1 : 0
  name                 = "${local.name_prefix}-aks-subnet"
  resource_group_name  = local.effective_resource_group_name
  virtual_network_name = azurerm_virtual_network.main[0].name
  address_prefixes     = [var.networking.subnet_prefixes[0]]
}

# -----------------------------------------------------------------------------
# NAT gateway — deterministic AKS egress
# -----------------------------------------------------------------------------
#
# Gives the cluster a stable egress IP and avoids SNAT port exhaustion. The AKS
# cluster sets network_profile.outbound_type = "userAssignedNATGateway" to route
# egress through it (see aks.tf). Created only with the module-managed VNet;
# BYO-VNet deployments arrange their own egress.

resource "azurerm_public_ip" "nat" {
  count               = var.networking.create_vnet ? 1 : 0
  name                = "${local.name_prefix}-nat-pip"
  location            = local.effective_location
  resource_group_name = local.effective_resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_nat_gateway" "main" {
  count               = var.networking.create_vnet ? 1 : 0
  name                = "${local.name_prefix}-nat"
  location            = local.effective_location
  resource_group_name = local.effective_resource_group_name
  sku_name            = "Standard"
  tags                = var.tags
}

resource "azurerm_nat_gateway_public_ip_association" "main" {
  count                = var.networking.create_vnet ? 1 : 0
  nat_gateway_id       = azurerm_nat_gateway.main[0].id
  public_ip_address_id = azurerm_public_ip.nat[0].id
}

resource "azurerm_subnet_nat_gateway_association" "aks" {
  count          = var.networking.create_vnet ? 1 : 0
  subnet_id      = azurerm_subnet.aks[0].id
  nat_gateway_id = azurerm_nat_gateway.main[0].id
}

# -----------------------------------------------------------------------------
# Load-balancer source-range restriction — enforced at the Gateway's LB, not here
# -----------------------------------------------------------------------------
#
# DECISION: the source-range restriction is applied on the managed Gateway's shared
# internal load balancer via gateway.allowed_source_ranges, rendered as the
# `azure-allowed-ip-ranges` annotation on the Gateway (spec.infrastructure.annotations,
# wired into the chart values), NOT a module-managed subnet NSG. Azure programs the
# AKS-managed load-balancer NSG rules from that annotation automatically and scopes them to
# the LB's own frontends — so the restriction is LB-scoped and can't over-block sibling
# traffic on the subnet. A subnet-level NSG here would be coarser (subnet-wide) and would
# risk conflicting with the AKS-managed rules. Hence: no NSG resource in this module for
# source ranges.
