locals {
  # Resolved sizes / placement.
  main_node_pool_size_resolved     = coalesce(var.cluster.main_node_pool_size, 2)
  main_node_pool_max_size_resolved = coalesce(var.cluster.main_node_pool_max_size, 10)

  # The dedicated ClickHouse + Keeper pools are auto-created when the module owns the
  # cluster AND deploys the chart (an existing cluster manages its own pools). Created
  # clusters run the zoned topology: one ClickHouse pool per clickhouse_zones entry and
  # one Keeper voter per keeper_zones entry (both required — see the helm_release
  # preconditions).
  clickhouse_node_pool_enabled = var.helm.deploy_charts && var.cluster.create
  keeper_enabled               = local.clickhouse_node_pool_enabled && length(var.keeper_zones) > 0

  # Cluster identity + kube_config, resolved across create / existing-cluster.
  # The existing-cluster reads use try(..., null) so a private cluster whose
  # kube_config the runner cannot read surfaces as the data-source postcondition
  # below rather than an opaque index-out-of-range panic.
  effective_cluster_name = var.cluster.create ? azurerm_kubernetes_cluster.main[0].name : var.cluster.existing_cluster_name
  cluster_endpoint       = var.cluster.create ? azurerm_kubernetes_cluster.main[0].kube_config[0].host : try(data.azurerm_kubernetes_cluster.existing[0].kube_config[0].host, null)
  cluster_ca_certificate = var.cluster.create ? base64decode(azurerm_kubernetes_cluster.main[0].kube_config[0].cluster_ca_certificate) : try(base64decode(data.azurerm_kubernetes_cluster.existing[0].kube_config[0].cluster_ca_certificate), null)
  oidc_issuer_url        = var.cluster.create ? azurerm_kubernetes_cluster.main[0].oidc_issuer_url : try(data.azurerm_kubernetes_cluster.existing[0].oidc_issuer_url, null)
}

# Existing-cluster lookup (create = false).
data "azurerm_kubernetes_cluster" "existing" {
  count               = var.cluster.create ? 0 : 1
  name                = var.cluster.existing_cluster_name
  resource_group_name = var.cluster.existing_resource_group_name

  lifecycle {
    postcondition {
      # A private existing cluster returns an empty kube_config when the runner
      # lacks cluster-admin or network reachability — fail loudly rather than
      # letting a null endpoint propagate into the kubernetes/helm providers.
      condition     = length(self.kube_config) > 0
      error_message = "Could not read kube_config for the existing AKS cluster. The runner must have cluster-admin RBAC and network access to the cluster's API server (private clusters require connectivity to the private endpoint)."
    }
  }
}

# Gateway mode on a BYO cluster: read the existing cluster's ingressProfile so the
# helm_release precondition (ao_data_platform.tf) can verify the Gateway API + app-routing-
# istio add-ons are enabled before the chart's Gateway resources apply. Read-only by design —
# the module never PATCHes a cluster it didn't create (the azapi enablement below is gated on
# cluster.create); the documented remediation is to enable the add-ons through whatever manages
# the cluster and re-plan, at which point this read makes the guard pass.
data "azapi_resource" "existing_cluster_ingress" {
  count                  = !var.cluster.create && local.gateway_enabled ? 1 : 0
  type                   = "Microsoft.ContainerService/managedClusters@2026-04-01"
  resource_id            = data.azurerm_kubernetes_cluster.existing[0].id
  response_export_values = ["properties.ingressProfile"]
}

# -----------------------------------------------------------------------------
# Cluster identity
# -----------------------------------------------------------------------------
#
# UserAssigned identity for the AKS control plane, granted Network Contributor
# on the VNet so AKS can manage the load balancers / NAT it provisions for
# Services. (For BYO-VNet, this grants the role on the caller's VNet.)

resource "azurerm_user_assigned_identity" "cluster" {
  count               = var.cluster.create ? 1 : 0
  name                = "${local.name_prefix}-cluster-identity"
  resource_group_name = local.effective_resource_group_name
  location            = local.effective_location
  tags                = var.tags
}

resource "azurerm_role_assignment" "cluster_network_contributor" {
  count                = var.cluster.create ? 1 : 0
  scope                = local.effective_vnet_id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.cluster[0].principal_id
}

# -----------------------------------------------------------------------------
# AKS cluster (conditional)
# -----------------------------------------------------------------------------
#
# Kubernetes version is pinned via var.kubernetes_version (not "latest") so upgrades
# are deliberate, plan-reviewable changes — see README "Cluster versioning & upgrades".

