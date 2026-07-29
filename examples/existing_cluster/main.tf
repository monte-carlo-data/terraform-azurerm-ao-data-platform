# Example: Deploy to an existing AKS cluster
#
# Terraform provisions, into the existing cluster:
#   - the montecarlo namespace + all pipeline components
#   - user-assigned managed identities + federated credentials (Workload Identity)
#   - ClickHouse passwords in Key Vault + the ESO ClusterSecretStore
#   - cert-manager, External Secrets Operator, (external-dns when dns_zone is set),
#     and the ao-data-platform chart
#
# No new VNet or AKS cluster is created. The existing cluster must have OIDC
# issuer + Workload Identity enabled.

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

  location = var.location

  cluster = {
    create                       = false
    existing_cluster_name        = var.existing_cluster_name
    existing_resource_group_name = var.existing_resource_group_name
  }

  # NOTE: the module-managed zoned ClickHouse topology (keeper_zones / clickhouse_zones) is
  # NOT available on an existing cluster — the module creates the dedicated per-zone
  # Keeper/ClickHouse node pools only for clusters it creates (cluster.create = true).
  # To run HA here, attach tainted per-zone node pools (dedicated=keeper /
  # dedicated=clickhouse) out-of-band and wire scheduling through your own chart
  # values. See the new_cluster example for the module-managed HA topology.

  networking = {
    create_vnet         = false
    existing_vnet_id    = var.existing_vnet_id
    existing_subnet_ids = var.existing_subnet_ids
  }

  # dns_zone is required because this example deploys charts (helm.deploy_charts defaults to
  # true): the managed Gateway (internal LB + publicly-trusted Let's Encrypt TLS) is the only
  # serving path and needs a zone to certificate.
  otel_collector_domain        = var.otel_collector_domain
  clickhouse_domain            = var.clickhouse_domain
  dns_zone                     = var.dns_zone
  dns_zone_resource_group_name = var.dns_zone_resource_group_name

  helm = {
    chart_registry = var.chart_registry
    chart_version  = var.chart_version

    # If any controller is already installed in the cluster, set the matching
    # flag to false to skip reinstalling it.
    # install_cert_manager              = false
    # install_external_secrets_operator = false
    # install_external_dns              = false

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
  description = "Azure region of the existing cluster."
  type        = string
}

variable "existing_cluster_name" {
  description = "Name of the existing AKS cluster to deploy into."
  type        = string
}

variable "existing_resource_group_name" {
  description = "Resource group of the existing AKS cluster."
  type        = string
}

variable "existing_vnet_id" {
  description = "ID of the existing VNet the cluster runs in."
  type        = string
}

variable "existing_subnet_ids" {
  description = "IDs of the existing subnet(s) the cluster node pools use (at least one)."
  type        = list(string)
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
  description = "Resource group of the Azure DNS zone. Defaults to the cluster's resource group when unset — set this when the zone lives in a different RG."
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

output "montecarlo_namespace" {
  value = module.ao_data_platform.montecarlo_namespace
}

output "clickhouse_monte_carlo_credentials_secret_id" {
  description = "Key Vault secret ID for the ClickHouse monte_carlo user password. Retrieve and provide to Monte Carlo to configure the MC Agent connection."
  value       = module.ao_data_platform.clickhouse_monte_carlo_credentials_secret_id
}
