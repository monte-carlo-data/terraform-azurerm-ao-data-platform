# -----------------------------------------------------------------------------
# ClickHouse credentials — Key Vault (replaces AWS Secrets Manager + KMS)
# -----------------------------------------------------------------------------

locals {
  clickhouse_readonly_user_enabled = try(var.helm.clickhouse.readonly_user.enabled, false)
  clickhouse_admin_enabled         = try(var.helm.clickhouse.admin.enabled, false)

  # Key-Vault-safe secret names (alphanumeric + dash only — no slash paths, which
  # Secrets Manager allowed but Key Vault rejects). The chart's ExternalSecret
  # remoteRef keys (release task) reference these same names.
  kv_secret_name_admin        = "clickhouse-admin"
  kv_secret_name_otel         = "clickhouse-otel"
  kv_secret_name_schema_owner = "clickhouse-schema-owner"
  kv_secret_name_llm_worker   = "clickhouse-llm-worker"
  kv_secret_name_monte_carlo  = "clickhouse-monte-carlo"
  kv_secret_name_readonly     = "clickhouse-readonly-user"

  # Caller-supplied password wins; otherwise the generated one. readonly only
  # when the user is enabled.
  clickhouse_admin_password = local.clickhouse_admin_enabled ? (
    var.clickhouse_passwords.admin != null ? var.clickhouse_passwords.admin : random_password.clickhouse_admin[0].result
  ) : null
  clickhouse_otel_password         = var.clickhouse_passwords.otel != null ? var.clickhouse_passwords.otel : random_password.clickhouse_otel[0].result
  clickhouse_schema_owner_password = var.clickhouse_passwords.schema_owner != null ? var.clickhouse_passwords.schema_owner : random_password.clickhouse_schema_owner[0].result
  clickhouse_llm_worker_password   = var.clickhouse_passwords.llm_worker != null ? var.clickhouse_passwords.llm_worker : random_password.clickhouse_llm_worker[0].result
  clickhouse_monte_carlo_password  = var.clickhouse_passwords.monte_carlo != null ? var.clickhouse_passwords.monte_carlo : random_password.clickhouse_monte_carlo[0].result
  clickhouse_readonly_user_password = local.clickhouse_readonly_user_enabled ? (
    var.clickhouse_passwords.readonly_user != null ? var.clickhouse_passwords.readonly_user : random_password.clickhouse_readonly_user[0].result
  ) : null
}

# Generated only for users the caller didn't supply a password for. nonsensitive()
# is load-bearing — count cannot derive from a sensitive value, and
# clickhouse_passwords is sensitive.
resource "random_password" "clickhouse_admin" {
  count   = local.clickhouse_admin_enabled && nonsensitive(var.clickhouse_passwords.admin == null) ? 1 : 0
  length  = 32
  special = false
}

resource "random_password" "clickhouse_otel" {
  count   = nonsensitive(var.clickhouse_passwords.otel == null) ? 1 : 0
  length  = 32
  special = false
}

resource "random_password" "clickhouse_schema_owner" {
  count   = nonsensitive(var.clickhouse_passwords.schema_owner == null) ? 1 : 0
  length  = 32
  special = false
}

resource "random_password" "clickhouse_llm_worker" {
  count   = nonsensitive(var.clickhouse_passwords.llm_worker == null) ? 1 : 0
  length  = 32
  special = false
}

resource "random_password" "clickhouse_monte_carlo" {
  count   = nonsensitive(var.clickhouse_passwords.monte_carlo == null) ? 1 : 0
  length  = 32
  special = false
}

resource "random_password" "clickhouse_readonly_user" {
  count   = local.clickhouse_readonly_user_enabled && nonsensitive(var.clickhouse_passwords.readonly_user == null) ? 1 : 0
  length  = 32
  special = false
}

# Globally-unique Key Vault name (≤ 24 chars, alphanumeric + dash, starts with a
# letter). A random suffix avoids collisions across deployments.
resource "random_string" "kv_suffix" {
  length  = 16
  special = false
  upper   = false
  numeric = true
}

resource "azurerm_key_vault" "main" {
  name                = "aokv${random_string.kv_suffix.result}"
  location            = local.effective_location
  resource_group_name = local.effective_resource_group_name
  tenant_id           = data.azurerm_client_config.current.tenant_id
  sku_name            = "standard"

  # RBAC data-plane auth (not access policies); ESO reads via Workload Identity.
  rbac_authorization_enabled = true

  # Generated secrets are recoverable — terraform destroy soft-deletes rather than
  # hard-deletes (see SECURITY.md). Purge protection is irreversible once on.
  purge_protection_enabled   = true
  soft_delete_retention_days = 7

  tags = var.tags
}

