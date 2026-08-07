// Validation tests for the terraform-azurerm-ao-data-platform module.
//
// Scope: variable-level rejection paths plus mocked-provider plan coverage. Variable
// validations fire before any provider data sources are read (no real Azure calls);
// resource-level and full-graph plan runs use mock_provider so the resource graph plans
// without a live cluster. `expect_failures` targets either a `var.<name>` (validation) or a
// resource address (precondition).
//
// Coverage map:
//   MOCK-TESTABLE HERE (variable validations):
//     - cluster: existing_cluster_name/existing_resource_group_name guard,
//       name/existing_cluster_name shell-inert charset, main_node_pool_size range,
//       main_node_pool_max_size range + max >= min cross-field, api_server_authorized_ip_ranges
//       CIDR validity, private-cluster vs authorized-ranges mutual exclusion
//     - location charset; networking BYO guards + subnet_prefixes min-length (create_vnet);
//       gateway.allowed_source_ranges CIDR validity; clickhouse_storage_class K8s-name charset;
//       storage_class_clickhouse_premiumv2 iops/throughput bounds; helm chart_registry /
//       chart_version required + oci:// prefix
//     - zoned topology: clickhouse_zones/keeper_zones dedup, keeper odd-voter-count,
//       clickhouse_replica_count floor
//   RESOURCE-LEVEL (asserted against planned resources, not just var rejection):
//     - clickhouse_passwords suppress/generate the random_password
//     - admin (break-glass) enable/disable: KV secret, eso_admin grant, and the chart
//       helm_clickhouse_admin_block all appear/disappear together
//     - per-zone ClickHouse + Keeper node pools (one per zone) for a module-created cluster
//   FULL-GRAPH PLAN (mock_provider, deploy_charts = true):
//     - positive: module-created cluster + zoned topology (per-zone CH/Keeper pools) + domains
//       plans cleanly, dns-zone-gated cert_manager_dns grant present (guards the 1.1 crash)
//   HELM-RELEASE PRECONDITIONS (full-graph plan, expect_failures on the release):
//     - created cluster requires both zone lists; clickhouse_replica_count <= zone count; zones
//       require cluster.create = true (BYO rejects zones); dns_zone/domains required; BYO cluster
//       without the Gateway/app-routing add-ons fails the ingressProfile-readiness check (1.2)
//   NOT YET COVERED HERE:
//     - var.tags propagation (resource tasks)
//     - managed-identity / federated-credential naming (Identity task)
//   REQUIRE APPLY (not mock-testable):
//     - Workload-Identity federated-credential binding actually authenticating
//     - region/zone support for the chosen CH VM SKU (data-source + real API)
//     - the app-routing add-on propagating Gateway spec.infrastructure.annotations to the LB
//     - the helm-release-after-node-pools depends_on ordering edge: dependency-graph edges
//       aren't assertable in terraform test; the full-graph plan runs only prove the new
//       depends_on introduces no cycle
//
// Requires Terraform >= 1.7 for mock_provider. The module itself stays at
// required_version >= 1.3; these .tftest.hcl files are dev-only.

