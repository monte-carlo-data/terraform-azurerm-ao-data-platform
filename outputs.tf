output "aks_cluster_name" {
  description = "AKS cluster name — use with `az aks get-credentials`."
  value       = local.effective_cluster_name
}

output "aks_cluster_endpoint" {
  description = "AKS API server endpoint; use with aks_cluster_ca_certificate to configure the kubernetes/helm providers."
  value       = local.cluster_endpoint
  sensitive   = true
}

output "aks_cluster_ca_certificate" {
  description = "PEM-encoded cluster CA certificate; use with aks_cluster_endpoint to configure the kubernetes/helm providers."
  value       = local.cluster_ca_certificate
  sensitive   = true
}

output "montecarlo_namespace" {
  description = "Kubernetes namespace where the pipeline components (ClickHouse, OTel Collector, MC Agent) are installed."
  value       = kubernetes_namespace_v1.montecarlo.metadata[0].name
}

output "oidc_issuer_url" {
  description = "AKS OIDC issuer URL (used by Workload Identity federated credentials)."
  value       = local.oidc_issuer_url
}

output "key_vault_uri" {
  description = "URI of the Key Vault holding the ClickHouse credentials."
  value       = azurerm_key_vault.main.vault_uri
}

output "llm_worker_identity_client_id" {
  description = "Client ID of the llm-worker user-assigned managed identity (Workload Identity). Null when charts are not deployed."
  value       = try(azurerm_user_assigned_identity.llm_worker[0].client_id, null)
}

output "clickhouse_admin_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse admin (break-glass) password. Null unless helm.clickhouse.admin.enabled = true."
  value       = try(azurerm_key_vault_secret.clickhouse_admin[0].id, null)
}

output "clickhouse_otel_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse otel user password."
  value       = azurerm_key_vault_secret.clickhouse_otel.id
}

output "clickhouse_schema_owner_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse schema_owner user password."
  value       = azurerm_key_vault_secret.clickhouse_schema_owner.id
}

output "clickhouse_llm_worker_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse llm_worker user password."
  value       = azurerm_key_vault_secret.clickhouse_llm_worker.id
}

output "clickhouse_monte_carlo_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse monte_carlo user password — retrieve and provide to MC during onboarding."
  value       = azurerm_key_vault_secret.clickhouse_monte_carlo.id
}

output "clickhouse_readonly_user_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse readonly_user password. Null when helm.clickhouse.readonly_user is disabled."
  value       = try(azurerm_key_vault_secret.clickhouse_readonly_user[0].id, null)
}

output "clickhouse_node_pools" {
  description = "Dedicated per-zone ClickHouse node pools when active, keyed by pool name (ch<z>) → { zone, vm_size }; null otherwise. Useful for verifying the resolved zones during plan/apply review."
  value = local.clickhouse_node_pool_enabled ? {
    for z in var.clickhouse_zones : "ch${z}" => {
      zone    = z
      vm_size = var.clickhouse_node_pool.vm_size
    }
  } : null
}

output "foundry_account_name" {
  description = "Name of the provisioned Microsoft Foundry (Claude) account — also its custom subdomain and the worker's ANTHROPIC_FOUNDRY_RESOURCE. Null when charts are not deployed."
  value       = try(azapi_resource.foundry[0].name, null)
}

output "foundry_account_id" {
  description = "ARM resource ID of the provisioned Microsoft Foundry account. Null when charts are not deployed."
  value       = try(azapi_resource.foundry[0].id, null)
}

output "foundry_project_name" {
  description = "Name of the Foundry project (portal workspace) created under the account. Null when charts are not deployed."
  value       = try(azapi_resource.foundry_project[0].name, null)
}

output "foundry_project_id" {
  description = "ARM resource ID of the Foundry project — the value a consumer can't reconstruct (e.g. to scope diagnostics/RBAC to the project). Null when charts are not deployed."
  value       = try(azapi_resource.foundry_project[0].id, null)
}
