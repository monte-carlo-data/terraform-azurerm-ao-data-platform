# -----------------------------------------------------------------------------
# Workload Identity — the AWS module's IRSA equivalent
# -----------------------------------------------------------------------------
#
# Each consumer gets a user-assigned managed identity + a federated credential
# binding it to the pod's Kubernetes ServiceAccount (via the cluster's OIDC
# issuer). Role assignments grant each identity the minimum access it needs.
#
# Consumers that exist on AWS but NOT here, by design:
#   - opentelemetry-collector: its AWS IRSA role only served the awss3 receiver,
#     which is omitted on Azure (OTLP-push-only) — the collector needs no cloud
#     identity.
#   - ebs-csi / aws-load-balancer-controller: Azure's Disk CSI driver is a managed
#     AKS add-on (uses the kubelet identity) and load balancing is native — no
#     separate identity.
#
# cert-manager gets a cloud identity ONLY when charts deploy (Gateway mode), for the
# Let's Encrypt DNS-01 solver. When charts aren't deployed there's no Gateway and no
# identity, so the cert-manager identity below is count-gated off. (cert-manager also
# self-signs the in-cluster backend TLS CA for the Gateway re-encrypt hop — that needs no
# cloud access and is unrelated to this identity.)

locals {
  # ServiceAccount the chart runs the pipeline under. Defined here as the single
  # source of truth; the namespace resource (kubernetes.tf) is named from it.
  montecarlo_namespace = "montecarlo"

  # Managed Gateway API terminating publicly-trusted TLS (Let's Encrypt) on an INTERNAL
  # load balancer ("publicly-trusted" = the cert chain, not network exposure). The Gateway
  # is the only serving path: active whenever charts deploy (dns_zone is then required — the
  # DNS-01 solver needs the zone — enforced by a precondition in ao_data_platform.tf).
  gateway_enabled = var.helm.deploy_charts

  workload_identity_eso_enabled          = var.helm.install_external_secrets_operator
  workload_identity_external_dns_enabled = var.dns_zone != null && var.helm.install_external_dns
  workload_identity_llm_worker_enabled   = var.helm.deploy_charts
  # cert-manager only needs Azure DNS access for the Gateway's Let's Encrypt DNS-01
  # solver; when charts (and thus the Gateway) aren't deployed it has no cloud identity.
  workload_identity_cert_manager_enabled = local.gateway_enabled

  federated_credential_audience = ["api://AzureADTokenExchange"]
}

# --- External Secrets Operator → Key Vault (role assignment in secrets.tf) ---

resource "azurerm_user_assigned_identity" "external_secrets" {
  count               = local.workload_identity_eso_enabled ? 1 : 0
  name                = "${local.name_prefix}-external-secrets"
  resource_group_name = local.effective_resource_group_name
  location            = local.effective_location
  tags                = var.tags
}

resource "azurerm_federated_identity_credential" "external_secrets" {
  count                     = local.workload_identity_eso_enabled ? 1 : 0
  name                      = "${local.name_prefix}-external-secrets"
  user_assigned_identity_id = azurerm_user_assigned_identity.external_secrets[0].id
  audience                  = local.federated_credential_audience
  issuer                    = local.oidc_issuer_url
  subject                   = "system:serviceaccount:external-secrets:external-secrets"
}

# --- external-dns → Azure DNS (role assignment in dns.tf) ---

resource "azurerm_user_assigned_identity" "external_dns" {
  count               = local.workload_identity_external_dns_enabled ? 1 : 0
  name                = "${local.name_prefix}-external-dns"
  resource_group_name = local.effective_resource_group_name
  location            = local.effective_location
  tags                = var.tags
}

resource "azurerm_federated_identity_credential" "external_dns" {
  count                     = local.workload_identity_external_dns_enabled ? 1 : 0
  name                      = "${local.name_prefix}-external-dns"
  user_assigned_identity_id = azurerm_user_assigned_identity.external_dns[0].id
  audience                  = local.federated_credential_audience
  issuer                    = local.oidc_issuer_url
  subject                   = "system:serviceaccount:external-dns:external-dns"
}

# --- cert-manager → Azure DNS (Let's Encrypt DNS-01, Gateway mode only) ---
# Role assignment (DNS Zone Contributor) in dns.tf. The federated credential binds
# cert-manager's controller ServiceAccount; the ClusterIssuer's azureDNS solver uses
# this identity's client ID (passed through the chart's gateway values).

resource "azurerm_user_assigned_identity" "cert_manager" {
  count               = local.workload_identity_cert_manager_enabled ? 1 : 0
  name                = "${local.name_prefix}-cert-manager"
  resource_group_name = local.effective_resource_group_name
  location            = local.effective_location
  tags                = var.tags
}

resource "azurerm_federated_identity_credential" "cert_manager" {
  count                     = local.workload_identity_cert_manager_enabled ? 1 : 0
  name                      = "${local.name_prefix}-cert-manager"
  user_assigned_identity_id = azurerm_user_assigned_identity.cert_manager[0].id
  audience                  = local.federated_credential_audience
  issuer                    = local.oidc_issuer_url
  subject                   = "system:serviceaccount:cert-manager:cert-manager"
}

# --- llm-worker → Microsoft Foundry (Claude) ---

resource "azurerm_user_assigned_identity" "llm_worker" {
  count               = local.workload_identity_llm_worker_enabled ? 1 : 0
  name                = "${local.name_prefix}-llm-worker"
  resource_group_name = local.effective_resource_group_name
  location            = local.effective_location
  tags                = var.tags
}

resource "azurerm_federated_identity_credential" "llm_worker" {
  count                     = local.workload_identity_llm_worker_enabled ? 1 : 0
  name                      = "${local.name_prefix}-llm-worker"
  user_assigned_identity_id = azurerm_user_assigned_identity.llm_worker[0].id
  audience                  = local.federated_credential_audience
  issuer                    = local.oidc_issuer_url
  subject                   = "system:serviceaccount:${local.montecarlo_namespace}:llm-worker"
}

# The module-provisioned Foundry account + the worker's role grant on it live in
# foundry.tf (azapi_resource.foundry + azurerm_role_assignment.llm_worker_foundry).

# -----------------------------------------------------------------------------
# RBAC propagation barrier
# -----------------------------------------------------------------------------
#
# Azure role assignments are eventually consistent (~60s) — unlike AWS IAM. The
# Helm releases that depend on these grants (ESO reading Key Vault, the worker
# calling Microsoft Foundry) wait on this barrier so they don't reconcile before the
# grant is live. All ESO Key Vault grants must be listed: the always-on users
# (otel, schema_owner, llm_worker, monte_carlo) plus the gated ones (admin,
# readonly) — a missing entry lets that user's ExternalSecret race its grant and
# 403 on a fresh apply (with wait_for_jobs = true that fails the apply, not self-heals).
resource "time_sleep" "rbac_propagation" {
  create_duration = "60s"

  depends_on = [
    azurerm_role_assignment.llm_worker_foundry,
    azurerm_role_assignment.eso_otel,
    azurerm_role_assignment.eso_schema_owner,
    azurerm_role_assignment.eso_llm_worker,
    azurerm_role_assignment.eso_monte_carlo,
    azurerm_role_assignment.eso_admin,
    azurerm_role_assignment.eso_readonly,
    azurerm_role_assignment.external_dns,
    azurerm_role_assignment.cert_manager_dns,
  ]
}
