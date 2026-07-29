# Example: Full deployment — new VNet, new AKS cluster, ClickHouse, OTel Collector
#
# After apply:
#   az aks get-credentials --resource-group <resource_group_name> --name <aks_cluster_name output>
#   kubelogin convert-kubeconfig -l azurecli

terraform {
  required_version = ">= 1.3"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.0"
    }
  }
}

provider "azurerm" {
  features {}
}

# The kubernetes/helm providers authenticate to the AKS API with kubelogin
# (azurecli login mode). The --server-id is the well-known, tenant-independent
# AKS Entra ID server application ID. kubelogin must be installed locally.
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
  # When using this example outside the repo, replace with the published source:
  #   source  = "monte-carlo-data/ao-data-platform/azurerm"
  #   version = "~> 1.0"
  source = "../../"

  location            = var.location
  resource_group_name = var.resource_group_name

  # Use the default cluster name "monte-carlo" and create a new VNet + cluster.

  # Zoned ClickHouse topology (required for a module-created cluster): a Keeper quorum plus
  # replicated ClickHouse spread across availability zones, so the platform survives
  # losing a node — or a whole zone — without data loss. The module creates one
  # dedicated, zone-pinned node pool per entry (Azure managed disks are zone-locked).
  #   - keeper_zones: an odd number of voters across distinct zones for quorum (3
  #     tolerates one zone loss); the list length also sets the chart's Keeper count.
  #   - clickhouse_zones: one replica per zone; the length is the ceiling for
  #     clickhouse_replica_count.
  # Adjust the zone lists to zones your region/subscription offers. For a low-cost dev
  # install use a single zone with clickhouse_replica_count = 1 (keeper_zones = ["1"],
  # clickhouse_zones = ["1"]); grow by appending zones and raising the replica count.
  keeper_zones             = ["1", "2", "3"]
  clickhouse_zones         = ["1", "2"]
  clickhouse_replica_count = 2

  otel_collector_domain = var.otel_collector_domain
  clickhouse_domain     = var.clickhouse_domain

  # Azure DNS zone. Required here because this example deploys charts (helm.deploy_charts
  # defaults to true): the managed Gateway (internal LB + publicly-trusted Let's Encrypt TLS)
  # is the only serving path and needs a zone to certificate. external-dns publishes the
  # hostnames above. Set dns_zone_resource_group_name when the zone is in a different RG than
  # the one this example creates (the common case).
  dns_zone                     = var.dns_zone
  dns_zone_resource_group_name = var.dns_zone_resource_group_name

  helm = {
    chart_registry = var.chart_registry
    chart_version  = var.chart_version

    # Eval (LLM-as-judge) runs against Claude on a Microsoft Foundry resource the
    # module provisions. foundry.organization_name attests the Anthropic Marketplace
    # offer and is required whenever charts deploy.
    llm_worker = {
      image_repository = var.llm_worker_image_repository
      image_tag        = var.llm_worker_image_tag
      foundry = {
        organization_name = var.foundry_organization_name
        # account_name is the account's custom subdomain, so it must be GLOBALLY
        # unique across Azure. Left null it defaults to "<cluster.name>-foundry",
        # which collides with any other instance sharing that cluster name — so
        # give each deployment a distinct name.
        account_name = var.foundry_account_name
        # By default the module creates one deployment per curated model (Claude
        # Haiku 4.5 / Sonnet 5 / Opus 4.8) at capacity 100 (TPM ÷ 1000). Set
        # `deployments` / `default_capacity` to scope this to the Claude TPM quota
        # granted in your subscription if that default exceeds it.
      }
    }
  }
}

variable "location" {
  description = "Azure region to deploy into."
  type        = string
  default     = "eastus"
}

variable "resource_group_name" {
  description = "Name of the resource group to create and deploy into."
  type        = string
  default     = "ao-data-platform"
}

variable "otel_collector_domain" {
  description = "Domain name for the OTel Collector endpoint (e.g. \"otel.acme.com\")."
  type        = string
  default     = null
}

variable "clickhouse_domain" {
  description = "Domain name for the ClickHouse endpoint (e.g. \"clickhouse.acme.com\")."
  type        = string
  default     = null
}

variable "dns_zone" {
  description = "Azure DNS zone name for the hostnames above. Required when deploying charts (this example does): the managed Gateway needs it to issue Let's Encrypt TLS."
  type        = string
  default     = null
}

variable "dns_zone_resource_group_name" {
  description = "Resource group of the Azure DNS zone. Defaults to this example's resource_group_name when unset — set it when the zone lives in a different RG (the common case, since this example creates a fresh RG)."
  type        = string
  default     = null
}

variable "chart_registry" {
  description = "OCI registry URL for the ao-data-platform chart."
  type        = string
  default     = "oci://registry-1.docker.io/montecarlodata"
}

variable "chart_version" {
  description = "Version of the ao-data-platform chart to deploy."
  type        = string
}

variable "llm_worker_image_repository" {
  description = "Container image repository for the llm-worker."
  type        = string
  default     = "montecarlodata/ao-llm-worker"
}

variable "llm_worker_image_tag" {
  description = "Container image tag for the llm-worker."
  type        = string
  # "latest-azure" is mutable — pin to a released tag (e.g. "1.1.0-azure") for reproducible/secure deploys.
  default = "latest-azure"
}

variable "foundry_organization_name" {
  description = "Organization the Anthropic model offer is attested to on the Azure Marketplace. Required — the module provisions a Microsoft Foundry (Claude) eval backend when charts deploy."
  type        = string
}

variable "foundry_account_name" {
  description = "Name of the Foundry (AIServices) account the module provisions. It is also the account's custom subdomain (<name>.services.ai.azure.com), so it must be GLOBALLY unique across Azure. Required here to avoid the shared default \"<cluster.name>-foundry\", which collides between instances."
  type        = string
}

output "aks_cluster_name" {
  value = module.ao_data_platform.aks_cluster_name
}

output "clickhouse_monte_carlo_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse monte_carlo user password. Retrieve and provide to Monte Carlo to configure the MC Agent connection."
  value       = module.ao_data_platform.clickhouse_monte_carlo_credentials_secret_id
}
