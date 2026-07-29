# --- Azure Configuration ---

variable "location" {
  description = "The Azure region to deploy resources into (e.g. \"eastus\")."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]+$", var.location))
    error_message = "location must be a valid Azure region short name (lowercase letters and digits, e.g. \"eastus\", \"westus3\")."
  }
}

variable "resource_group_name" {
  description = <<-EOT
    Name of the resource group the module creates and deploys into (when
    cluster.create = true). When cluster.create = false, the existing cluster's
    resource group is used instead (cluster.existing_resource_group_name).

    Interpolated into the `az aks get-credentials` provisioner command, so it is
    restricted to a shell-inert character set.
  EOT
  type        = string
  default     = "ao-data-platform"

  validation {
    condition     = can(regex("^[a-zA-Z0-9_-]+$", var.resource_group_name))
    error_message = "resource_group_name may only contain alphanumeric characters, hyphens, and underscores."
  }
}

# --- Tagging ---

variable "tags" {
  description = "Tags applied to every taggable Azure resource this module creates. Defaults to none."
  type        = map(string)
  default     = {}
}

# --- Cluster Configuration ---

variable "cluster" {
  description = <<-EOT
    AKS cluster configuration.

    - create: when true, a new AKS cluster is provisioned; when false, an existing
      cluster identified by existing_cluster_name + existing_resource_group_name is targeted.
    - name: name for the new cluster, or leave the default "monte-carlo". Intentionally
      generic — the cluster may host other MC services.
    - existing_cluster_name / existing_resource_group_name: required when create = false.
    - vm_size: VM SKU for the main node pool (ignored when create = false).
    - main_node_pool_size: optional explicit size for the main node pool. When null
      (default), resolves to 2 — a 2-node HA floor for the stateless tier. Set to 1 for a
      cost-shrunk single-node main pool.
    - main_node_pool_max_size: optional autoscaler ceiling for the main node pool. When
      null (default), resolves to 10.
    - api_server_authorized_ip_ranges: CIDR ranges allowed to reach the public API
      endpoint. [] (default) = unrestricted. Include the egress CIDRs of every machine
      that runs Terraform/kubectl (CI included; this module's own local-exec too).
    - private_cluster_enabled: when true the control plane has no public API endpoint —
      every machine running Terraform/kubectl must reach the API over a private path
      (VPN, VNet peering, private endpoint, or an in-VNet runner). Mutually exclusive with
      api_server_authorized_ip_ranges (AKS rejects authorized ranges on a private cluster).
      All endpoint fields only apply when create = true.
    - local_account_disabled: when true (default), the legacy local-admin certificate path
      (`az aks get-credentials --admin`) is disabled, so all cluster access goes through
      Entra ID + Azure RBAC — closing a back door around the module's auth model for any
      principal holding a coarse subscription role. The module's own provisioners use the
      kubelogin (Entra) path, so nothing here depends on local accounts. Set to false only
      for the one legitimate use: pre-staging an `--admin` kubeconfig as IdP-outage
      break-glass (a client cert that keeps working when Entra — and therefore az/ARM —
      cannot issue tokens). Only applies when create = true.
  EOT
  type = object({
    create                          = optional(bool, true)
    name                            = optional(string, "monte-carlo")
    existing_cluster_name           = optional(string, null)
    existing_resource_group_name    = optional(string, null)
    vm_size                         = optional(string, "Standard_D4s_v5")
    main_node_pool_size             = optional(number, null)
    main_node_pool_max_size         = optional(number, null)
    api_server_authorized_ip_ranges = optional(list(string), [])
    private_cluster_enabled         = optional(bool, false)
    local_account_disabled          = optional(bool, true)
  })
  default = {}

  validation {
    condition     = var.cluster.create || (var.cluster.existing_cluster_name != null && var.cluster.existing_resource_group_name != null)
    error_message = "existing_cluster_name and existing_resource_group_name are both required when create = false."
  }

  validation {
    condition     = can(regex("^[a-zA-Z0-9_-]+$", var.cluster.name))
    error_message = "cluster.name may only contain alphanumeric characters, hyphens, and underscores."
  }

  validation {
    condition     = var.cluster.existing_cluster_name == null || can(regex("^[a-zA-Z0-9_-]+$", var.cluster.existing_cluster_name))
    error_message = "cluster.existing_cluster_name may only contain alphanumeric characters, hyphens, and underscores — it is interpolated into provisioner shell commands."
  }

  validation {
    condition     = var.cluster.existing_resource_group_name == null || can(regex("^[a-zA-Z0-9_-]+$", var.cluster.existing_resource_group_name))
    error_message = "cluster.existing_resource_group_name may only contain alphanumeric characters, hyphens, and underscores — it is interpolated into provisioner shell commands."
  }

  validation {
    condition     = var.cluster.main_node_pool_size == null || (var.cluster.main_node_pool_size >= 1 && var.cluster.main_node_pool_size <= 10)
    error_message = "cluster.main_node_pool_size must be between 1 and 10 when set. 0 leaves cluster components with no nodes to schedule on."
  }

  validation {
    condition     = var.cluster.main_node_pool_max_size == null || (var.cluster.main_node_pool_max_size >= 1 && var.cluster.main_node_pool_max_size <= 100)
    error_message = "cluster.main_node_pool_max_size must be between 1 and 100 when set."
  }

  validation {
    condition     = coalesce(var.cluster.main_node_pool_max_size, 10) >= coalesce(var.cluster.main_node_pool_size, 2)
    error_message = "cluster.main_node_pool_max_size must be >= cluster.main_node_pool_size — the autoscaler ceiling cannot be below the floor."
  }

  validation {
    condition     = alltrue([for c in var.cluster.api_server_authorized_ip_ranges : can(cidrnetmask(c))])
    error_message = "cluster.api_server_authorized_ip_ranges must be a list of valid CIDR blocks (e.g. \"203.0.113.0/24\")."
  }

  validation {
    condition     = !var.cluster.private_cluster_enabled || length(var.cluster.api_server_authorized_ip_ranges) == 0
    error_message = "cluster.api_server_authorized_ip_ranges cannot be set while cluster.private_cluster_enabled = true: a private cluster has no public endpoint to allow-list, and AKS rejects the combination. Restrict reachability via private networking instead."
  }
}

variable "node_image_upgrade_token" {
  description = <<-EOT
    Opaque token gating Terraform-driven node-image upgrades. node_os_upgrade_channel is
    pinned to "None", so node images don't auto-upgrade. Empty (default) = no upgrade action
    is created, so a fresh apply never triggers a drain. Set/change this value (e.g. to a date
    like "2026-07-01") and apply to upgrade the default (stateless) node pool to the latest
    node image. The dedicated ClickHouse/Keeper pools are not covered — their node images are
    upgraded manually in a maintenance window, one zone at a time. Only applies when
    cluster.create = true.
  EOT
  type        = string
  default     = ""
}

variable "kubernetes_version" {
  description = <<-EOT
    Kubernetes version for the AKS cluster. Pinned (not "latest") so upgrades are
    deliberate, plan-reviewable changes. AKS upgrades the control plane one minor
    version at a time. The default tracks the AKS default version at pin time (the
    recommended, best-tested release with the most runway). Keep it on a version with the
    standard (KubernetesOfficial) support plan — versions that have aged into
    AKSLongTermSupport-only require Premium tier + an LTS plan and will otherwise fail to
    create. Check with `az aks get-versions --location <region>`. Only applies when
    cluster.create = true.
  EOT
  type        = string
  default     = "1.35"
}

# --- Dedicated ClickHouse Node Pool ---

variable "clickhouse_node_pool" {
  description = <<-EOT
    Configuration for the dedicated ClickHouse node pools.

    The pools are auto-created when helm.deploy_charts = true AND cluster.create = true: one
    single-node pool per clickhouse_zones entry, tainted dedicated=clickhouse:NoSchedule, with
    the matching nodeSelector + toleration wired onto the chart's ClickHouse pod template.

    vm_size: VM SKU for each ClickHouse node. Defaults to Standard_E8s_v5 (memory-optimized
    floor for OLAP). Independent from cluster.vm_size because the two pools host different
    workload shapes.

    Has no effect when helm.deploy_charts = false or cluster.create = false.
  EOT
  type = object({
    vm_size = optional(string, "Standard_E8s_v5")
  })
  default = {}
}

# --- Clustered / zoned topology ---
#
# These variables stand up the zoned ClickHouse topology (per-zone, zone-pinned ClickHouse
# replicas + a ClickHouse Keeper quorum). Azure subnets are regional, so every zone pool
# shares the single AKS subnet — there is no per-zone subnet fan-out. Managed disks are
# zone-locked, so each replica/voter needs a node pool in its own zone and a
# WaitForFirstConsumer StorageClass (see storage.tf) to keep its disk co-located.

variable "clickhouse_zones" {
  description = <<-EOT
    Azure availability zones for the dedicated per-zone ClickHouse node pools that back the
    zoned topology. One single-node pool is created per entry, keyed by zone ("ch<z>"),
    tainted dedicated=clickhouse:NoSchedule and labelled dedicated=clickhouse. Managed disks
    are zone-locked, so each replica's pool lives in its own zone and the chart's hard topology
    spread lands one replica per zone.

    Required (non-empty) when cluster.create = true, and the list length is the ceiling for
    clickhouse_replica_count. A single zone (e.g. ["1"]) with clickhouse_replica_count = 1 is a
    valid, low-cost dev topology; grow by appending zones and raising the replica count. Must be
    empty when cluster.create = false — the pools are only created for module-created clusters
    (both enforced by Helm-release preconditions).
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = length(distinct(var.clickhouse_zones)) == length(var.clickhouse_zones)
    error_message = "clickhouse_zones must not contain duplicate zones (one node pool is created per entry)."
  }
}