# data.azurerm_client_config.current is read to populate the cluster's managed-AAD
# tenant_id; the azurerm provider validates that field is a real UUID, so the mock's
# synthetic value must be a valid UUID or the cluster resource fails to plan on any
# run where var.cluster is valid (i.e. a non-cluster variable is the one under test).
mock_provider "azurerm" {
  override_data {
    target = data.azurerm_client_config.current
    values = {
      client_id       = "00000000-0000-0000-0000-000000000000"
      tenant_id       = "00000000-0000-0000-0000-000000000000"
      subscription_id = "00000000-0000-0000-0000-000000000000"
      object_id       = "00000000-0000-0000-0000-000000000000"
    }
  }

  # create = false runs read the existing cluster; the locals index
  # kube_config[0] and read oidc_issuer_url, which the mock returns empty/blank
  # without this override (crashing kube_config[0]). cluster_ca_certificate is
  # base64decode'd, so the value must be valid base64 ("dGVzdC1jYQ==" = "test-ca").
  override_data {
    target = data.azurerm_kubernetes_cluster.existing[0]
    values = {
      # azapi validates resource_id starts with '/', so the mocked cluster id must be a
      # well-formed ARM path (the BYO-cluster ingressProfile read in aks.tf uses it).
      id              = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/byo-rg/providers/Microsoft.ContainerService/managedClusters/byo-cluster"
      oidc_issuer_url = "https://oidc.example.com/test"
      kube_config = [{
        host                   = "https://test.example.com:443"
        cluster_ca_certificate = "dGVzdC1jYQ=="
      }]
    }
  }

  # create = true runs now evaluate the cluster outputs (endpoint/CA), which index
  # main[0].kube_config[0]; populate it so those runs don't crash on an empty list.
  override_resource {
    target = azurerm_kubernetes_cluster.main[0]
    values = {
      oidc_issuer_url = "https://oidc.example.com/test"
      kube_config = [{
        host                   = "https://test.example.com:443"
        cluster_ca_certificate = "dGVzdC1jYQ=="
      }]
    }
  }
}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "random" {}
mock_provider "null" {}
mock_provider "time" {}
mock_provider "azapi" {}

# Minimal valid baseline reused by every run unless overridden.
variables {
  location              = "eastus"
  otel_collector_domain = "otel.example.com"
  clickhouse_domain     = "clickhouse.example.com"

  helm = {
    deploy_charts = false
  }

  cluster = {
    create = true
    name   = "test-cluster"
  }

  networking = {
    create_vnet = true
  }
}

# --- cluster.main_node_pool_size range ---

run "main_pool_size_zero_rejected" {
  command = plan
  variables {
    cluster = {
      create              = true
      name                = "test-cluster"
      main_node_pool_size = 0
    }
  }
  expect_failures = [var.cluster]
}

run "main_pool_size_eleven_rejected" {
  command = plan
  variables {
    cluster = {
      create              = true
      name                = "test-cluster"
      main_node_pool_size = 11
    }
  }
  expect_failures = [var.cluster]
}

# Inclusive-boundary acceptance: a plan with no expect_failures proves 1 and 10 pass
# the range validation, so an off-by-one in the bound (e.g. > instead of >=) is caught.
run "main_pool_size_one_accepted" {
  command = plan
  variables {
    cluster = {
      create              = true
      name                = "test-cluster"
      main_node_pool_size = 1
    }
  }
}

run "main_pool_size_ten_accepted" {
  command = plan
  variables {
    cluster = {
      create              = true
      name                = "test-cluster"
      main_node_pool_size = 10
    }
  }
}

# --- existing-cluster guards (create = false) ---

run "existing_cluster_name_required_when_not_creating" {
  command = plan
  variables {
    cluster = {
      create = false
      name   = "ignored-when-not-creating"
    }
  }
  expect_failures = [var.cluster]
}

run "existing_resource_group_required_when_not_creating" {
  command = plan
  variables {
    cluster = {
      create                = false
      existing_cluster_name = "test-cluster"
    }
  }
  expect_failures = [var.cluster]
}

# --- shell-inert charset guards (interpolated into az aks get-credentials) ---

run "cluster_name_with_quote_rejected" {
  command = plan
  variables {
    cluster = {
      create = true
      name   = "bad'name"
    }
  }
  expect_failures = [var.cluster]
}

run "existing_cluster_name_with_quote_rejected" {
  command = plan
  variables {
    cluster = {
      create                       = false
      existing_cluster_name        = "bad'name"
      existing_resource_group_name = "test-rg"
    }
  }
  expect_failures = [var.cluster]
}

run "location_with_bad_char_rejected" {
  command = plan
  variables {
    location = "east us'; touch /tmp/pwned"
  }
  expect_failures = [var.location]
}

run "resource_group_name_with_bad_char_rejected" {
  command = plan
  variables {
    resource_group_name = "bad'name"
  }
  expect_failures = [var.resource_group_name]
}

run "existing_resource_group_name_with_bad_char_rejected" {
  command = plan
  variables {
    cluster = {
      create                       = false
      existing_cluster_name        = "test-cluster"
      existing_resource_group_name = "bad'name"
    }
  }
  expect_failures = [var.cluster]
}