resource "azurerm_kubernetes_cluster" "main" {
  count               = var.cluster.create ? 1 : 0
  name                = var.cluster.name
  location            = local.effective_location
  resource_group_name = local.effective_resource_group_name
  dns_prefix          = var.cluster.name
  kubernetes_version  = var.kubernetes_version

  # Node-OS image upgrades are Terraform-driven (see the azapi upgrade action below), not
  # auto-applied — pin the channel to None so node images don't drift out of band.
  node_os_upgrade_channel = "None"

  # Disable the legacy local-admin certificate path by default so all access goes through
  # Entra ID + Azure RBAC (below). Opt back in only for IdP-outage break-glass — see the
  # cluster.local_account_disabled variable docs.
  local_account_disabled = var.cluster.local_account_disabled

  # Workload Identity (the AWS module's IRSA equivalent): federated credentials
  # bind pod ServiceAccounts to user-assigned identities (see identity.tf).
  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  # Managed Entra ID + Azure RBAC for Kubernetes authorization — the auth path
  # the kubelogin-based kubernetes/helm providers use (README "Usage").
  azure_active_directory_role_based_access_control {
    azure_rbac_enabled = true
    tenant_id          = data.azurerm_client_config.current.tenant_id
  }

  default_node_pool {
    name                 = "default"
    vm_size              = var.cluster.vm_size
    vnet_subnet_id       = local.effective_subnet_id
    auto_scaling_enabled = true
    min_count            = local.main_node_pool_size_resolved
    max_count            = local.main_node_pool_max_size_resolved
    os_disk_size_gb      = 50

    upgrade_settings {
      max_surge = "10%"
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.cluster[0].id]
  }

  api_server_access_profile {
    authorized_ip_ranges = length(var.cluster.api_server_authorized_ip_ranges) > 0 ? var.cluster.api_server_authorized_ip_ranges : null
  }

  private_cluster_enabled = var.cluster.private_cluster_enabled

  # etcd encryption at rest with a customer-managed key (see kms.tf). The module's Key
  # Vault is public, so key_management_service uses Public network access. Requires a
  # VERSIONED key id — AKS pins to that specific key version (rotating the etcd key means
  # deliberately bumping to a new version here; there is no auto-follow).
  key_management_service {
    key_vault_key_id         = azurerm_key_vault_key.etcd[0].id
    key_vault_network_access = "Public"
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    pod_cidr            = "10.244.0.0/16"
    # Cilium data plane provides the NetworkPolicy enforcement engine, so the chart's
    # Keeper NetworkPolicy actually takes effect — Keeper speaks the unauthenticated
    # ZooKeeper protocol, so without enforcement its network isolation is a no-op.
    network_data_plane = "cilium"
    network_policy     = "cilium"
    # Route egress through the module's NAT gateway for a stable egress IP; for
    # BYO-VNet deployments fall back to the AKS-managed outbound load balancer.
    outbound_type = var.networking.create_vnet ? "userAssignedNATGateway" : "loadBalancer"
  }

  tags = var.tags

  depends_on = [azurerm_role_assignment.cluster_network_contributor, time_sleep.cluster_kv_crypto_rbac]
}

# -----------------------------------------------------------------------------
# Managed Gateway API + app-routing-istio (Gateway mode only)
# -----------------------------------------------------------------------------
#
# Enables the managed Gateway API CRDs + the app-routing add-on with its Istio
# implementation (the `approuting-istio` GatewayClass) that the chart's Gateway /
# HTTPRoute / BackendTLSPolicy resources target. Declarative PATCH on the managed cluster
# via azapi, so it's drift-detectable and needs no az CLI. Both features are GA (no preview
# registration). Only for module-created clusters; an existing cluster must enable these
# out-of-band. Applied before the chart so the CRDs + GatewayClass exist when the
# Gateway/BackendTLSPolicy resources are created.
resource "azapi_update_resource" "enable_managed_gateway_api" {
  count       = local.gateway_enabled && var.cluster.create ? 1 : 0
  type        = "Microsoft.ContainerService/managedClusters@2026-04-01"
  resource_id = azurerm_kubernetes_cluster.main[0].id

  body = {
    properties = {
      ingressProfile = {
        gatewayAPI = {
          installation = "Standard"
        }
        # Enable the Istio-based Gateway API implementation. We deliberately do NOT set
        # webAppRouting.enabled — that is the nginx app-routing controller (unused here). AKS
        # reports it false for the Istio-only path, so asserting true produced a perpetual plan
        # diff (false -> true) that never converged and re-ran the PATCH on every apply.
        webAppRouting = {
          gatewayAPIImplementations = {
            appRoutingIstio = {
              mode = "Enabled"
            }
          }
          # Suppress the app-routing add-on's default nginx ingress controller. Enabling the
          # Istio Gateway-API implementation otherwise still stamps out a default
          # NginxIngressController (defaultIngressControllerType defaults to
          # "AnnotationControlled"), which provisions a public LoadBalancer we never use — the
          # chart serves exclusively through the Istio Gateway (HTTPRoutes, not Ingress). "None"
          # removes that controller and its public LB.
          nginx = {
            defaultIngressControllerType = "None"
          }
        }
      }
    }
  }

  # Serialize behind every ClickHouse/Keeper node-pool create. Azure allows only one
  # operation per cluster at a time, so running this PATCH concurrently with a node-pool
  # create gets preempted (AKSOperationPreempted). (The cluster's own create — incl. KMS —
  # is already complete via the resource_id reference before this runs.)
  depends_on = [
    azurerm_kubernetes_cluster_node_pool.clickhouse,
    azurerm_kubernetes_cluster_node_pool.keeper,
  ]
}