variable "keeper_zones" {
  description = <<-EOT
    Azure availability zones for the dedicated per-zone ClickHouse Keeper node pools (one
    voter per zone, keyed "keeper<z>"). Keeper quorum needs an odd number of voters across
    distinct zones — 3 tolerates losing one zone (2 of 3 remain); 1 for dev.

    Required (non-empty, odd length) when cluster.create = true. This list's length is the
    single source of truth for BOTH the number of keeper node pools AND the keeper.replicasCount
    passed to the chart — so voter count and node capacity cannot drift. Must be empty when
    cluster.create = false — the keeper node pools are only created for module-created clusters,
    so on an existing cluster the chart's keeper nodeSelector (dedicated=keeper) would match no
    nodes and every voter would stay Pending. (Both enforced by Helm-release preconditions.)
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = length(distinct(var.keeper_zones)) == length(var.keeper_zones)
    error_message = "keeper_zones must not contain duplicate zones (one keeper node pool / voter is created per entry)."
  }

  validation {
    condition     = length(var.keeper_zones) == 0 || length(var.keeper_zones) % 2 == 1
    error_message = "keeper_zones must have an odd length — Keeper quorum needs an odd voter count (typically 3, or 1 for dev). Empty is allowed only for an existing cluster (cluster.create = false)."
  }
}