# --- AKS API access ---

run "authorized_ip_range_invalid_cidr_rejected" {
  command = plan
  variables {
    cluster = {
      create                          = true
      name                            = "test-cluster"
      api_server_authorized_ip_ranges = ["not-a-cidr"]
    }
  }
  expect_failures = [var.cluster]
}

run "private_cluster_with_authorized_ranges_rejected" {
  command = plan
  variables {
    cluster = {
      create                          = true
      name                            = "test-cluster"
      private_cluster_enabled         = true
      api_server_authorized_ip_ranges = ["203.0.113.0/24"]
    }
  }
  expect_failures = [var.cluster]
}

# --- networking BYO guards (create_vnet = false) ---

run "existing_vnet_id_required_when_not_creating" {
  command = plan
  variables {
    networking = {
      create_vnet = false
    }
  }
  expect_failures = [var.networking]
}

run "existing_subnet_required_when_not_creating" {
  command = plan
  variables {
    networking = {
      create_vnet      = false
      existing_vnet_id = "/subscriptions/x/resourceGroups/rg/providers/Microsoft.Network/virtualNetworks/vnet"
    }
  }
  expect_failures = [var.networking]
}

# create_vnet = true needs at least the AKS subnet (subnet_prefixes[0]); an empty list must fail.
run "subnet_prefixes_required_when_creating" {
  command = plan
  variables {
    networking = {
      create_vnet     = true
      subnet_prefixes = []
    }
  }
  expect_failures = [var.networking]
}

# --- load-balancer allowed-source-range CIDR validity ---

run "gateway_allowed_source_range_invalid_cidr_rejected" {
  command = plan
  variables {
    gateway = { allowed_source_ranges = ["10.0.0.0/16", "not-a-cidr"] }
  }
  expect_failures = [var.gateway]
}

# --- clickhouse_storage_class K8s-name validity ---

run "storage_class_invalid_name_rejected" {
  command = plan
  variables {
    clickhouse_storage_class = "Bad_Name"
  }
  expect_failures = [var.clickhouse_storage_class]
}

# The name regex is start/end-anchored to alphanumerics — a leading hyphen must be
# rejected even though every interior character is otherwise valid.
run "storage_class_leading_hyphen_rejected" {
  command = plan
  variables {
    clickhouse_storage_class = "-bad-name"
  }
  expect_failures = [var.clickhouse_storage_class]
}

# --- helm chart registry / version guards ---

run "chart_registry_required_when_deploying" {
  command = plan
  variables {
    helm = {
      deploy_charts = true
      chart_version = "1.5.0"
    }
  }
  expect_failures = [var.helm]
}

run "chart_registry_https_rejected" {
  command = plan
  variables {
    helm = {
      deploy_charts  = true
      chart_registry = "https://registry-1.docker.io/montecarlodata"
      chart_version  = "1.5.0"
    }
  }
  expect_failures = [var.helm]
}

# Absolute local path is accepted (vendored / pre-publish chart testing). Validated at
# the variable level, so a charts-off plan exercises it without pulling a chart.
run "chart_registry_local_path_accepted" {
  command = plan
  variables {
    helm = {
      deploy_charts  = false
      chart_registry = "/Users/example/helm-ao-data-platform/charts"
    }
  }
}

run "chart_version_required_when_deploying" {
  command = plan
  variables {
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
    }
  }
  expect_failures = [var.helm]
}

# --- clickhouse_passwords gate the generated random_password ---
#
# random_password.clickhouse_* are count-gated on whether the caller supplied
# that password (count = nonsensitive(... == null)); readonly additionally on
# readonly_user.enabled. These pin both directions. create = false keeps the
# cluster resource out of the plan; readonly_user.enabled = true exercises the
# compound gate.