# -----------------------------------------------------------------------------
# Dedicated ClickHouse node pools — per-zone zoned layout
# -----------------------------------------------------------------------------
#
# One single-node, zone-pinned pool per clickhouse_zones entry (keyed "ch<z>"). Zone-pinned
# because the managed-disk PV is zone-locked — a pool MUST share its PV's zone or the CH pod
# can't schedule. The release wires the matching dedicated=clickhouse nodeSelector + toleration
# onto the chart's CH pods. Azure subnets are regional, so all zone pools share the one AKS
# subnet (no per-zone subnet fan-out).
#
# Created active (node_count = 1); the chart lands one replica per zone via its hard
# topology.kubernetes.io/zone spread (whenUnsatisfiable: DoNotSchedule). There is no cluster
# autoscaler, so the node in each zone must pre-exist or the replica stays Pending — hence a
# fixed node per zone rather than an autoscaling pool.
#
# AKS node-pool name rules: <=12 chars, start with a lowercase letter, lowercase alphanumeric
# only (no hyphens). "ch1"/"ch2" satisfy this; "clickhouse-1" would not.

resource "azurerm_kubernetes_cluster_node_pool" "clickhouse" {
  for_each              = local.clickhouse_node_pool_enabled ? toset(var.clickhouse_zones) : toset([])
  name                  = "ch${each.value}"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.main[0].id
  vm_size               = var.clickhouse_node_pool.vm_size
  node_count            = 1
  zones                 = [each.value]
  vnet_subnet_id        = local.effective_subnet_id
  os_disk_size_gb       = 50

  node_labels = {
    dedicated = "clickhouse"
  }
  node_taints = ["dedicated=clickhouse:NoSchedule"]

  upgrade_settings {
    max_surge = "10%"
  }

  tags = var.tags
}

# -----------------------------------------------------------------------------
# Dedicated ClickHouse Keeper node pools — per-zone quorum (conditional)
# -----------------------------------------------------------------------------
#
# One single-node, zone-pinned voter pool per keeper_zones entry (keyed "keeper<z>"),
# mirroring the AWS module's per-AZ keeper-<az> node groups. Labelled/tainted
# dedicated=keeper — same key, distinct value from the ClickHouse tenant, so a ClickHouse
# node failure can't also remove a Keeper voter. The Helm release wires the matching
# nodeSelector + toleration onto the chart's Keeper pod template (ao_data_platform.tf).
#
# The keeper voter count is length(keeper_zones), the same list that drives the chart's
# keeper.replicasCount, so voters and node capacity cannot drift. The chart spreads one
# voter per zone (DoNotSchedule); with no autoscaler, each zone's node must pre-exist.

resource "azurerm_kubernetes_cluster_node_pool" "keeper" {
  for_each              = local.keeper_enabled ? toset(var.keeper_zones) : toset([])
  name                  = "keeper${each.value}"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.main[0].id
  vm_size               = var.keeper_node_pool.vm_size
  node_count            = 1
  zones                 = [each.value]
  vnet_subnet_id        = local.effective_subnet_id
  os_disk_size_gb       = 50

  node_labels = {
    dedicated = "keeper"
  }
  node_taints = ["dedicated=keeper:NoSchedule"]

  upgrade_settings {
    max_surge = "10%"
  }

  tags = var.tags
}

# -----------------------------------------------------------------------------
# Terraform-driven node-image upgrades
# -----------------------------------------------------------------------------
#
# node_os_upgrade_channel = "None" stops AKS auto-upgrading node images. Upgrades are then
# opt-in: the action below only exists (and fires) once var.node_image_upgrade_token is set,
# so a create/first apply never triggers a drain. Bump the token to upgrade the default
# (stateless) pool to the latest node image (the action re-fires when the token changes); it
# is serialized behind the gateway-enablement PATCH so the two cluster operations don't
# collide (Azure allows one operation per cluster/agent pool at a time).
#
# The dedicated ClickHouse and Keeper pools are intentionally NOT auto-upgraded here — this
# action only rolls the default (stateless) pool. Draining a ClickHouse/Keeper node evicts a
# stateful pod its PodDisruptionBudget guards, so those pools are upgraded manually in a
# maintenance window: with the zoned topology, one zone at a time while the remaining replicas
# serve (see README "Cluster versioning & upgrades").
resource "terraform_data" "node_image_upgrade" {
  input = var.node_image_upgrade_token
}

resource "azapi_resource_action" "upgrade_node_image_default" {
  count       = var.cluster.create && var.node_image_upgrade_token != "" ? 1 : 0
  type        = "Microsoft.ContainerService/managedClusters/agentPools@2026-04-01"
  resource_id = "${azurerm_kubernetes_cluster.main[0].id}/agentPools/${azurerm_kubernetes_cluster.main[0].default_node_pool[0].name}"
  action      = "upgradeNodeImageVersion"
  method      = "POST"

  depends_on = [azapi_update_resource.enable_managed_gateway_api]

  lifecycle {
    replace_triggered_by = [terraform_data.node_image_upgrade]
  }
}
