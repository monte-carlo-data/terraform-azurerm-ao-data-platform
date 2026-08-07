# -----------------------------------------------------------------------------
# ao-data-platform Helm release (ClickHouse + OTel Collector + llm-worker)
# -----------------------------------------------------------------------------

locals {
  # The Gateway's internal-LB source-range restriction folds in the VNet's own address
  # space so a restriction never locks out in-cluster/in-VNet clients. For a BYO VNet the
  # module doesn't know the CIDR — include it explicitly in the allowed ranges.
  vnet_address_space_for_lb = var.networking.create_vnet ? var.networking.vnet_address_space : []

  # The Gateway shares one (internal) LB across both listeners, so a single unioned
  # source-range list, folded with the VNet space. Rendered by the chart as the
  # azure-allowed-ip-ranges annotation on the LB; null = no restriction → no annotation.
  gateway_lb_source_ranges = var.gateway.allowed_source_ranges != null ? distinct(concat(local.vnet_address_space_for_lb, var.gateway.allowed_source_ranges)) : null

  # The chart's per-user ClickHouse ExternalSecrets reference the module's ESO
  # ClusterSecretStore (named "azure-keyvault"); shared here to avoid repetition.
  clickhouse_eso_store_ref = { name = "azure-keyvault", kind = "ClusterSecretStore" }

  # BYO-cluster Gateway readiness: for a cluster the module didn't create, verify (read-only,
  # via data.azapi_resource.existing_cluster_ingress) that the Gateway API + app-routing-istio
  # add-ons are enabled before the chart's Gateway resources apply. Module-created clusters
  # enable these themselves (aks.tf), so they're trivially ready. The persisted representation
  # is gatewayAPI.installation = "Standard" + appRoutingIstio.mode = "Enabled" (webAppRouting.
  # enabled is NOT set for the Istio-only path — see aks.tf).
  existing_cluster_gateway_ready = var.cluster.create ? true : (
    try(data.azapi_resource.existing_cluster_ingress[0].output.properties.ingressProfile.gatewayAPI.installation, "") == "Standard" &&
    try(data.azapi_resource.existing_cluster_ingress[0].output.properties.ingressProfile.webAppRouting.gatewayAPIImplementations.appRoutingIstio.mode, "") == "Enabled"
  )

  # Optional chart-value blocks — empty maps merge to nothing, leaving chart
  # defaults intact. null resource keys are stripped so they don't shadow defaults.
  helm_clickhouse_resources_block = var.helm.clickhouse.resources != null ? {
    resources = { for k, v in var.helm.clickhouse.resources : k => v if v != null }
  } : {}
  helm_otel_resources_block = var.helm.opentelemetry_collector.resources != null ? {
    resources = { for k, v in var.helm.opentelemetry_collector.resources : k => v if v != null }
  } : {}
  helm_llm_worker_resources_block = var.helm.llm_worker.resources != null ? {
    resources = { for k, v in var.helm.llm_worker.resources : k => v if v != null }
  } : {}

  # Admin (break-glass superuser) ClickHouse user.
  helm_clickhouse_admin_block = local.clickhouse_admin_enabled ? {
    admin = {
      enabled = true
      externalSecret = {
        secretStoreRef = local.clickhouse_eso_store_ref
        remoteRef      = { key = local.kv_secret_name_admin }
      }
    }
  } : {}

  # Readonly ClickHouse user — second ExternalSecret synced from Key Vault.
  helm_clickhouse_readonly_block = local.clickhouse_readonly_user_enabled ? {
    readonlyUser = {
      enabled = true
      externalSecret = {
        secretStoreRef = local.clickhouse_eso_store_ref
        remoteRef      = { key = local.kv_secret_name_readonly }
      }
    }
  } : {}

  # Pin ClickHouse to the dedicated tainted node pool (matches aks.tf).
  helm_clickhouse_node_selector_block = local.clickhouse_node_pool_enabled ? {
    nodeSelector = { dedicated = "clickhouse" }
  } : {}
  helm_clickhouse_tolerations_block = local.clickhouse_node_pool_enabled ? {
    tolerations = [{
      key      = "dedicated"
      operator = "Equal"
      value    = "clickhouse"
      effect   = "NoSchedule"
    }]
  } : {}

  # Keeper values, merged into the ao-data-platform release at the top level (mirrors the
  # AWS module's helm_keeper_block). Emitted only when keeper_zones is set — opting into the
  # keeper topology implies a keeper-capable chart. replicasCount is derived from the
  # keeper_zones length so it cannot drift from the keeper node-pool count. nodeSelector +
  # tolerations pin the voters to the dedicated=keeper pools created in aks.tf.
  helm_keeper_block = local.keeper_enabled ? {
    keeper = {
      replicasCount = length(var.keeper_zones)
      storageClass  = var.keeper_node_pool.storage_class
      storageSize   = var.keeper_node_pool.storage_size
      nodeSelector  = { dedicated = "keeper" }
      tolerations = [{
        key      = "dedicated"
        operator = "Equal"
        value    = "keeper"
        effect   = "NoSchedule"
      }]
    }
  } : {}

  # ---------------------------------------------------------------------------
  # Per-workload composed Helm value maps: each merges its base config with
  # the optional blocks above so the helm_release `values` reads as three names
  # rather than three inline merge() chains.
  # ---------------------------------------------------------------------------
  helm_clickhouse_values = merge({
    hostname     = var.clickhouse_domain
    storageSize  = var.helm.clickhouse.storage_size
    storageClass = var.clickhouse_storage_class
    ttlDays      = var.clickhouse_ttl_days
    # TF-owned replica count. Pinned explicitly so a chart-version bump never silently scales
    # replicas — and so it never falls back to the chart's own default (2) against a zone count
    # that can't place the extra replica (it would stay Pending). Bounded to
    # length(clickhouse_zones) by the precondition below.
    replicasCount = var.clickhouse_replica_count
    # Per-user ExternalSecret wiring for the chart's least-privilege user model.
    # Each points ESO at the matching Key Vault secret; passwords are synced into
    # the cluster by ESO, never through Helm values. admin (break-glass) and
    # readonly_user are gated users wired in their own blocks below.
    otel = {
      # Lock the ingester to INSERT-only from day one (the chart defaults this false → broad
      # grants).
      restrictGrants = true
      externalSecret = {
        secretStoreRef = local.clickhouse_eso_store_ref
        remoteRef      = { key = local.kv_secret_name_otel }
      }
    }
    schemaOwner = {
      externalSecret = {
        secretStoreRef = local.clickhouse_eso_store_ref
        remoteRef      = { key = local.kv_secret_name_schema_owner }
      }
    }
    llmWorker = {
      externalSecret = {
        secretStoreRef = local.clickhouse_eso_store_ref
        remoteRef      = { key = local.kv_secret_name_llm_worker }
      }
    }
    monteCarlo = {
      externalSecret = {
        secretStoreRef = local.clickhouse_eso_store_ref
        remoteRef      = { key = local.kv_secret_name_monte_carlo }
      }
    }
    # The managed Gateway fronts ClickHouse, so the Service is ClusterIP. TLS and the
    # source-range restriction live on the Gateway's LB, not this Service.
    service = { type = "ClusterIP" }
  }, local.helm_clickhouse_resources_block, local.helm_clickhouse_admin_block, local.helm_clickhouse_readonly_block, local.helm_clickhouse_node_selector_block, local.helm_clickhouse_tolerations_block)

  helm_otel_collector_values = merge({
    # No cloud identity: the collector pushes OTLP→ClickHouse in-cluster and has no Azure
    # resource access (storage-buffered ingestion is omitted). The managed Gateway fronts
    # the collector, so the Service is ClusterIP.
    service = { type = "ClusterIP" }
  }, local.helm_otel_resources_block)

  # Gateway chart values — only when gateway is enabled. References the
  # cert-manager identity (count-gated), so the ternary short-circuits when disabled.
  helm_gateway_values = local.gateway_enabled ? {
    enabled             = true
    provider            = "azure"
    className           = "approuting-istio"
    otelHostname        = var.otel_collector_domain
    clickhouseHostname  = var.clickhouse_domain
    allowedSourceRanges = local.gateway_lb_source_ranges != null ? local.gateway_lb_source_ranges : []
    tls = {
      source = "letsencrypt"
      letsencrypt = {
        email = var.gateway.letsencrypt_email
        azureDNS = {
          hostedZoneName          = var.dns_zone
          resourceGroupName       = local.effective_dns_zone_resource_group_name
          subscriptionID          = data.azurerm_client_config.current.subscription_id
          managedIdentityClientID = azurerm_user_assigned_identity.cert_manager[0].client_id
        }
      }
    }
  } : null

  # Gated on deploy_charts: this local references the llm_worker identity (count-gated
  # on deploy_charts), and as a named local it is evaluated eagerly even though its only
  # consumer — the helm_release — is count 0 when charts aren't deployed. The ternary
  # short-circuits the index so a charts-off plan doesn't hit an empty-tuple lookup.
  helm_llm_worker_values = var.helm.deploy_charts ? merge({
    image = {
      repository = var.helm.llm_worker.image_repository
      tag        = var.helm.llm_worker.image_tag
    }
    # Provisioned Microsoft Foundry backend: the chart points the worker at the
    # module-created Foundry account (Entra auth via Workload Identity, no key).
    provider = "foundry"
    foundry  = { resource = local.foundry_account_name }
    serviceAccount = {
      annotations = {
        "azure.workload.identity/client-id" = azurerm_user_assigned_identity.llm_worker[0].client_id
      }
    }
    podLabels = {
      "azure.workload.identity/use" = "true"
    }
  }, local.helm_llm_worker_resources_block) : null
}

