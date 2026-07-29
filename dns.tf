# -----------------------------------------------------------------------------
# DNS + certificates
# -----------------------------------------------------------------------------
#
# external-dns publishes the otel/clickhouse hostnames into an existing Azure DNS
# zone (the module references it; it does not create or delegate the zone). The
# zone is opt-in via var.dns_zone — when null, DNS records are managed
# out-of-band (e.g. the internal sandbox uses Azure LB DNS labels instead).
#
# CERTIFICATES: the Gateway (the only serving path, active whenever charts deploy)
# terminates publicly-trusted Let's Encrypt TLS, and its DNS-01 solver needs cert-manager
# to write TXT records in the zone — granted below, scoped to the zone, same as external-dns.
# cert-manager separately self-signs the in-cluster backend TLS CA for the Gateway
# re-encrypt hop, but that needs no Azure DNS access.

locals {
  effective_dns_zone_resource_group_name = coalesce(var.dns_zone_resource_group_name, local.effective_resource_group_name)
}

data "azurerm_dns_zone" "main" {
  count               = var.dns_zone != null ? 1 : 0
  name                = var.dns_zone
  resource_group_name = local.effective_dns_zone_resource_group_name
}

# external-dns → Azure DNS (DNS Zone Contributor, scoped to the zone). Replaces
# the AWS external-dns Route53 IRSA role. Gated on a DNS zone being supplied and
# external-dns being installed.
resource "azurerm_role_assignment" "external_dns" {
  count                = local.workload_identity_external_dns_enabled ? 1 : 0
  scope                = data.azurerm_dns_zone.main[0].id
  role_definition_name = "DNS Zone Contributor"
  principal_id         = azurerm_user_assigned_identity.external_dns[0].principal_id
}

# cert-manager → Azure DNS (DNS Zone Contributor, scoped to the zone) for the Gateway's
# Let's Encrypt DNS-01 challenge. Gated on Gateway mode AND a zone being supplied. Mirrors
# the external_dns gate.
resource "azurerm_role_assignment" "cert_manager_dns" {
  count                = local.workload_identity_cert_manager_enabled && var.dns_zone != null ? 1 : 0
  scope                = data.azurerm_dns_zone.main[0].id
  role_definition_name = "DNS Zone Contributor"
  principal_id         = azurerm_user_assigned_identity.cert_manager[0].principal_id
}
