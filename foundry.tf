# -----------------------------------------------------------------------------
# Microsoft Foundry (AIServices) — provisioned Claude backend for eval
# -----------------------------------------------------------------------------
#
# Replaces the old BYO Azure OpenAI (GPT) path: the module now CREATES a dedicated
# Foundry account + project + one deployment per curated Claude model, and grants
# the llm-worker's Workload Identity a scoped, invoke-only custom role on the account
# (inference action only). The worker calls the account's public endpoint and
# authenticates via AKS Workload Identity (Entra only — disableLocalAuth = true, no
# key). All resources are gated on helm.deploy_charts, mirroring the llm_worker
# identity's count.
#
# Network isolation (private endpoint over privatelink.cognitiveservices) is a
# future follow-up; provision-only Foundry uses the public endpoint with Entra auth.

locals {
  # Foundry account name — instance-scoped and overridable. try() keeps this eager
  # local null-safe when helm.llm_worker.foundry is unset (charts-off deploys).
  foundry_account_name = coalesce(
    try(var.helm.llm_worker.foundry.account_name, null),
    "${local.name_prefix}-foundry",
  )

  # Foundry region — defaults to the cluster region, overridable for when Claude on Foundry
  # is offered in a different region than the one hosting the cluster.
  foundry_location = coalesce(
    try(var.helm.llm_worker.foundry.location, null),
    local.effective_location,
  )

  # azapi needs the full ARM id of the parent RG. The module only ever has the RG
  # NAME (local.effective_resource_group_name — a created RG for a new cluster, or the
  # existing cluster's RG), so build the id from it + the subscription. Referencing the
  # effective name preserves the implicit dependency on the created RG.
  foundry_resource_group_id = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/${local.effective_resource_group_name}"
}

# Dedicated Microsoft Foundry (AIServices) account for Claude eval. Entra-only auth
# (disableLocalAuth = true) — the worker authenticates via AKS Workload Identity, no
# key. allowProjectManagement = true marks it a Foundry resource.
resource "azapi_resource" "foundry" {
  count                     = var.helm.deploy_charts ? 1 : 0
  type                      = "Microsoft.CognitiveServices/accounts@2025-06-01"
  name                      = local.foundry_account_name
  parent_id                 = local.foundry_resource_group_id
  location                  = local.foundry_location
  schema_validation_enabled = false
  tags                      = var.tags
  body = {
    kind     = "AIServices"
    sku      = { name = "S0" }
    identity = { type = "SystemAssigned" }
    properties = {
      disableLocalAuth       = true
      allowProjectManagement = true
      customSubDomainName    = local.foundry_account_name
    }
  }
}

resource "azapi_resource" "foundry_project" {
  count                     = var.helm.deploy_charts ? 1 : 0
  type                      = "Microsoft.CognitiveServices/accounts/projects@2025-06-01"
  name                      = "${local.name_prefix}-eval"
  parent_id                 = azapi_resource.foundry[0].id
  location                  = local.foundry_location
  schema_validation_enabled = false
  body = {
    sku        = { name = "S0" }
    identity   = { type = "SystemAssigned" }
    properties = { displayName = "AO eval", description = "Claude LLM-as-judge for Agent Observability evals." }
  }
}

# One deployment per curated Claude model. GlobalStandard = pay-per-token; capacity is
# a TPM ceiling (÷1000). modelProviderData auto-signs the Azure Marketplace offer for
# Anthropic (organizationName/countryCode/industry). It is ONLY honored by the
# 2025-10-01-preview API — the stable 2025-06-01 silently drops it and the RP then
# rejects the deployment with InvalidModelProviderData — so this deployment pins the
# preview version + schema_validation_enabled = false (matches the Azure-Samples/claude kit).
resource "azapi_resource" "claude_deployment" {
  for_each                  = var.helm.deploy_charts ? var.helm.llm_worker.foundry.deployments : {}
  type                      = "Microsoft.CognitiveServices/accounts/deployments@2025-10-01-preview"
  name                      = each.value.name
  parent_id                 = azapi_resource.foundry[0].id
  schema_validation_enabled = false
  body = {
    sku = { name = "GlobalStandard", capacity = coalesce(each.value.capacity, var.helm.llm_worker.foundry.default_capacity) }
    properties = {
      model = merge(
        { format = "Anthropic", name = each.value.name },
        each.value.version == null ? {} : { version = each.value.version },
      )
      modelProviderData = {
        organizationName = var.helm.llm_worker.foundry.organization_name
        countryCode      = var.helm.llm_worker.foundry.country_code
        industry         = var.helm.llm_worker.foundry.industry
      }
      # Default content-safety policy (matches the Azure-Samples/claude kit).
      raiPolicyName = "Microsoft.DefaultV2"
    }
  }

  # Deployment operations serialize server-side on a Cognitive Services account (one at a
  # time); creating the per-family deployments concurrently otherwise 409s with
  # RequestConflict. Back off and retry until the parent account is free.
  retry = {
    error_message_regex = ["RequestConflict", "Another operation is being performed"]
  }

  # Ordering only (not a platform requirement): create the project before the deployments so
  # the account's portal workspace exists the moment its deployments appear.
  depends_on = [azapi_resource.foundry_project]
}

# Least-privilege inference role for the worker's Workload Identity.
resource "azurerm_role_definition" "foundry_inference" {
  count       = var.helm.deploy_charts ? 1 : 0
  name        = "${local.foundry_account_name}-inference"
  scope       = azapi_resource.foundry[0].id
  description = "Native Anthropic-route inference on the Foundry account."

  permissions {
    actions      = []
    data_actions = ["Microsoft.CognitiveServices/accounts/AIServices/providers/action"]
  }

  assignable_scopes = [azapi_resource.foundry[0].id]
}

# A freshly-created custom role definition is not immediately visible to the role-assignment
# API; assigning it too soon fails with RoleDefinitionDoesNotExist. Give the definition time to
# propagate before the assignment references it.
resource "time_sleep" "foundry_role_definition_propagation" {
  count           = var.helm.deploy_charts ? 1 : 0
  create_duration = "30s"
  depends_on      = [azurerm_role_definition.foundry_inference]
}

resource "azurerm_role_assignment" "llm_worker_foundry" {
  count              = var.helm.deploy_charts ? 1 : 0
  scope              = azapi_resource.foundry[0].id
  role_definition_id = azurerm_role_definition.foundry_inference[0].role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.llm_worker[0].principal_id
  depends_on         = [time_sleep.foundry_role_definition_propagation]
}