run "clickhouse_passwords_omitted_generate_random" {
  command = plan
  variables {
    cluster = {
      create                       = false
      existing_cluster_name        = "test-cluster"
      existing_resource_group_name = "test-rg"
    }
    helm = {
      deploy_charts = false
      clickhouse = {
        readonly_user = { enabled = true }
        admin         = { enabled = true }
      }
    }
  }
  assert {
    condition     = length(random_password.clickhouse_admin) == 1
    error_message = "clickhouse_admin password must be generated when admin is enabled and clickhouse_passwords.admin is null."
  }
  assert {
    condition     = length(random_password.clickhouse_otel) == 1
    error_message = "clickhouse_otel password must be generated when clickhouse_passwords.otel is null."
  }
  assert {
    condition     = length(random_password.clickhouse_schema_owner) == 1
    error_message = "clickhouse_schema_owner password must be generated when clickhouse_passwords.schema_owner is null."
  }
  assert {
    condition     = length(random_password.clickhouse_llm_worker) == 1
    error_message = "clickhouse_llm_worker password must be generated when clickhouse_passwords.llm_worker is null."
  }
  assert {
    condition     = length(random_password.clickhouse_monte_carlo) == 1
    error_message = "clickhouse_monte_carlo password must be generated when clickhouse_passwords.monte_carlo is null."
  }
  assert {
    condition     = length(random_password.clickhouse_readonly_user) == 1
    error_message = "clickhouse_readonly_user password must be generated when readonly_user is enabled and its password is null."
  }
}

run "clickhouse_passwords_supplied_suppress_random" {
  command = plan
  variables {
    cluster = {
      create                       = false
      existing_cluster_name        = "test-cluster"
      existing_resource_group_name = "test-rg"
    }
    helm = {
      deploy_charts = false
      clickhouse = {
        readonly_user = { enabled = true }
      }
    }
    clickhouse_passwords = {
      admin         = "supplied-admin"
      otel          = "supplied-otel"
      schema_owner  = "supplied-so"
      llm_worker    = "supplied-lw"
      monte_carlo   = "supplied-mc"
      readonly_user = "supplied-ro"
    }
  }
  assert {
    condition     = length(random_password.clickhouse_admin) == 0
    error_message = "clickhouse_admin password must NOT be generated when supplied."
  }
  assert {
    condition     = length(random_password.clickhouse_otel) == 0
    error_message = "clickhouse_otel password must NOT be generated when supplied."
  }
  assert {
    condition     = length(random_password.clickhouse_schema_owner) == 0
    error_message = "clickhouse_schema_owner password must NOT be generated when supplied."
  }
  assert {
    condition     = length(random_password.clickhouse_llm_worker) == 0
    error_message = "clickhouse_llm_worker password must NOT be generated when supplied."
  }
  assert {
    condition     = length(random_password.clickhouse_monte_carlo) == 0
    error_message = "clickhouse_monte_carlo password must NOT be generated when supplied."
  }
  assert {
    condition     = length(random_password.clickhouse_readonly_user) == 0
    error_message = "clickhouse_readonly_user password must NOT be generated when supplied."
  }
}

# The readonly_user password is gated on readonly_user.enabled (compound with the
# password-null check). With readonly_user left unset (disabled by default), no
# password resource should plan — even though the other three still generate.
run "readonly_user_disabled_suppresses_password" {
  command = plan
  variables {
    cluster = {
      create                       = false
      existing_cluster_name        = "test-cluster"
      existing_resource_group_name = "test-rg"
    }
    helm = {
      deploy_charts = false
    }
  }
  assert {
    condition     = length(random_password.clickhouse_readonly_user) == 0
    error_message = "clickhouse_readonly_user password must NOT be generated when readonly_user is disabled."
  }
  assert {
    condition     = length(random_password.clickhouse_otel) == 1
    error_message = "always-on user passwords (e.g. otel) should still generate on the readonly-disabled path."
  }
}

