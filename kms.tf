# -----------------------------------------------------------------------------
# etcd encryption at rest — customer-managed key (KMS)
# -----------------------------------------------------------------------------
#
# AKS KMS etcd encryption backed by a dedicated key in the module's Key Vault (purge
# protection is already enabled there, which KMS requires). Only for module-created
# clusters — the key_management_service block lives on azurerm_kubernetes_cluster.main.
#
# Terraform (the deployer) needs Key Vault Crypto Officer to create the key; the cluster's
# control-plane identity needs Key Vault Crypto User to wrap/unwrap the etcd DEK. Key Vault
# RBAC is eventually consistent, so the time_sleeps absorb the ~60s role propagation. The
# Key Vault is public, so key_management_service uses Public network access — a private
# vault would instead require Private access + control-plane connectivity to it.

resource "azurerm_role_assignment" "deployer_kv_crypto_officer" {
  count                = var.cluster.create ? 1 : 0
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Crypto Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "time_sleep" "kv_deployer_crypto_rbac" {
  count           = var.cluster.create ? 1 : 0
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.deployer_kv_crypto_officer]
}

resource "azurerm_key_vault_key" "etcd" {
  count        = var.cluster.create ? 1 : 0
  name         = "aks-etcd-kms"
  key_vault_id = azurerm_key_vault.main.id
  key_type     = "RSA"
  key_size     = 2048
  key_opts     = ["decrypt", "encrypt", "sign", "unwrapKey", "verify", "wrapKey"]
  tags         = var.tags
  depends_on   = [time_sleep.kv_deployer_crypto_rbac]
}

resource "azurerm_role_assignment" "cluster_kv_crypto_user" {
  count                = var.cluster.create ? 1 : 0
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Crypto User"
  principal_id         = azurerm_user_assigned_identity.cluster[0].principal_id
}

resource "time_sleep" "cluster_kv_crypto_rbac" {
  count           = var.cluster.create ? 1 : 0
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.cluster_kv_crypto_user]
}