# Under RBAC auth the identity running Terraform needs Secrets Officer to write
# secrets; the time_sleep absorbs the ~60s role-propagation delay before the
# secret writes below.
resource "azurerm_role_assignment" "deployer_kv_officer" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "time_sleep" "kv_deployer_rbac" {
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.deployer_kv_officer]
}

resource "azurerm_key_vault_secret" "clickhouse_admin" {
  count        = local.clickhouse_admin_enabled ? 1 : 0
  name         = local.kv_secret_name_admin
  value        = local.clickhouse_admin_password
  key_vault_id = azurerm_key_vault.main.id
  tags         = var.tags
  depends_on   = [time_sleep.kv_deployer_rbac]
}

resource "azurerm_key_vault_secret" "clickhouse_otel" {
  name         = local.kv_secret_name_otel
  value        = local.clickhouse_otel_password
  key_vault_id = azurerm_key_vault.main.id
  tags         = var.tags
  depends_on   = [time_sleep.kv_deployer_rbac]
}

resource "azurerm_key_vault_secret" "clickhouse_schema_owner" {
  name         = local.kv_secret_name_schema_owner
  value        = local.clickhouse_schema_owner_password
  key_vault_id = azurerm_key_vault.main.id
  tags         = var.tags
  depends_on   = [time_sleep.kv_deployer_rbac]
}

resource "azurerm_key_vault_secret" "clickhouse_llm_worker" {
  name         = local.kv_secret_name_llm_worker
  value        = local.clickhouse_llm_worker_password
  key_vault_id = azurerm_key_vault.main.id
  tags         = var.tags
  depends_on   = [time_sleep.kv_deployer_rbac]
}

resource "azurerm_key_vault_secret" "clickhouse_monte_carlo" {
  name         = local.kv_secret_name_monte_carlo
  value        = local.clickhouse_monte_carlo_password
  key_vault_id = azurerm_key_vault.main.id
  tags         = var.tags
  depends_on   = [time_sleep.kv_deployer_rbac]
}

resource "azurerm_key_vault_secret" "clickhouse_readonly_user" {
  count        = local.clickhouse_readonly_user_enabled ? 1 : 0
  name         = local.kv_secret_name_readonly
  value        = local.clickhouse_readonly_user_password
  key_vault_id = azurerm_key_vault.main.id
  tags         = var.tags
  depends_on   = [time_sleep.kv_deployer_rbac]
}

# ESO reads only the secrets it syncs into the cluster — scoped per-secret, not
# whole-vault (least privilege). The ao-data-platform chart syncs the otel, schema_owner,
# llm_worker, and monte_carlo users always, plus readonly-user and admin when enabled.
resource "azurerm_role_assignment" "eso_admin" {
  count                = local.workload_identity_eso_enabled && local.clickhouse_admin_enabled ? 1 : 0
  scope                = azurerm_key_vault_secret.clickhouse_admin[0].resource_versionless_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.external_secrets[0].principal_id
}

resource "azurerm_role_assignment" "eso_otel" {
  count                = local.workload_identity_eso_enabled ? 1 : 0
  scope                = azurerm_key_vault_secret.clickhouse_otel.resource_versionless_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.external_secrets[0].principal_id
}

resource "azurerm_role_assignment" "eso_schema_owner" {
  count                = local.workload_identity_eso_enabled ? 1 : 0
  scope                = azurerm_key_vault_secret.clickhouse_schema_owner.resource_versionless_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.external_secrets[0].principal_id
}

resource "azurerm_role_assignment" "eso_llm_worker" {
  count                = local.workload_identity_eso_enabled ? 1 : 0
  scope                = azurerm_key_vault_secret.clickhouse_llm_worker.resource_versionless_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.external_secrets[0].principal_id
}

resource "azurerm_role_assignment" "eso_monte_carlo" {
  count                = local.workload_identity_eso_enabled ? 1 : 0
  scope                = azurerm_key_vault_secret.clickhouse_monte_carlo.resource_versionless_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.external_secrets[0].principal_id
}

resource "azurerm_role_assignment" "eso_readonly" {
  count                = local.workload_identity_eso_enabled && local.clickhouse_readonly_user_enabled ? 1 : 0
  scope                = azurerm_key_vault_secret.clickhouse_readonly_user[0].resource_versionless_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.external_secrets[0].principal_id
}