# The admin (break-glass) user is opt-in via helm.clickhouse.admin.enabled (default false):
# neither its password nor its Key Vault secret is planned unless enabled.
run "admin_disabled_by_default_suppresses_secret" {
  command = plan
  variables {
    cluster = {
      create                       = false
      existing_cluster_name        = "test-cluster"
      existing_resource_group_name = "test-rg"
    }
    helm = {
      deploy_charts = false
    }
  }
  assert {
    condition     = length(random_password.clickhouse_admin) == 0
    error_message = "clickhouse_admin password must NOT be generated when admin is disabled (default)."
  }
  assert {
    condition     = length(azurerm_key_vault_secret.clickhouse_admin) == 0
    error_message = "clickhouse_admin Key Vault secret must NOT be created when admin is disabled (default)."
  }
  assert {
    condition     = length(azurerm_role_assignment.eso_admin) == 0
    error_message = "eso_admin Key Vault grant must NOT be created when admin is disabled (default)."
  }
  assert {
    condition     = !can(local.helm_clickhouse_admin_block.admin)
    error_message = "helm_clickhouse_admin_block must be empty (no admin chart block) when admin is disabled (default)."
  }
}

run "admin_enabled_creates_secret" {
  command = plan
  variables {
    cluster = {
      create                       = false
      existing_cluster_name        = "test-cluster"
      existing_resource_group_name = "test-rg"
    }
    helm = {
      deploy_charts = false
      clickhouse    = { admin = { enabled = true } }
    }
  }
  assert {
    condition     = length(random_password.clickhouse_admin) == 1
    error_message = "clickhouse_admin password must be generated when admin is enabled."
  }
  assert {
    condition     = length(azurerm_key_vault_secret.clickhouse_admin) == 1
    error_message = "clickhouse_admin Key Vault secret must be created when admin is enabled."
  }
  assert {
    condition     = length(azurerm_role_assignment.eso_admin) == 1
    error_message = "eso_admin Key Vault grant must be created when admin is enabled (so ESO can sync the admin password)."
  }
  assert {
    condition     = local.helm_clickhouse_admin_block.admin.enabled == true
    error_message = "helm_clickhouse_admin_block must enable the chart admin user when admin is enabled."
  }
  assert {
    condition     = local.helm_clickhouse_admin_block.admin.externalSecret.remoteRef.key == "clickhouse-admin"
    error_message = "admin chart block must point the ExternalSecret at the clickhouse-admin Key Vault secret."
  }
}

# --- main_node_pool_max_size boundary + max >= min cross-field ---

run "node_pool_max_size_above_range_rejected" {
  command = plan
  variables {
    cluster = { main_node_pool_max_size = 101 }
    helm    = { deploy_charts = false }
  }
  expect_failures = [var.cluster]
}

run "node_pool_max_below_min_rejected" {
  command = plan
  variables {
    cluster = { main_node_pool_size = 5, main_node_pool_max_size = 3 }
    helm    = { deploy_charts = false }
  }
  expect_failures = [var.cluster]
}

# --- storage_class_clickhouse_premiumv2 iops/throughput bounds (PremiumV2 limits) ---

run "storage_premiumv2_iops_below_min_rejected" {
  command = plan
  variables {
    storage_class_clickhouse_premiumv2 = { iops = 2999 }
    helm                               = { deploy_charts = false }
  }
  expect_failures = [var.storage_class_clickhouse_premiumv2]
}

run "storage_premiumv2_iops_above_max_rejected" {
  command = plan
  variables {
    storage_class_clickhouse_premiumv2 = { iops = 80001 }
    helm                               = { deploy_charts = false }
  }
  expect_failures = [var.storage_class_clickhouse_premiumv2]
}

run "storage_premiumv2_throughput_above_max_rejected" {
  command = plan
  variables {
    storage_class_clickhouse_premiumv2 = { throughput = 1201 }
    helm                               = { deploy_charts = false }
  }
  expect_failures = [var.storage_class_clickhouse_premiumv2]
}

# --- deploy_charts = true plan coverage (the gap that let the cert_manager_dns crash + the
# unsatisfiable existing-cluster precondition through: no prior test planned with charts on).
# These exercise the full resource graph under mocked providers.

