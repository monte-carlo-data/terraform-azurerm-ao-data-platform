# AO Data Platform — Existing Cluster Example

Deploys ClickHouse + the OTel Collector into an existing AKS cluster. No new VNet
or cluster is created.

## Prerequisites

- [Terraform](https://www.terraform.io/downloads.html) >= 1.3
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) (`az login`)
- [kubelogin](https://azure.github.io/kubelogin/)
- The existing cluster must have the **OIDC issuer** and **Workload Identity** enabled,
  and the identity running Terraform needs **cluster-admin** on it (an Azure-RBAC role
  assignment such as "Azure Kubernetes Service RBAC Cluster Admin", or AAD admin group).
- **For the managed Gateway TLS path** (active whenever charts deploy — `dns_zone` is required then, see below): the
  cluster must have the **Gateway API** and **application-routing Istio** add-ons enabled
  out-of-band. The module enables these automatically only for clusters it *creates*, so an
  existing cluster needs them turned on first:

  ```bash
  az aks update -g <rg> -n <cluster> --enable-gateway-api
  az aks update -g <rg> -n <cluster> --enable-app-routing-istio
  ```

## Usage

Create a `terraform.tfvars`:

```hcl
location                     = "eastus"
existing_cluster_name        = "my-cluster"
existing_resource_group_name = "my-cluster-rg"
existing_vnet_id             = "/subscriptions/.../virtualNetworks/my-vnet"
existing_subnet_ids          = ["/subscriptions/.../subnets/aks"]
otel_collector_domain        = "otel.acme.com"
clickhouse_domain            = "clickhouse.acme.com"
chart_version                = "4.0.0"

# llm_worker_image_tag = "1.1.0-azure"  # pin to a released tag instead of the default "latest-azure"

# Required when deploying charts. dns_zone drives the managed Gateway (internal LB +
# publicly-trusted Let's Encrypt TLS), which is the only serving path. Set
# dns_zone_resource_group_name when the zone is in a
# different resource group than the cluster (it defaults to the cluster's RG).
dns_zone                     = "acme.com"
dns_zone_resource_group_name = "dns"

# Required — eval (LLM-as-judge) runs against Claude on a Microsoft Foundry resource the
# module provisions. organization_name is the org the Anthropic model offer is attested to
# on the Azure Marketplace. account_name is the Foundry account's custom subdomain, so it
# must be globally unique across Azure — pick a distinct name per deployment.
foundry_organization_name = "Acme Inc."
foundry_account_name      = "acme-ao-foundry"
```

```bash
terraform init
terraform apply
```
