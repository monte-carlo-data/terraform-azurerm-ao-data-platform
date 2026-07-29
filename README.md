# terraform-azurerm-ao-data-platform

Terraform module that deploys the Monte Carlo Agent Observability data platform on Azure. Provisions a full pipeline from OTel Collector through to ClickHouse on AKS, ready for the MC Agent to connect to.

**What gets deployed:**
- AKS cluster + VNet (or targets an existing cluster)
- ClickHouse (via `ao-data-platform` Helm chart)
- OTel Collector (via `ao-data-platform` Helm chart)
- Cluster controllers: cert-manager, External Secrets Operator, external-dns
- Azure DNS records, user-assigned managed identities + federated credentials (Workload Identity), Key Vault secrets, cert-manager-issued TLS

## Prerequisites

- [Terraform](https://www.terraform.io/downloads.html) >= 1.3
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) (`az`) authenticated to the target subscription (`az login`), used for cluster access (`az aks get-credentials` and token acquisition). The managed Gateway API + application-routing Istio add-on is enabled declaratively via the azapi provider during `terraform apply` — no az CLI step is required for it. See [TLS termination](#tls-termination-gateway-api).
- [kubelogin](https://azure.github.io/kubelogin/) — the `kubernetes`/`helm` providers and `kubectl` use it to obtain Entra ID tokens for the AKS API
- [kubectl](https://kubernetes.io/docs/tasks/tools/) for cluster access
- **Azure RBAC on the target scope:** the principal running `terraform apply` must be able to author and assign roles — `Microsoft.Authorization/roleDefinitions/write` **and** `roleAssignments/write` (i.e. **Owner** or **User Access Administrator**, not merely Contributor or Role Based Access Control Administrator). The module provisions Workload Identities and grants them scoped roles, and it **creates a custom least-privilege role** for the Foundry (Claude) eval backend — data-plane inference only — mirroring the AWS module's scoped IAM policy. `roleAssignments/write` alone is insufficient: the custom role definition needs `roleDefinitions/write`.

> **Note:** `terraform apply` runs `local-exec` provisioners that invoke `az aks get-credentials` (needed to `kubectl wait` for ESO CRDs and apply the ClusterSecretStore). This modifies the `~/.kube/config` of the machine running Terraform: the cluster's context is added (or refreshed) and becomes the current context.

## Usage

The `kubernetes` and `helm` providers must be configured in your root module using this module's outputs. This enables a single-pass `terraform apply` — Terraform automatically defers Kubernetes/Helm resources until after the AKS cluster is provisioned.

> **Note:** Pin the `helm` provider to `~> 2.0`. The examples below use its v2 configuration syntax (the nested `kubernetes { ... }` block); helm provider v3 changed this to a top-level `kubernetes` argument and is not yet supported.

The provider `exec` blocks below call `kubelogin get-token --login azurecli`. The `--server-id` value (`6dae42f8-4368-4678-94ff-3960e28e3630`) is the well-known, tenant-independent AKS Entra ID server application ID — it is the same for every AKS cluster.

### Full deployment (new VNet + new cluster)

```hcl
terraform {
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = "~> 4.0" }
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 2.0" }
    helm       = { source = "hashicorp/helm", version = "~> 2.0" }
  }
}

provider "azurerm" {
  features {}
}

provider "kubernetes" {
  host                   = module.ao_data_platform.aks_cluster_endpoint
  cluster_ca_certificate = module.ao_data_platform.aks_cluster_ca_certificate
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "kubelogin"
    args        = ["get-token", "--login", "azurecli", "--server-id", "6dae42f8-4368-4678-94ff-3960e28e3630"]
  }
}

provider "helm" {
  kubernetes {
    host                   = module.ao_data_platform.aks_cluster_endpoint
    cluster_ca_certificate = module.ao_data_platform.aks_cluster_ca_certificate
    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "kubelogin"
      args        = ["get-token", "--login", "azurecli", "--server-id", "6dae42f8-4368-4678-94ff-3960e28e3630"]
    }
  }
}

module "ao_data_platform" {
  source  = "monte-carlo-data/ao-data-platform/azurerm"
  version = "~> 1.0"

  location              = "eastus"
  resource_group_name   = "ao-data-platform"
  otel_collector_domain = "otel.acme.com"
  clickhouse_domain     = "clickhouse.acme.com"
  dns_zone              = "acme.com"

  helm = {
    chart_registry = "oci://registry-1.docker.io/montecarlodata"
    chart_version  = "4.0.0"

    llm_worker = {
      image_repository = "montecarlodata/ao-llm-worker"
      image_tag        = "1.1.0-azure"

      foundry = {
        # Required when deploy_charts = true — the Azure Marketplace attestation for the
        # Anthropic offer. See "Agent evaluation" for the optional overrides.
        organization_name = "Acme Inc."
        # account_name = null  # → "<cluster.name>-foundry" (a GLOBAL subdomain; set per instance)
      }
    }
  }
}
```

See [`examples/new_cluster/`](examples/new_cluster/) for a complete copy-paste starting point.

### Existing cluster

```hcl
module "ao_data_platform" {
  source  = "monte-carlo-data/ao-data-platform/azurerm"
  version = "~> 1.0"

  location = "eastus"

  cluster = {
    create                       = false
    existing_cluster_name        = "my-cluster"
    existing_resource_group_name = "my-cluster-rg"
  }

  networking = {
    create_vnet      = false
    existing_vnet_id = "/subscriptions/.../virtualNetworks/my-vnet"
    existing_subnet_ids = [
      "/subscriptions/.../subnets/aks", # [0] AKS nodes (required)
    ]
  }

  otel_collector_domain = "otel.acme.com"
  clickhouse_domain     = "clickhouse.acme.com"
  dns_zone              = "acme.com"

  helm = {
    chart_registry = "oci://registry-1.docker.io/montecarlodata"
    chart_version  = "4.0.0"

    llm_worker = {
      image_repository = "montecarlodata/ao-llm-worker"
      image_tag        = "1.1.0-azure"

      foundry = {
        # Required when deploy_charts = true — the Azure Marketplace attestation for the
        # Anthropic offer. See "Agent evaluation" for the optional overrides.
        organization_name = "Acme Inc."
        # account_name = null  # → "<cluster.name>-foundry" (a GLOBAL subdomain; set per instance)
      }
    }
  }
}
```

See [`examples/existing_cluster/`](examples/existing_cluster/) for the full configuration including provider setup.

### Infrastructure only (manage Helm separately)

```hcl
module "ao_data_platform" {
  source  = "monte-carlo-data/ao-data-platform/azurerm"
  version = "~> 1.0"

  location            = "eastus"
  resource_group_name = "ao-data-platform"

  helm = {
    deploy_charts = false
  }
}
```

When `deploy_charts = false`, Terraform provisions all Azure infrastructure and installs cluster controllers but does not deploy the `ao-data-platform` chart. Run `helm install ao-data-platform` separately using the module outputs to configure chart values.

### Restricting the AKS API endpoint

By default a new cluster's API server is reachable from anywhere. Two `cluster` fields harden this — use **one or the other** (setting both is rejected, since a private cluster has no public endpoint to allow-list).

Allow-list specific source ranges on the public endpoint:

```hcl
cluster = {
  api_server_authorized_ip_ranges = ["203.0.113.0/24"]
}
```

…**or** make the control plane fully private (no public API endpoint):

```hcl
cluster = {
  private_cluster_enabled = true
}
```

**Before restricting, account for every machine that talks to the API server** — not just operator laptops. `terraform apply` itself needs the API: the `kubernetes`/`helm` providers and this module's `local-exec` provisioners (`az aks get-credentials` + `kubectl`) all connect to it. That includes CI:

- With `api_server_authorized_ip_ranges`, include the egress CIDRs of your CI runners. Hosted runners without stable egress IPs (e.g. default cloud CI fleets) cannot be allow-listed this way and will lose access mid-pipeline.
- With `private_cluster_enabled = true`, every apply and `kubectl` invocation must reach the API over a private path: VPN, VNet peering, a private endpoint, or a runner inside the VNet.

Both fields only apply when `cluster.create = true`.

### TLS termination (Gateway API)

Whenever `helm.deploy_charts = true`, clients reach the collector and ClickHouse through a single **managed AKS Gateway** (the application-routing add-on) that terminates **publicly-trusted TLS** (Let's Encrypt, issued via DNS-01 against your zone). This is the only serving path, so `dns_zone` (plus `otel_collector_domain` / `clickhouse_domain`) is required when charts deploy — module validation enforces it. The Gateway's load balancer is **internal** (private IP) — the endpoints stay off the public internet and are reached over private connectivity (VNet / peering / VPN); "publicly-trusted" describes the certificate chain (so clients need no private-CA trust), not network exposure. The collector and ClickHouse Services are `ClusterIP` behind the Gateway, which **re-encrypts** to their in-cluster self-signed certificates (`BackendTLSPolicy` + trust-manager) — so traffic is encrypted end to end.

```hcl
module "ao_data_platform" {
  # …
  dns_zone              = "acme.com"
  otel_collector_domain = "otel.acme.com"
  clickhouse_domain     = "clickhouse.acme.com"

  gateway = {
    letsencrypt_email = "platform@acme.com"  # optional ACME contact
  }
}
```

- **L7 HTTP(S) only.** The managed Gateway is HTTP-family: agents must push **OTLP/HTTP** (not gRPC), and ClickHouse is reached over its **HTTPS interface (port 8443)**, not the native protocol.
- **`dns_zone` is required when deploying charts.** The Gateway needs a name to certificate, so a zone is mandatory whenever `helm.deploy_charts = true` (module validation enforces it). There is no self-signed / per-service-LB alternative — the Gateway is the only TLS path.
- **`letsencrypt_email`** is optional — omit it for a contactless ACME account (certificates still auto-renew).

> **Note:** during `apply` the module enables the managed Gateway API + application-routing add-on on the cluster **declaratively via the azapi provider** — no az CLI step is required for it.

### Tuning workload resources

Each managed workload (ClickHouse, OTel Collector, LLM worker) exposes optional Kubernetes resource requests/limits via `helm.<workload>.resources`. Omit a workload (or its `resources` field) to fall back to the chart's own defaults — start modest in dev, tune up for prod.

```hcl
module "ao_data_platform" {
  source  = "monte-carlo-data/ao-data-platform/azurerm"
  version = "~> 1.0"

  location              = "eastus"
  resource_group_name   = "ao-data-platform"
  otel_collector_domain = "otel.acme.com"
  clickhouse_domain     = "clickhouse.acme.com"
  dns_zone              = "acme.com"

  helm = {
    chart_registry = "oci://registry-1.docker.io/montecarlodata"
    chart_version  = "4.0.0"

    clickhouse = {
      resources = {
        requests = { cpu = "2", memory = "8Gi" }
        limits   = { cpu = "4", memory = "16Gi" }
      }
    }
    opentelemetry_collector = {
      resources = {
        requests = { memory = "2Gi" }
        limits   = { memory = "6Gi" }
      }
    }
    llm_worker = {
      foundry = {
        # Required when deploy_charts = true (Azure Marketplace attestation).
        organization_name = "Acme Inc."
      }
      resources = {
        requests = { cpu = "500m", memory = "1Gi" }
        limits   = { cpu = "2", memory = "4Gi" }
      }
    }
  }
}
```

`requests` and `limits` are maps keyed by Kubernetes resource name, so any name the chart accepts works (`cpu`, `memory`, `ephemeral-storage`, hugepages, GPUs, etc.). Either map can be omitted independently.

### Trace ingestion

Agents push **OTLP/HTTP** to the OTel Collector's endpoint (`otel_collector_domain`), reached over private connectivity. That endpoint is the managed Gateway (internal LB) terminating publicly-trusted TLS (see [TLS termination](#tls-termination-gateway-api)). The collector exports the traces to ClickHouse.

### Agent evaluation (LLM-as-judge)

The in-cluster LLM worker performs evaluation by calling **Claude on a Microsoft Foundry resource this module provisions**. When `deploy_charts = true` the module creates a Foundry (AIServices) account + project and one deployment per curated Claude model, grants the worker's managed identity a custom least-privilege role on the account — data-plane inference only — and points the chart at it (`provider = "foundry"`). The worker authenticates via Workload Identity over the account's public endpoint — Entra only, no key (`disableLocalAuth = true`).

```hcl
helm = {
  chart_registry = "oci://registry-1.docker.io/montecarlodata"
  chart_version  = "4.0.0"

  llm_worker = {
    image_repository = "montecarlodata/ao-llm-worker"
    image_tag        = "1.1.0-azure"

    foundry = {
      # Required — the organization the Anthropic model offer is attested to on the
      # Azure Marketplace (written into each deployment's modelProviderData).
      organization_name = "Acme Inc."
      # Optional overrides (defaults shown):
      # account_name     = null           # → "<cluster.name>-foundry". This is the account's
      #                                    #   GLOBAL custom subdomain — set a distinct name per
      #                                    #   instance to avoid a cross-deployment collision.
      # country_code     = "US"
      # industry         = "technology"   # lowercase
      # default_capacity = 100            # TPM ÷ 1000, per deployment
      # deployments = {                   # one Foundry deployment per Claude model
      #   haiku  = { name = "claude-haiku-4-5" }
      #   sonnet = { name = "claude-sonnet-5" }
      #   opus   = { name = "claude-opus-4-8" }
      # }
    }
  }
}
```

`foundry` is **required when `deploy_charts = true`** — `foundry.organization_name` has no default because it is the Azure Marketplace attestation for the Anthropic (pay-per-token, `GlobalStandard`) offer. Each deployment's `name` is the Claude model id and doubles as the Foundry deployment name the worker addresses; set `version` to pin a model version (null → Foundry default/latest) and `capacity` to override `default_capacity`.

Network isolation (a private endpoint locking the Foundry account off its public endpoint over `privatelink.cognitiveservices.azure.com`) is a future follow-up; today the worker reaches the account over its public endpoint with Entra auth.

### Read-only ClickHouse user

Set `helm.clickhouse.readonly_user = { enabled = true }` to provision a SELECT-only ClickHouse user — SQL username `readonly_user`, `profile: readonly`. When `enabled = true`, the module:

- Generates a 32-character random password (or uses a caller-supplied `clickhouse_passwords.readonly_user` instead) and stores it as a Key Vault secret named `clickhouse-readonly-user`.
- Extends the External Secrets Operator managed identity's Key Vault access so ESO can read the new secret.
- Forwards `clickhouse.readonlyUser.{enabled, externalSecret.*}` into the `ao-data-platform` chart values; the chart provisions the SQL user and a second ExternalSecret that syncs the password from Key Vault into K8s.

The provisioned secret ID is exposed as `clickhouse_readonly_user_credentials_secret_id`.

The module's overall chart floor is **`ao-data-platform` chart >= 4.0.0** (the multi-cloud chart line carrying the required `gateway.provider`/`foundry`/`keeper` shapes). The `readonlyUser` values key itself landed earlier (chart 1.2.0), but the module requires 4.0.0 regardless. Charts older than 1.2.0 silently ignore the `clickhouse.readonlyUser` values key — the Key Vault secret is created by terraform, but no SQL user is provisioned by the chart.

Leave `helm.clickhouse.readonly_user` unset (or `null`) to disable; existing consumers are unaffected.

### Dedicated ClickHouse & Keeper node pools

For a module-created cluster (`cluster.create = true`) with `helm.deploy_charts = true`, the module runs ClickHouse on a **zoned topology**: one dedicated, zone-pinned node pool per `clickhouse_zones` entry, plus a Keeper quorum on its own per-zone pools. `clickhouse_zones` and `keeper_zones` are **required** on this path — there is no single-node layout. A single zone with `clickhouse_replica_count = 1` is the low-cost dev floor; grow by appending zones and raising the replica count.

```hcl
# Production: replicas across three zones, backed by a 3-voter Keeper quorum.
clickhouse_zones         = ["1", "2", "3"] # one dedicated ClickHouse node pool per zone
clickhouse_replica_count = 3               # <= length(clickhouse_zones)
keeper_zones             = ["1", "2", "3"] # odd voter count; dedicated Keeper node pools

# Dev floor (single zone, one replica, one voter):
#   clickhouse_zones = ["1"]
#   keeper_zones     = ["1"]
#   clickhouse_replica_count = 1
```

When both conditions hold, the module:

- Creates one single-node, zone-pinned ClickHouse pool per `clickhouse_zones` entry (keyed `ch<z>`) and one Keeper voter pool per `keeper_zones` entry (keyed `keeper<z>`). Managed disks are zone-locked, so each replica/voter lives in its own zone and the chart's hard topology spread lands one per zone.
- Applies a `dedicated=clickhouse:NoSchedule` taint to the ClickHouse pools (and `dedicated=keeper:NoSchedule` to the Keeper pools) so only tolerating pods land there, and sets the matching `nodeSelector` + `tolerations` on the helm release automatically. No manual helm-values plumbing required.
- Leaves the main node pool at its default size of 2 — the stateless tier (OTel, llm-worker, controllers) still benefits from a 2-node HA floor. Set `cluster.main_node_pool_size = 1` to opt into a cost-shrunk single-node main pool when HA isn't a requirement.

This enforces scheduling separation between ClickHouse, Keeper, and the controllers that would otherwise compete for their nodes. DaemonSets continue to co-locate on every node by design — they tolerate the taints and are required wherever a node exists.

Key variables:

- **`clickhouse_zones`** — one single-node, zone-pinned ClickHouse pool per entry. The list length is the ceiling for `clickhouse_replica_count`.
- **`clickhouse_replica_count`** — replicas requested from the chart (`clickhouse.replicasCount`). Defaults to `1` so a chart bump never silently scales replicas against not-yet-replicated tables. Raising above `1` needs a replicated-schema chart (`>= 3.0.0`) and cannot exceed `length(clickhouse_zones)`.
- **`keeper_zones`** — dedicated per-zone Keeper node pools (one voter per zone). Quorum needs an **odd** voter count across distinct zones: `3` tolerates losing one zone (2 of 3 remain), `1` for dev. The length is the single source of truth for both the voter node pools and the chart's `keeper.replicasCount`, so they cannot drift.
- **`keeper_node_pool`** — sizing for those Keeper pools: `vm_size` (non-burstable by default — a throttled voter risks spurious leader elections; avoid B-series), and `storage_size` / `storage_class` for the Keeper PVC.
- **`clickhouse_node_pool`** — `vm_size` for each ClickHouse node (defaults to `Standard_E8s_v5`).

For existing clusters (`cluster.create = false`), the module does not manage these pools and the zoned variables must be empty. Attach tainted per-zone node pools out-of-band (`dedicated=clickhouse:NoSchedule` / `dedicated=keeper:NoSchedule`) and pass matching `nodeSelector` + `tolerations` to the chart via your own helm release values.

### ClickHouse storage class

This module creates a dedicated `clickhouse-premium-v2` StorageClass backed by Azure Disk (`disk.csi.azure.com`, Premium SSD v2 (`PremiumV2_LRS`), `cachingMode: None`). The ClickHouse StatefulSet uses it by default (`clickhouse_storage_class`). It is hardened for stateful data:

- **`reclaimPolicy: Retain`** — deleting the ClickHouse PVC leaves the backing managed disk intact, so data survives an accidental claim deletion (the disk must then be cleaned up or re-attached manually).
- **`volumeBindingMode: WaitForFirstConsumer`** — the disk is provisioned in the same zone as the pod that mounts it, keeping it co-located with its dedicated per-zone node pool.
- **Tunable performance** — IOPS and throughput are set via `storage_class_clickhouse_premiumv2` (`iops` default 3000, bounds 3000–80000; `throughput` MB/s default 125, bounds 125–1200). The defaults are the PremiumV2 free baseline; higher values are billed.

> **PremiumV2 availability varies by region/zone.** Premium SSD v2 is not offered in every region or availability zone — verify support in the target region/zone before deploying (or point `clickhouse_storage_class` at a class that is available there).

A StatefulSet's `volumeClaimTemplates.storageClassName` is immutable, so switching a live ClickHouse StatefulSet to a different class is rejected by the Kubernetes API and fails the Helm upgrade (non-destructive — ClickHouse keeps running on its existing volume). To gain `Retain` protection on an already-provisioned volume without a StatefulSet rebuild, patch the live PV directly (this field *is* mutable):

```bash
kubectl patch pv <pv-name> -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
```

To use a StorageClass you manage outside this module, set `clickhouse_storage_class` to its name (the module will not create it — it must already exist in the cluster, or the ClickHouse PVC stays `Pending`).

## Inputs

| Name | Type | Default | Description |
|------|------|---------|-------------|
| `location` | `string` | required | Azure region to deploy into (e.g. `eastus`) |
| `resource_group_name` | `string` | `"ao-data-platform"` | Name of the resource group the module creates and deploys into. When `cluster.create = false`, set `cluster.existing_resource_group_name` instead. |
| `tags` | `map(string)` | `{}` | Tags applied to every taggable Azure resource the module creates |
| `cluster.create` | `bool` | `true` | Create a new AKS cluster (`true`) or target an existing one (`false`) |
| `cluster.name` | `string` | `"monte-carlo"` | Name of the cluster to create |
| `cluster.existing_cluster_name` | `string` | `null` | Required when `cluster.create = false` |
| `cluster.existing_resource_group_name` | `string` | `null` | Resource group of the existing cluster; required when `cluster.create = false` |
| `cluster.vm_size` | `string` | `"Standard_D4s_v5"` | VM SKU for the main node pool |
| `cluster.api_server_authorized_ip_ranges` | `list(string)` | `[]` | CIDR ranges allowed to reach the public API endpoint (`[]` = unrestricted). Include the egress CIDRs of every machine that runs Terraform or kubectl. See "Restricting the AKS API endpoint". Only applies when `cluster.create = true`. |
| `cluster.private_cluster_enabled` | `bool` | `false` | Make the control plane fully private (no public API endpoint). Every machine running Terraform/kubectl must then reach the API over a private path. Only applies when `cluster.create = true`. |
| `cluster.main_node_pool_size` | `number` | `null` (resolves to 2) | Optional explicit size for the main node pool. When `null`, resolves to `2` — a 2-node HA floor on the stateless tier. Set to `1` for a cost-shrunk single-node main pool. Validated to `[1, 10]` when set. |
| `cluster.main_node_pool_max_size` | `number` | `null` (resolves to 10) | Autoscaler ceiling for the main node pool. When `null`, resolves to `10`. Lower it to keep autoscale within a constrained per-family / regional vCPU quota. Must be `>= main_node_pool_size`. |
| `kubernetes_version` | `string` | `"1.35"` | Kubernetes version for the AKS cluster, pinned (not "latest") so upgrades are deliberate, reviewable changes. Keep on a version with standard (non-LTS-only) support. Only applies when `cluster.create = true`. See "Cluster versioning & upgrades". |
| `clickhouse_node_pool` | `object` | `{}` (all defaults) | Sizing for the dedicated ClickHouse node pools. Shape: `{ vm_size = optional(string, "Standard_E8s_v5") }` — the VM SKU for each per-zone ClickHouse node. The pools are auto-created when `helm.deploy_charts = true` AND `cluster.create = true` — see "Dedicated ClickHouse & Keeper node pools". Has no effect when `cluster.create = false`. |
| `clickhouse_zones` | `list(string)` | `[]` | Availability zones for the dedicated per-zone ClickHouse node pools (one single-node, zone-locked pool per entry); its length is the ceiling for `clickhouse_replica_count`. **Required (non-empty) when `cluster.create = true`** — a single zone (e.g. `["1"]`) with `clickhouse_replica_count = 1` is the low-cost dev floor. Must be empty when `cluster.create = false`. See "Dedicated ClickHouse & Keeper node pools". |
| `clickhouse_replica_count` | `number` | `1` | ClickHouse replicas requested from the chart (`clickhouse.replicasCount`). Defaults to `1` so a chart bump never silently scales replicas against not-yet-replicated tables. Raising above `1` needs a replicated-schema chart (`>= 3.0.0`) and cannot exceed `length(clickhouse_zones)`. See "Dedicated ClickHouse & Keeper node pools". |
| `keeper_zones` | `list(string)` | `[]` | Availability zones for the dedicated per-zone ClickHouse Keeper node pools (one voter per zone). Must be an **odd** count across distinct zones (quorum): `3` tolerates one zone loss, `1` for dev. The length drives both the voter pools and the chart's `keeper.replicasCount`. **Required (non-empty) when `cluster.create = true`**; must be empty when `cluster.create = false`. See "Dedicated ClickHouse & Keeper node pools". |
| `keeper_node_pool` | `object` | `{}` (all defaults) | Sizing for the dedicated Keeper node pools. Shape: `{ vm_size = optional(string, "Standard_D2as_v4"), storage_size = optional(string, "10Gi"), storage_class = optional(string, "managed-csi") }`. `vm_size` is non-burstable by default (a throttled voter risks spurious leader elections). `storage_*` configure the Keeper PVC. No `replica_count` — the voter count derives from `keeper_zones`. |
| `networking.create_vnet` | `bool` | `true` | Create a new VNet or use an existing one |
| `networking.vnet_address_space` | `list(string)` | `["10.18.0.0/16"]` | Address space for the created VNet. The default is a placeholder meant to be overridden — pick a range that doesn't collide with your existing networks. Only applies when `create_vnet = true` |
| `networking.subnet_prefixes` | `list(string)` | `["10.18.1.0/24"]` | Subnet prefixes for the created VNet (`[0]` = the AKS node subnet); must sit inside `vnet_address_space`. Override together with it |
| `networking.existing_vnet_id` | `string` | `null` | Required when `create_vnet = false` |
| `networking.existing_subnet_ids` | `list(string)` | `[]` | Required when `create_vnet = false`. `[0]` = the AKS node subnet. |
| `otel_collector_domain` | `string` | `null` | Hostname for the OTel Collector (a listener on the managed Gateway's internal LB with a Let's Encrypt cert; reached over private connectivity). See "TLS termination". |
| `clickhouse_domain` | `string` | `null` | Hostname for ClickHouse (HTTPS interface, port 8443; a listener on the managed Gateway's internal LB). |
| `dns_zone` | `string` | `null` | Azure DNS zone name; enables automatic DNS records and the cert-manager/external-dns managed identities. **Required when `helm.deploy_charts = true`** (module validation enforces it) — the managed Gateway needs a zone to issue Let's Encrypt TLS. |
| `dns_zone_resource_group_name` | `string` | `null` | Resource group of the Azure DNS zone; defaults to `resource_group_name` when unset |
| `gateway` | `object` | `{}` (all defaults) | Managed AKS Gateway API on an **internal** LB, terminating publicly-trusted TLS (Let's Encrypt). Shape: `{ letsencrypt_email = optional(string), allowed_source_ranges = optional(list(string)) }`. The managed Gateway is the **only** serving path: it is active whenever `helm.deploy_charts = true`, which is why `dns_zone` (plus `otel_collector_domain` / `clickhouse_domain`) is required then. `letsencrypt_email` is an optional ACME contact. `allowed_source_ranges` restricts the Gateway's internal LB (rendered as the `azure-allowed-ip-ranges` annotation): `null` = no restriction; `[]` = VNet address space only; `["x.x.x.x/n", …]` = VNet space **plus** the listed ranges (the VNet space is always folded in when a restriction is in effect). A single unioned list, since the Gateway shares one LB. See "TLS termination". |
| `clickhouse_ttl_days` | `number` | `30` | ClickHouse data retention TTL in days |
| `clickhouse_storage_class` | `string` | `"clickhouse-premium-v2"` | Name of the StorageClass the ClickHouse StatefulSet requests. Defaults to `clickhouse-premium-v2` (the dedicated `Retain` Premium SSD v2 class this module creates). A StatefulSet's `storageClassName` is immutable, so an existing deployment must stay on its original class. May also name any StorageClass managed out-of-band (the module will not create it). See "ClickHouse storage class". |
| `storage_class_clickhouse_premiumv2` | `object` | `{}` (all defaults) | Tunable performance for the dedicated `clickhouse-premium-v2` (PremiumV2_LRS) StorageClass. Shape: `{ iops = optional(number, 3000), throughput = optional(number, 125) }`. `iops` maps to `DiskIOPSReadWrite` (bounds 3000–80000); `throughput` is MB/s mapped to `DiskMBpsReadWrite` (bounds 125–1200). Defaults are the PremiumV2 free baseline; higher values are billed. PremiumV2 availability varies by region/zone — verify support before raising. |
| `helm.deploy_charts` | `bool` | `true` | Deploy the `ao-data-platform` chart from Terraform |
| `helm.chart_registry` | `string` | `null` | OCI registry URL for the `ao-data-platform` chart (e.g. `oci://registry-1.docker.io/montecarlodata`). Required when `deploy_charts = true`. |
| `helm.chart_version` | `string` | `null` | Version of the `ao-data-platform` chart to deploy. Required when `deploy_charts = true`. **Requires chart `>= 4.0.0`** — the multi-cloud chart line the module targets: it renders the required `gateway.provider = "azure"`, `llmWorker.provider = "foundry"` (+ `llm_worker.foundry`), `keeper`, and `clickhouse.replicasCount` shapes, so an older chart yields a silent half-wired release. The floor is documentation, not a validation (dev-prerelease/local-path pins aren't cleanly semver-comparable). |
| `helm.install_cert_manager` | `bool` | `true` | Skip if cert-manager is already installed |
| `helm.install_external_secrets_operator` | `bool` | `true` | Skip if ESO is already installed |
| `helm.install_external_dns` | `bool` | `true` | Skip if external-dns is already installed, or set `false` to manage DNS records out-of-band |
| `helm.llm_worker.foundry` | `object` | `null` | Module-provisioned Microsoft Foundry (Claude) eval backend. **Required when `helm.deploy_charts = true`.** Shape: `{ organization_name = string, account_name = optional(string), country_code = optional(string, "US"), industry = optional(string, "technology"), default_capacity = optional(number, 100), deployments = optional(map({ name = string, version = optional(string), capacity = optional(number) })) }`. See "Agent evaluation". |
| `helm.llm_worker.foundry.organization_name` | `string` | required | Organization the Anthropic model offer is attested to on the Azure Marketplace (written into each deployment's `modelProviderData`). |
| `helm.llm_worker.foundry.account_name` | `string` | `null` | Foundry account name; defaults to `"<cluster.name>-foundry"` when null. It is also the account's **custom subdomain**, so it must be **globally unique across Azure** — override it per instance to avoid a `CustomDomainInUse` collision. |
| `helm.llm_worker.foundry.country_code` | `string` | `"US"` | Marketplace attestation country code. |
| `helm.llm_worker.foundry.industry` | `string` | `"technology"` | Marketplace attestation industry (lowercase). |
| `helm.llm_worker.foundry.default_capacity` | `number` | `100` | Default `GlobalStandard` capacity (TPM ÷ 1000) for deployments that don't set their own. |
| `helm.llm_worker.foundry.deployments` | `map(object)` | haiku/sonnet/opus | Claude deployments to create. Each: `name` (Claude model id, also the Foundry deployment name), `version` (null → Foundry default/latest), `capacity` (falls back to `default_capacity`). |
| `helm.llm_worker.image_repository` | `string` | `"montecarlodata/ao-llm-worker"` | LLM-worker container image repository |
| `helm.llm_worker.image_tag` | `string` | `"latest-azure"` | LLM-worker container image tag. Pin to a released tag (e.g. `1.1.0-azure`) for production. |
| `helm.clickhouse.storage_size` | `string` | `"500Gi"` | PersistentVolumeClaim size for the ClickHouse StatefulSet. Passed through to the `ao-data-platform` chart. |
| `helm.clickhouse.resources` | `object` | `null` | Kubernetes resource requests/limits for the ClickHouse pods. Shape: `{ requests = map(string), limits = map(string) }`. Omit to use chart defaults. |
| `helm.clickhouse.readonly_user` | `object` | `null` | Optionally provisions a second SELECT-only ClickHouse user. Shape: `{ enabled = bool }`. Omit (or `null`) to disable. |
| `helm.clickhouse.admin` | `object` | `{}` (disabled) | Gated break-glass ClickHouse superuser. Shape: `{ enabled = optional(bool, false) }`. When `enabled = true` the module creates the `clickhouse-admin` Key Vault secret, extends the ESO managed identity's Key Vault access, and provisions the chart's `admin` SQL user against the ESO-synced password — reachable only via pod-exec (the chart's loopback-only `admin.networksIp` default). Off by default; the secret and grant only exist when enabled. Its secret ID is exposed as `clickhouse_admin_credentials_secret_id`. |
| `helm.opentelemetry_collector.resources` | `object` | `null` | Kubernetes resource requests/limits for the OTel Collector pods. Same shape as `helm.clickhouse.resources`. Omit to use chart defaults. |
| `helm.llm_worker.resources` | `object` | `null` | Kubernetes resource requests/limits for the LLM-worker pods. Same shape as `helm.clickhouse.resources`. Omit to use chart defaults. |
| `clickhouse_passwords` | `object` (sensitive) | `{}` (all auto-generated) | Passwords for the ClickHouse SQL users. Shape: `{ admin = optional(string), otel = optional(string), schema_owner = optional(string), llm_worker = optional(string), monte_carlo = optional(string), readonly_user = optional(string) }`. Any field left null is auto-generated. Marked `sensitive` — supply via a `.tfvars` file or `TF_VAR_clickhouse_passwords`. Stored in Key Vault and synced into the cluster by ESO; never passed through Helm values. Values remain readable in Terraform state — protect state accordingly. |

## Outputs

| Name | Description |
|------|-------------|
| `aks_cluster_name` | Cluster name — use with `az aks get-credentials` |
| `aks_cluster_endpoint` | AKS control plane endpoint; use to configure the `kubernetes`/`helm` providers |
| `aks_cluster_ca_certificate` | PEM-encoded cluster CA certificate; use with `aks_cluster_endpoint` to configure the `kubernetes` and `helm` providers |
| `montecarlo_namespace` | Kubernetes namespace where all pipeline components (ClickHouse, OTel Collector, MC Agent) are installed |
| `oidc_issuer_url` | AKS OIDC issuer URL (used by Workload Identity federated credentials) |
| `key_vault_uri` | URI of the Key Vault holding the ClickHouse credentials |
| `llm_worker_identity_client_id` | Client ID of the LLM Worker pods' user-assigned managed identity (Workload Identity). Null when charts are not deployed |
| `clickhouse_admin_credentials_secret_id` | Key Vault secret ID for the ClickHouse admin password |
| `clickhouse_otel_credentials_secret_id` | Key Vault secret ID for the ClickHouse otel user password |
| `clickhouse_schema_owner_credentials_secret_id` | Key Vault secret ID for the ClickHouse schema_owner user password |
| `clickhouse_llm_worker_credentials_secret_id` | Key Vault secret ID for the ClickHouse llm_worker user password |
| `clickhouse_monte_carlo_credentials_secret_id` | Key Vault secret ID for the ClickHouse monte_carlo user password — retrieve and provide to MC during onboarding |
| `clickhouse_readonly_user_credentials_secret_id` | Key Vault secret ID for the ClickHouse `readonly_user` password. Null when `helm.clickhouse.readonly_user` is disabled. |
| `clickhouse_node_pools` | Dedicated per-zone ClickHouse node pools when active, keyed by pool name (`ch<z>`) → `{ zone, vm_size }`. Null when not active. Useful for verifying the resolved zones during plan/apply review. |
| `foundry_account_name` | Name of the provisioned Microsoft Foundry (Claude) account — also its custom subdomain and the worker's `ANTHROPIC_FOUNDRY_RESOURCE`. Null when charts are not deployed. |
| `foundry_account_id` | ARM resource ID of the provisioned Foundry account. Null when charts are not deployed. |
| `foundry_project_name` | Name of the Foundry project (portal workspace) created under the account. Null when charts are not deployed. |
| `foundry_project_id` | ARM resource ID of the Foundry project — the value a consumer can't reconstruct (e.g. to scope diagnostics/RBAC to the project). Null when charts are not deployed. |

## After Deployment

Configure kubectl access:

```bash
az aks get-credentials --resource-group <resource_group_name> --name <aks_cluster_name>
```

Retrieve the ClickHouse credentials for MC onboarding:

```bash
az keyvault secret show \
  --id <clickhouse_monte_carlo_credentials_secret_id> \
  --query value --output tsv
```

## Cluster versioning & upgrades

The Kubernetes version is pinned in the module (`kubernetes_version`) rather than tracking "latest", so every upgrade is a deliberate, reviewable change in a plan rather than drift on an unrelated apply.

To upgrade, bump `kubernetes_version` and apply — AKS upgrades the control plane one minor version at a time, then rolls the node pools to a matching node image. Upgrade on a regular cadence so you stay within AKS's supported-version window.

**Node-image upgrades.** The module pins `node_os_upgrade_channel = "None"`, so AKS never auto-upgrades node images out of band. Node-image upgrades are instead opt-in and Terraform-driven: set/change `node_image_upgrade_token` (empty by default) and apply to upgrade the **default (stateless) pool** to the latest node image. Nothing happens on a fresh apply — the upgrade action only exists once the token is set.

**Dedicated ClickHouse & Keeper pools.** ClickHouse and Keeper are zone-locked StatefulSets whose nodes cannot be drained automatically — evicting a stateful pod is blocked by its PodDisruptionBudget. The Terraform-driven upgrade above therefore excludes the ClickHouse/Keeper pools; their node images must be upgraded **manually in a maintenance window**. With the zoned topology ([Dedicated ClickHouse & Keeper node pools](#dedicated-clickhouse--keeper-node-pools)), the per-zone pools can be upgraded one zone at a time while the remaining replicas serve, so there is no full outage.

## Development

```bash
make validate       # fmt check + validate (CI pipeline)
make test           # variable-validation tests (requires Terraform >= 1.7)
```

`make test` runs `terraform test` against `tests/*.tftest.hcl`, covering the input safety nets using `mock_provider`. The module itself stays at `required_version >= 1.3`; the test floor is a dev-tool requirement only.

To release a new version, create and push a tag: `git tag v0.1.0 && git push origin v0.1.0`

## License

See [LICENSE](LICENSE).

## Security

See [SECURITY.md](SECURITY.md).