# Positive: a module-created cluster with a zone + domains plans cleanly, and the
# dns-zone-gated cert_manager_dns grant is present (would have caught the 1.1 crash).
run "deploy_charts_gateway_plans" {
  command = plan
  variables {
    location              = "eastus"
    resource_group_name   = "ao-test-rg"
    cluster               = { create = true }
    dns_zone              = "ao.example.com"
    clickhouse_domain     = "clickhouse.ao.example.com"
    otel_collector_domain = "otel.ao.example.com"
    # A created cluster runs the zoned topology; a single zone + RF=1 is the low-cost floor.
    clickhouse_zones = ["1"]
    keeper_zones     = ["1"]
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "2.2.0"
      # foundry is required when deploy_charts = true (module provisions the Claude backend).
      llm_worker = { foundry = { organization_name = "Monte Carlo" } }
    }
  }
  override_data {
    target = data.azurerm_dns_zone.main[0]
    values = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/ao-test-rg/providers/Microsoft.Network/dnszones/ao.example.com"
    }
  }
  assert {
    condition     = length(helm_release.ao_data_platform) == 1
    error_message = "ao-data-platform release must plan when deploy_charts = true with a cluster + dns_zone + domains."
  }
  assert {
    condition     = length(azurerm_role_assignment.cert_manager_dns) == 1
    error_message = "cert_manager_dns grant must plan when deploy_charts = true and dns_zone is set."
  }
  # The provisioned Foundry backend: account + custom inference role + grant + one deployment
  # per default Claude model.
  assert {
    condition     = length(azapi_resource.foundry) == 1 && length(azurerm_role_definition.foundry_inference) == 1 && length(azurerm_role_assignment.llm_worker_foundry) == 1
    error_message = "Foundry account, the custom inference role, and the worker's grant must plan when deploy_charts = true."
  }
  # The inference role must grant the native Anthropic-route dataAction
  assert {
    condition     = contains(azurerm_role_definition.foundry_inference[0].permissions[0].data_actions, "Microsoft.CognitiveServices/accounts/AIServices/providers/action")
    error_message = "the Foundry inference role must grant Microsoft.CognitiveServices/accounts/AIServices/providers/action (the native /anthropic/ route)."
  }
  # ...and no control-plane actions.
  assert {
    condition     = length(azurerm_role_definition.foundry_inference[0].permissions[0].actions) == 0
    error_message = "the Foundry inference role must grant no control-plane actions."
  }
  assert {
    condition     = length(azapi_resource.claude_deployment) == 3
    error_message = "The default haiku/sonnet/opus Claude deployments must plan when deploy_charts = true."
  }
}

# Negative: deploy_charts = true with dns_zone unset must fail the helm_release precondition
# cleanly (not crash on the cert_manager_dns scope — the 1.1 regression guard).
run "deploy_charts_requires_dns_zone" {
  command = plan
  variables {
    location            = "eastus"
    resource_group_name = "ao-test-rg"
    cluster             = { create = true }
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "2.2.0"
      llm_worker     = { foundry = { organization_name = "Monte Carlo" } }
    }
  }
  expect_failures = [helm_release.ao_data_platform]
}

# Negative: Gateway mode on a BYO cluster whose ingressProfile lacks the add-ons must fail
# the existing-cluster readiness precondition (the 1.2 regression guard).
run "existing_cluster_without_gateway_addons_rejected" {
  command = plan
  variables {
    location            = "eastus"
    resource_group_name = "ao-test-rg"
    cluster = {
      create                       = false
      existing_cluster_name        = "byo-cluster"
      existing_resource_group_name = "byo-rg"
    }
    dns_zone              = "ao.example.com"
    clickhouse_domain     = "clickhouse.ao.example.com"
    otel_collector_domain = "otel.ao.example.com"
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "2.2.0"
      llm_worker     = { foundry = { organization_name = "Monte Carlo" } }
    }
  }
  override_data {
    target = data.azurerm_dns_zone.main[0]
    values = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/ao-test-rg/providers/Microsoft.Network/dnszones/ao.example.com"
    }
  }
  # ingressProfile without gatewayAPI/appRoutingIstio → existing_cluster_gateway_ready = false.
  override_data {
    target = data.azapi_resource.existing_cluster_ingress[0]
    values = {
      output = { properties = { ingressProfile = {} } }
    }
  }
  expect_failures = [helm_release.ao_data_platform]
}