variable "clickhouse_replica_count" {
  description = <<-EOT
    Number of ClickHouse replicas requested from the chart (clickhouse.replicasCount).
    TF-owned and defaulted to 1 so bumping chart_version never silently scales replicas
    against not-yet-replicated tables, whatever the chart default is. Raising above 1
    requires a replicated-schema chart (>= 3.0.0) and is validated (via a Helm-release
    precondition) to never exceed the number of clickhouse_zones — you cannot place more
    replicas than there are per-zone node pools.
  EOT
  type        = number
  default     = 1

  validation {
    condition     = var.clickhouse_replica_count >= 1
    error_message = "clickhouse_replica_count must be at least 1."
  }
}

variable "keeper_node_pool" {
  description = <<-EOT
    Configuration for the dedicated per-zone ClickHouse Keeper node pools (keeper<z>). One
    node pool (one voter) is created per keeper_zones entry; there is intentionally NO
    replica_count field — the voter count is derived from length(keeper_zones) so the node
    pools and the chart's keeper.replicasCount cannot drift.

    vm_size defaults to Standard_D2as_v4 (2 vCPU / 8 GiB, non-burstable: a throttled quorum
    voter risks spurious leader elections; avoid B-series). storage_size / storage_class
    configure the Keeper PVC requested via the chart's keeper values (NOT the node OS disk).
    storage_class defaults to the AKS built-in managed-csi class (zonal, WaitForFirstConsumer,
    Delete reclaim) — sufficient because a replaced voter re-syncs its state from quorum.
  EOT
  type = object({
    vm_size       = optional(string, "Standard_D2as_v4")
    storage_size  = optional(string, "10Gi")
    storage_class = optional(string, "managed-csi")
  })
  default = {}
}