resource "helm_release" "ao_data_platform" {
  count = var.helm.deploy_charts ? 1 : 0

  name             = "ao-data-platform"
  chart            = "${var.helm.chart_registry}/ao-data-platform"
  version          = var.helm.chart_version
  namespace        = kubernetes_namespace_v1.montecarlo.metadata[0].name
  create_namespace = false
  wait_for_jobs    = true

  # Zoned ClickHouse converges slower than helm's 300s default wait: the Keeper quorum must
  # form first (voters restart through leader elections), only then can the ClickHouse
  # replicas pass readiness, and only then can the schema job (which retries until CH is
  # up) complete — with wait + wait_for_jobs this whole chain runs inside one helm wait.
  # A fresh install measured ~6-8 min, so give generous headroom to avoid a false "failed"
  # release on an install that actually succeeds moments after the timeout.
  timeout = 900

  values = [
    yamlencode(merge({
      clickhouse                = local.helm_clickhouse_values
      "opentelemetry-collector" = local.helm_otel_collector_values
      llmWorker                 = local.helm_llm_worker_values
      }, local.gateway_enabled ? {
      gateway = local.helm_gateway_values
    } : {}, local.helm_keeper_block))
  ]

  lifecycle {
    precondition {
      condition     = var.clickhouse_domain != null && var.otel_collector_domain != null && var.dns_zone != null
      error_message = "clickhouse_domain, otel_collector_domain, and dns_zone are required when helm.deploy_charts = true — the Gateway terminates TLS via a Let's Encrypt DNS-01 solver against the zone."
    }
    # A module-created cluster runs the zoned topology: clickhouse_zones and keeper_zones must
    # both be non-empty. The dedicated ClickHouse/Keeper pools are the only nodes the chart's
    # stateful pods can schedule onto, so an empty zone list would leave them Pending.
    precondition {
      condition     = !var.cluster.create || (length(var.clickhouse_zones) > 0 && length(var.keeper_zones) > 0)
      error_message = "clickhouse_zones and keeper_zones are required (non-empty) when cluster.create = true — a module-created cluster runs the zoned ClickHouse/Keeper topology. Use a single zone (e.g. [\"1\"]) with clickhouse_replica_count = 1 for a low-cost dev install; there is no single-node layout for created clusters."
    }
    # You cannot place more ClickHouse replicas than there are per-zone node pools. This bounds
    # module-created clusters (cluster.create = true), where the module creates one pool per
    # clickhouse_zones entry; on an existing cluster the module creates no pools and the caller
    # owns replica placement.
    precondition {
      condition     = !var.cluster.create || var.clickhouse_replica_count <= length(var.clickhouse_zones)
      error_message = "clickhouse_replica_count (${var.clickhouse_replica_count}) must not exceed the number of clickhouse_zones (${length(var.clickhouse_zones)}) — each replica needs its own per-zone node pool for the chart's hard per-zone spread to land it."
    }
    # keeper_zones / clickhouse_zones stand up node pools only for module-created clusters
    # (the pools' for_each is gated on cluster.create via clickhouse_node_pool_enabled). On an
    # existing cluster the chart's dedicated=keeper/clickhouse nodeSelector would match no
    # nodes and every voter/replica would stay Pending — so reject the topology up front.
    precondition {
      condition     = var.cluster.create || (length(var.keeper_zones) == 0 && length(var.clickhouse_zones) == 0)
      error_message = "keeper_zones and clickhouse_zones require cluster.create = true — the per-zone Keeper/ClickHouse node pools are only created for module-created clusters, so on an existing cluster the chart's dedicated=keeper/dedicated=clickhouse nodeSelector would match no nodes and the pods would stay Pending. For an existing cluster, attach tainted per-zone node pools out-of-band and wire scheduling through your own helm values."
    }
    # Gateway mode on a BYO cluster: the module only auto-enables the Gateway API +
    # app-routing-istio add-ons for clusters it creates (see azapi_update_resource at aks.tf).
    # On an existing cluster the chart's Gateway resources would apply against a missing
    # GatewayClass and never program — so verify the add-ons are live first (read-only, via the
    # cluster's ingressProfile). The remediation below is actionable: enable the add-ons through
    # whatever manages the cluster and re-plan, and this guard passes.
    precondition {
      condition     = local.existing_cluster_gateway_ready
      error_message = "Gateway mode on an existing cluster (cluster.create = false) requires the Gateway API and app-routing-istio add-ons enabled on the cluster (its ingressProfile must show gatewayAPI installation = Standard and appRoutingIstio mode = Enabled). Enable them out-of-band (`az aks update --enable-gateway-api --enable-app-routing-istio`) and re-plan, or let the module create the cluster (cluster.create = true) so it enables them automatically."
    }
  }

  depends_on = [
    kubernetes_namespace_v1.montecarlo,
    helm_release.cert_manager,
    data.kubernetes_namespace_v1.cert_manager,
    null_resource.eso_cluster_secret_store,
    time_sleep.rbac_propagation,
    # Gateway mode: the Gateway API CRDs + approuting-istio GatewayClass must exist
    # before the chart's Gateway / HTTPRoute / BackendTLSPolicy resources are applied.
    azapi_update_resource.enable_managed_gateway_api,
    # Every zone's ClickHouse/Keeper node must exist before the chart schedules its
    # StatefulSet pods. The pods' hard per-zone topology spread (whenUnsatisfiable:
    # DoNotSchedule) only lands on zones that already have an eligible node, so installing
    # before all pools exist silently co-locates replicas in whichever zone came up first —
    # and a bound zonal PV then pins them there for good. Azure serialises node-pool
    # operations, so pools come up one at a time and the window is wide. This ordering is
    # otherwise only implicit (through the gateway PATCH above, which itself waits on the
    # pools); state it directly so it survives a refactor of the entries above.
    azurerm_kubernetes_cluster_node_pool.clickhouse,
    azurerm_kubernetes_cluster_node_pool.keeper,
  ]
}