# deploy_charts = true without a foundry block must fail the var.helm validation: the module
# provisions the Foundry (Claude) eval backend and needs foundry.organization_name.
run "deploy_charts_without_foundry_rejected" {
  command = plan
  variables {
    location              = "eastus"
    resource_group_name   = "ao-test-rg"
    cluster               = { create = true }
    dns_zone              = "ao.example.com"
    clickhouse_domain     = "clickhouse.ao.example.com"
    otel_collector_domain = "otel.ao.example.com"
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "2.2.0"
      # no llm_worker.foundry → validation must reject.
    }
  }
  expect_failures = [var.helm]
}

# --- HA ClickHouse variable validations (dedup / odd-length / replica floor) ---

run "clickhouse_zones_duplicate_rejected" {
  command = plan
  variables {
    clickhouse_zones = ["1", "1"]
  }
  expect_failures = [var.clickhouse_zones]
}

run "keeper_zones_duplicate_rejected" {
  command = plan
  variables {
    # Odd length so the odd-voter-count rule can't confound the dedup check being tested.
    keeper_zones = ["1", "1", "2"]
  }
  expect_failures = [var.keeper_zones]
}

# Keeper quorum needs an odd voter count — an even-length list must be rejected.
run "keeper_zones_even_length_rejected" {
  command = plan
  variables {
    keeper_zones = ["1", "2"]
  }
  expect_failures = [var.keeper_zones]
}

run "clickhouse_replica_count_zero_rejected" {
  command = plan
  variables {
    clickhouse_replica_count = 0
  }
  expect_failures = [var.clickhouse_replica_count]
}

# --- HA helm_release preconditions (replica-vs-zones ceiling, cluster.create requirement) ---

# replica count above the number of per-zone pools (here: no zones → ceiling 1) must fail the
# helm_release precondition, not plan a cluster that can't place the extra replica.
run "replica_count_exceeds_zones_rejected" {
  command = plan
  variables {
    location              = "eastus"
    resource_group_name   = "ao-test-rg"
    cluster               = { create = true }
    dns_zone              = "ao.example.com"
    clickhouse_domain     = "clickhouse.ao.example.com"
    otel_collector_domain = "otel.ao.example.com"
    # Non-empty zones so the zones-required precondition passes and only the replica ceiling
    # can fail: replica_count 2 > length(clickhouse_zones) 1.
    clickhouse_zones         = ["1"]
    keeper_zones             = ["1"]
    clickhouse_replica_count = 2
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "4.0.0"
      llm_worker     = { foundry = { organization_name = "Monte Carlo" } }
    }
  }
  override_data {
    target = data.azurerm_dns_zone.main[0]
    values = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/ao-test-rg/providers/Microsoft.Network/dnszones/ao.example.com"
    }
  }
  expect_failures = [helm_release.ao_data_platform]
}

# A module-created cluster must run the zoned topology: cluster.create = true with charts on and
# an empty zone list must fail the helm_release precondition rather than plan a single-node layout
# (which no longer exists for created clusters).
#
# clickhouse_zones is set to ["1"] (not left empty) so the replica-ceiling precondition passes
# (1 <= 1) and can't confound this run — with clickhouse_zones = [] the ceiling would fail 1 <= 0
# and this test would pass even if the zones-required guard were deleted. keeper_zones stays empty,
# so only the keeper half of the zones-required precondition can reject the plan.
run "created_cluster_requires_zones_rejected" {
  command = plan
  variables {
    location              = "eastus"
    resource_group_name   = "ao-test-rg"
    cluster               = { create = true }
    dns_zone              = "ao.example.com"
    clickhouse_domain     = "clickhouse.ao.example.com"
    otel_collector_domain = "otel.ao.example.com"
    clickhouse_zones      = ["1"]
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "4.0.0"
      llm_worker     = { foundry = { organization_name = "Monte Carlo" } }
    }
  }
  override_data {
    target = data.azurerm_dns_zone.main[0]
    values = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/ao-test-rg/providers/Microsoft.Network/dnszones/ao.example.com"
    }
  }
  expect_failures = [helm_release.ao_data_platform]
}

