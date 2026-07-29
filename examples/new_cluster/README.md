# AO Data Platform — New Cluster Example

Creates a new VNet, AKS cluster, and deploys **zoned ClickHouse** (a Keeper quorum plus
zonal replicas) + the OTel Collector. Edit the `keeper_zones` / `clickhouse_zones` /
`clickhouse_replica_count` in `main.tf` to change the topology. A created cluster always
runs the zoned topology; for a low-cost dev footprint use a single zone with
`clickhouse_replica_count = 1` (`clickhouse_zones = ["1"]`, `keeper_zones = ["1"]`).

## Prerequisites

- [Terraform](https://www.terraform.io/downloads.html) >= 1.3
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) (`az login`), used for cluster access. During `apply` the module enables the managed Gateway API + application-routing **Istio** add-on on the new cluster **declaratively via the azapi provider** — no az CLI step is required for it.
- [kubelogin](https://azure.github.io/kubelogin/) (used by the kubernetes/helm providers)

## Usage

Create a `terraform.tfvars`:

```hcl
location              = "eastus"
resource_group_name   = "ao-data-platform"
otel_collector_domain = "otel.acme.com"
clickhouse_domain     = "clickhouse.acme.com"
chart_version         = "4.0.0"

# Required when deploying charts. dns_zone drives the managed Gateway (internal LB +
# publicly-trusted Let's Encrypt TLS), which is the only serving path. Set
# dns_zone_resource_group_name when the zone is in a different RG than the one this example
# creates (the common case).
dns_zone                     = "acme.com"
dns_zone_resource_group_name = "dns"

# llm_worker_image_tag = "1.1.0-azure"  # pin to a released tag instead of the default "latest-azure"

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

After apply, configure kubectl:

```bash
az aks get-credentials --resource-group <resource_group_name> --name $(terraform output -raw aks_cluster_name)
kubelogin convert-kubeconfig -l azurecli
```