# --- Networking ---

variable "networking" {
  description = <<-EOT
    VNet and networking configuration.

    When create_vnet = true, a new VNet with a subnet for the cluster is created.
    When create_vnet = false, provide existing_vnet_id and existing_subnet_ids
    ([0] = AKS subnet).
  EOT
  type = object({
    create_vnet         = optional(bool, true)
    vnet_address_space  = optional(list(string), ["10.18.0.0/16"])
    subnet_prefixes     = optional(list(string), ["10.18.1.0/24"])
    existing_vnet_id    = optional(string, null)
    existing_subnet_ids = optional(list(string), [])
  })
  default = {}

  validation {
    condition     = var.networking.create_vnet || var.networking.existing_vnet_id != null
    error_message = "existing_vnet_id is required when create_vnet = false."
  }

  validation {
    condition     = var.networking.create_vnet || length(var.networking.existing_subnet_ids) >= 1
    error_message = "At least one existing_subnet_id is required when create_vnet = false."
  }

  validation {
    condition     = !var.networking.create_vnet || length(var.networking.subnet_prefixes) >= 1
    error_message = "At least one subnet_prefixes entry is required when create_vnet = true (the AKS subnet, index [0])."
  }
}

# --- Pipeline Configuration ---

variable "otel_collector_domain" {
  description = <<-EOT
    Hostname for the OTel Collector's OTLP/HTTPS endpoint (e.g. "otel.acme.com"). Becomes a
    listener on the managed Gateway's internal LB, certificated by Let's Encrypt and reached
    over private connectivity. Required whenever helm.deploy_charts = true (enforced by a
    precondition) — the Gateway is the only serving path; there is no raw-LB / self-signed
    fallback.
  EOT
  type        = string
  default     = null
}

variable "clickhouse_domain" {
  description = <<-EOT
    Hostname for the ClickHouse HTTPS interface (port 8443; e.g. "clickhouse.acme.com").
    Becomes a listener on the managed Gateway's internal LB, certificated by Let's Encrypt
    and reached over private connectivity. Required whenever helm.deploy_charts = true
    (enforced by a precondition) — the Gateway is the only serving path; there is no raw-LB /
    self-signed fallback.
  EOT
  type        = string
  default     = null
}

variable "dns_zone" {
  description = <<-EOT
    Azure DNS zone name (e.g. "acme.com") for clickhouse_domain and otel_collector_domain.
    When set, the module creates the cert-manager / external-dns managed identities and
    installs external-dns. When null, DNS records must be managed out-of-band.
  EOT
  type        = string
  default     = null
}

variable "dns_zone_resource_group_name" {
  description = "Resource group of the Azure DNS zone. Defaults to resource_group_name when unset."
  type        = string
  default     = null
}