# Per-zone Keeper/ClickHouse pools are only created for module-created clusters, so setting
# keeper_zones (or clickhouse_zones) on a BYO cluster (cluster.create = false) must fail the
# helm_release precondition rather than plan voters that would stay Pending.
run "ha_zones_require_cluster_create_rejected" {
  command = plan
  variables {
    location = "eastus"
    cluster = {
      create                       = false
      existing_cluster_name        = "byo-cluster"
      existing_resource_group_name = "byo-rg"
    }
    dns_zone              = "ao.example.com"
    clickhouse_domain     = "clickhouse.ao.example.com"
    otel_collector_domain = "otel.ao.example.com"
    keeper_zones          = ["1", "2", "3"]
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "4.0.0"
      llm_worker     = { foundry = { organization_name = "Monte Carlo" } }
    }
  }
  override_data {
    target = data.azurerm_dns_zone.main[0]
    values = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/byo-rg/providers/Microsoft.Network/dnszones/ao.example.com"
    }
  }
  # Force the gateway-ready shape so the gateway-readiness precondition passes and only the
  # zones-require-cluster.create precondition can fail (mirror of the not-ready override in
  # existing_cluster_without_gateway_addons_rejected).
  override_data {
    target = data.azapi_resource.existing_cluster_ingress[0]
    values = {
      output = {
        properties = {
          ingressProfile = {
            gatewayAPI    = { installation = "Standard" }
            webAppRouting = { gatewayAPIImplementations = { appRoutingIstio = { mode = "Enabled" } } }
          }
        }
      }
    }
  }
  expect_failures = [helm_release.ao_data_platform]
}

# Positive HA case: a module-created cluster with matching clickhouse/keeper zones and a
# replica count within the ceiling plans cleanly, standing up one CH pool + one Keeper voter
# per zone.
run "ha_topology_plans" {
  command = plan
  variables {
    location                 = "eastus"
    resource_group_name      = "ao-test-rg"
    cluster                  = { create = true }
    dns_zone                 = "ao.example.com"
    clickhouse_domain        = "clickhouse.ao.example.com"
    otel_collector_domain    = "otel.ao.example.com"
    clickhouse_zones         = ["1", "2", "3"]
    keeper_zones             = ["1", "2", "3"]
    clickhouse_replica_count = 3
    helm = {
      deploy_charts  = true
      chart_registry = "oci://registry-1.docker.io/montecarlodata"
      chart_version  = "4.0.0"
      llm_worker     = { foundry = { organization_name = "Monte Carlo" } }
    }
  }
  override_data {
    target = data.azurerm_dns_zone.main[0]
    values = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/ao-test-rg/providers/Microsoft.Network/dnszones/ao.example.com"
    }
  }
  assert {
    condition     = length(helm_release.ao_data_platform) == 1
    error_message = "ao-data-platform release must plan for a valid HA topology."
  }
  assert {
    condition     = length(azurerm_kubernetes_cluster_node_pool.clickhouse) == 3
    error_message = "one dedicated ClickHouse node pool must plan per clickhouse_zones entry."
  }
  assert {
    condition     = length(azurerm_kubernetes_cluster_node_pool.keeper) == 3
    error_message = "one dedicated Keeper node pool (voter) must plan per keeper_zones entry."
  }
  assert {
    condition     = toset(keys(azurerm_kubernetes_cluster_node_pool.clickhouse)) == toset(var.clickhouse_zones)
    error_message = "ClickHouse pool instance keys must be the raw zone strings — key stability is what keeps a rename/refactor from planning a destroy-and-recreate of the stateful pools."
  }
  assert {
    condition     = alltrue([for k, v in azurerm_kubernetes_cluster_node_pool.clickhouse : toset(v.zones) == toset([k])])
    error_message = "each ClickHouse pool must be pinned to its own zone (the PV is zone-locked)."
  }
  assert {
    condition     = toset(keys(azurerm_kubernetes_cluster_node_pool.keeper)) == toset(var.keeper_zones)
    error_message = "Keeper pool instance keys must be the raw zone strings — key stability is what keeps a rename/refactor from planning a destroy-and-recreate of the stateful pools."
  }
  assert {
    condition     = alltrue([for k, v in azurerm_kubernetes_cluster_node_pool.keeper : toset(v.zones) == toset([k])])
    error_message = "each Keeper pool must be pinned to its own zone (the PV is zone-locked)."
  }
}