variable "clickhouse_ttl_days" {
  description = "ClickHouse data retention TTL in days. Passed through to the ao-data-platform Helm chart."
  type        = number
  default     = 30
}

variable "gateway" {
  description = <<-EOT
    Managed AKS Gateway API (application routing add-on) terminating publicly-trusted TLS
    (Let's Encrypt via DNS-01) for the collector and ClickHouse. The Gateway's load
    balancer is INTERNAL (private IP) — the endpoints are reached over private
    connectivity, not the public internet; "publicly-trusted" describes the certificate
    chain, not network exposure. The module enables the add-on, provisions a cert-manager
    Workload Identity for the DNS-01 solver, installs trust-manager (for the backend
    re-encrypt CA), and wires the chart's Gateway; the collector and ClickHouse Services
    become ClusterIP.

    The Gateway is the only serving path; it activates whenever helm.deploy_charts = true
    (dns_zone + the otel/clickhouse domains are then required). letsencrypt_email is an
    optional ACME contact (omitted = contactless account; certs still auto-renew).

    allowed_source_ranges restricts which client CIDRs may reach the Gateway's (internal)
    load balancer, rendered as the azure-allowed-ip-ranges annotation: null = no restriction,
    [] = VNet address space only, [list] = VNet space plus the listed ranges (the VNet space
    is always folded in when a restriction is in effect). The Gateway shares one LB across
    both listeners, so the restriction is a single unioned list.
  EOT
  type = object({
    letsencrypt_email     = optional(string)
    allowed_source_ranges = optional(list(string))
  })
  default = {}

  validation {
    condition     = var.gateway.allowed_source_ranges == null || alltrue([for c in coalesce(var.gateway.allowed_source_ranges, []) : can(cidrnetmask(c))])
    error_message = "gateway.allowed_source_ranges must be a list of valid CIDR blocks (e.g. \"10.0.0.0/16\")."
  }
}

# --- Helm Deployment ---

variable "helm" {
  description = <<-EOT
    Helm chart deployment configuration.

    deploy_charts: when true (default), the ao-data-platform chart is deployed by
    Terraform. Set false to manage the release separately.

    chart_registry: OCI registry URL (e.g. "oci://registry-1.docker.io/montecarlodata")
    OR an absolute local path to a directory containing the chart (e.g. a vendored chart,
    or a working copy for pre-publish testing). Required when deploy_charts = true. The
    module appends "/ao-data-platform" to form the chart reference.

    chart_version: version of the chart to deploy. Required when deploy_charts = true.
    Floor is >= 4.0.0 — this module renders value shapes that only exist in the
    multi-cloud chart line (gateway.provider = "azure", llmWorker.provider = "foundry"
    plus the llmWorker.foundry block, the top-level keeper block, and
    clickhouse.replicasCount). Pinning an older chart still provisions the Foundry backend
    but emits those values against a chart that predates them — a silent half-wired deploy.

    install_*: set false for any controller already installed in the cluster.

    clickhouse.readonly_user optionally provisions a second SELECT-only ClickHouse user.
    The password comes from clickhouse_passwords.readonly_user (or is auto-generated).

    llm_worker runs eval (LLM-as-judge) against a Claude model on a Microsoft Foundry
    resource this module PROVISIONS (not a BYO account). When deploy_charts = true the
    module creates a Foundry (AIServices) account + project + one deployment per curated
    Claude model, grants the worker's Workload Identity a least-privilege custom inference
    role on the account, and points the chart at it (provider = "foundry"). The worker authenticates
    via AKS Workload Identity over the account's public endpoint — Entra only, no key
    (disableLocalAuth = true). foundry is required when deploy_charts = true.
    - foundry.organization_name: the organization the Anthropic model offer is attested to
      on the Azure Marketplace. Required (no default) — written into each deployment's
      modelProviderData to auto-sign the pay-per-token offer.
    - foundry.country_code / foundry.industry: the rest of the Marketplace attestation
      (default "US" / "technology"; industry must be lowercase).
    - foundry.account_name: instance-scoped Foundry account name; defaults to
      "<cluster.name>-foundry" when null.
    - foundry.location: Azure region for the Foundry account and its deployments; defaults
      to the cluster region when null. Set this when Claude on Foundry is offered in a region
      other than the one hosting the cluster.
    - foundry.default_capacity: default GlobalStandard capacity (a TPM ceiling ÷ 1000)
      applied to any deployment that doesn't set its own.
    - foundry.deployments: map of Claude deployments to create. Each deployment's `name` is
      the Claude model id (also the Foundry deployment name the worker addresses); `version`
      pins a model version (null → Foundry default/latest); `capacity` overrides
      default_capacity. Defaults to haiku/sonnet/opus.
    - image_repository / image_tag: the public worker image (defaults to
      montecarlodata/ao-llm-worker:latest-azure). Pin image_tag to a specific released version
      (e.g. "1.1.0-azure") for production — "latest-azure" is mutable, so deploys are not
      reproducible and a changed upstream image flows in on the next pod restart.

    *.resources are optional Kubernetes requests/limits passed through per workload.
  EOT
  type = object({
    deploy_charts                     = optional(bool, true)
    chart_registry                    = optional(string, null)
    chart_version                     = optional(string, null)
    install_cert_manager              = optional(bool, true)
    install_external_secrets_operator = optional(bool, true)
    install_external_dns              = optional(bool, true)

    clickhouse = optional(object({
      storage_size = optional(string, "500Gi")
      resources = optional(object({
        requests = optional(map(string), null)
        limits   = optional(map(string), null)
      }), null)
      readonly_user = optional(object({
        enabled = bool
      }), null)
      # Break-glass superuser. Off by default; when enabled the module creates the admin
      # Key Vault secret, extends ESO's Key Vault access, and provisions the chart's admin
      # SQL user against the ESO-synced password (loopback-only via the chart's
      # admin.networksIp default — reachable only via pod-exec).
      admin = optional(object({
        enabled = optional(bool, false)
      }), {})
    }), {})

    opentelemetry_collector = optional(object({
      resources = optional(object({
        requests = optional(map(string), null)
        limits   = optional(map(string), null)
      }), null)
    }), {})

    llm_worker = optional(object({
      # Module-provisioned Microsoft Foundry (Claude) backend for eval. Required when
      # deploy_charts = true (enforced by a validation below); organization_name has no
      # default because it is the Azure Marketplace attestation for the Anthropic offer.
      foundry = optional(object({
        account_name      = optional(string, null) # instance-scoped default when null
        location          = optional(string, null) # Foundry region; defaults to the cluster region when null
        organization_name = string                 # required — Marketplace attestation
        country_code      = optional(string, "US")
        industry          = optional(string, "technology") # lowercase
        default_capacity  = optional(number, 100)          # TPM ÷ 1000, per deployment
        deployments = optional(map(object({
          name     = string
          version  = optional(string, null) # omit → Foundry default/latest
          capacity = optional(number, null) # falls back to default_capacity
          })), {
          haiku  = { name = "claude-haiku-4-5" }
          sonnet = { name = "claude-sonnet-5" }
          opus   = { name = "claude-opus-4-8" }
        })
      }), null)
      image_repository = optional(string, "montecarlodata/ao-llm-worker")
      image_tag        = optional(string, "latest-azure")
      resources = optional(object({
        requests = optional(map(string), null)
        limits   = optional(map(string), null)
      }), null)
    }), {})
  })
  default = {}

  validation {
    condition     = !var.helm.deploy_charts || var.helm.chart_registry != null
    error_message = "helm.chart_registry is required when deploy_charts = true."
  }

  validation {
    # An OCI registry URL, or an absolute local path to a charts directory (vendored /
    # pre-publish testing). Rejects http(s):// repo URLs (the helm provider needs OCI).
    condition     = var.helm.chart_registry == null || startswith(var.helm.chart_registry, "oci://") || startswith(var.helm.chart_registry, "/")
    error_message = "helm.chart_registry must be an \"oci://\" registry URL or an absolute local path (\"/...\")."
  }

  validation {
    condition     = !var.helm.deploy_charts || var.helm.chart_version != null
    error_message = "helm.chart_version is required when deploy_charts = true."
  }

  validation {
    # The module provisions the Foundry (Claude) eval backend when charts deploy, and
    # foundry.organization_name (Marketplace attestation) has no default — require the block.
    condition     = !var.helm.deploy_charts || var.helm.llm_worker.foundry != null
    error_message = "helm.llm_worker.foundry is required when deploy_charts = true — the module provisions a Microsoft Foundry (Claude) resource for eval and needs foundry.organization_name for the Azure Marketplace attestation."
  }
}

# --- ClickHouse Credentials ---

variable "clickhouse_passwords" {
  description = <<-EOT
    Passwords for the ClickHouse SQL users. Every field is optional — any password left
    null is auto-generated. Supplied or generated, each is stored in Key Vault and synced
    into the cluster by the External Secrets Operator; passwords never pass through Helm
    values.

    Marked sensitive, so caller-supplied values are redacted in plan/apply output and CI
    logs. Supply via a .tfvars file or TF_VAR_clickhouse_passwords. Note that Terraform
    state still contains the values — protect state accordingly.

    readonly_user is only used when helm.clickhouse.readonly_user.enabled = true.
  EOT
  type = object({
    admin         = optional(string, null)
    otel          = optional(string, null)
    schema_owner  = optional(string, null)
    llm_worker    = optional(string, null)
    monte_carlo   = optional(string, null)
    readonly_user = optional(string, null)
  })
  default   = {}
  sensitive = true
}

# --- Storage ---

variable "clickhouse_storage_class" {
  description = <<-EOT
    Name of the Kubernetes StorageClass the ClickHouse StatefulSet requests.

    Defaults to "clickhouse-premium-v2" — the dedicated StorageClass this module creates
    (Azure Disk Premium SSD v2, reclaimPolicy=Retain, volumeBindingMode=WaitForFirstConsumer).

    A StatefulSet's volumeClaimTemplates are immutable, so an existing deployment must stay
    on the class it was first created with. May also name any StorageClass managed
    out-of-band (the module does not create it; it must exist before the ClickHouse PVC is
    provisioned, or the PVC stays Pending).
  EOT
  type        = string
  default     = "clickhouse-premium-v2"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$", var.clickhouse_storage_class))
    error_message = "clickhouse_storage_class must be a valid Kubernetes StorageClass name (lowercase alphanumeric, '-' and '.', starting and ending alphanumeric)."
  }
}

variable "storage_class_clickhouse_premiumv2" {
  description = <<-EOT
    Tunable performance for the dedicated ClickHouse Premium SSD v2 (PremiumV2_LRS)
    StorageClass. iops maps to the disk's DiskIOPSReadWrite, throughput (MB/s) to
    DiskMBpsReadWrite. Defaults are the PremiumV2 free baseline (3000 IOPS / 125 MB/s);
    higher values are billed. PremiumV2 requires cachingMode=None and is not offered in
    every region/zone — verify support in the target region before raising.
  EOT
  type = object({
    iops       = optional(number, 3000)
    throughput = optional(number, 125)
  })
  default = {}

  validation {
    condition     = var.storage_class_clickhouse_premiumv2.iops >= 3000 && var.storage_class_clickhouse_premiumv2.iops <= 80000
    error_message = "storage_class_clickhouse_premiumv2.iops must be between 3000 and 80000 (PremiumV2 bounds)."
  }
  validation {
    condition     = var.storage_class_clickhouse_premiumv2.throughput >= 125 && var.storage_class_clickhouse_premiumv2.throughput <= 1200
    error_message = "storage_class_clickhouse_premiumv2.throughput must be between 125 and 1200 MB/s (PremiumV2 bounds)."
  }
}
