locals {
  # az/kubelogin kubeconfig bootstrap shared by the create-time kubectl provisioners below.
  # The interpolated RG/cluster names are validated to a shell-inert charset (variables.tf), so
  # they cannot break out of the single quotes. The destroy-time provisioner can't reference
  # locals/vars (only self.triggers), so it inlines the same two commands separately.
  kubeconfig_bootstrap = <<-EOT
    az aks get-credentials --resource-group '${local.effective_resource_group_name}' --name '${local.effective_cluster_name}' --overwrite-existing
    kubelogin convert-kubeconfig -l azurecli
  EOT
}

# -----------------------------------------------------------------------------
# Cluster access for Terraform-managed in-cluster resources
# -----------------------------------------------------------------------------
#
# The cluster has Azure RBAC for Kubernetes authorization enabled, so the
# kubelogin-based kubernetes/helm providers and the kubectl provisioners below
# only work once the deploying identity holds a Kubernetes RBAC role. Grant it
# cluster-admin and absorb the ~60s role-propagation delay. (No grant for an
# existing cluster — its access is managed wherever that cluster is managed.)
resource "azurerm_role_assignment" "deployer_aks_admin" {
  count                = var.cluster.create ? 1 : 0
  scope                = azurerm_kubernetes_cluster.main[0].id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Gated on cluster.create: the only thing this sleep waits on is the cluster-admin
# grant above, which the module only makes for clusters it creates. On the existing-
# cluster path there's no grant to propagate, so the 60s wait would be pure overhead.
# Dependents reference the whole resource in depends_on, which is valid at count 0.
resource "time_sleep" "aks_rbac_propagation" {
  count           = var.cluster.create ? 1 : 0
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.deployer_aks_admin]
}

# -----------------------------------------------------------------------------
# Cluster controllers
# -----------------------------------------------------------------------------
#
# Controller chart versions are pinned to known-good releases so applies can't
# silently upgrade a controller. There is no AWS Load Balancer Controller — AKS
# load balancing is native.

# cert-manager. It self-signs the chart's in-cluster backend TLS CA via an in-cluster
# issuer (no cloud access) — that CA secures the Gateway's re-encrypt hop to the
# collector/ClickHouse, not the public serving TLS. Whenever charts deploy (Gateway mode)
# it additionally runs the Let's Encrypt DNS-01 solver that certificates the Gateway
# listeners, so its controller ServiceAccount is annotated with the cert-manager Workload
# Identity and its pods carry the azure.workload.identity/use label.
resource "helm_release" "cert_manager" {
  count = var.helm.install_cert_manager ? 1 : 0

  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = "v1.20.2"
  namespace        = "cert-manager"
  create_namespace = true

  values = [
    yamlencode({
      crds = { enabled = true }
      # Gateway mode: annotate cert-manager's SA + label its pods for Workload Identity
      # (the Let's Encrypt DNS-01 solver). Empty maps in the default path (no-op).
      serviceAccount = {
        annotations = local.workload_identity_cert_manager_enabled ? {
          "azure.workload.identity/client-id" = azurerm_user_assigned_identity.cert_manager[0].client_id
        } : {}
      }
      podLabels = local.workload_identity_cert_manager_enabled ? {
        "azure.workload.identity/use" = "true"
      } : {}
    })
  ]

  depends_on = [time_sleep.aks_rbac_propagation]
}

# trust-manager (Gateway mode only) — mirrors the chart's in-cluster CA Secret into a
# ConfigMap so the Gateway's BackendTLSPolicy can validate the re-encrypt hop to the
# collector/ClickHouse. Its trust namespace is the AO namespace so the chart's Bundle
# can read the CA Secret there.
resource "helm_release" "trust_manager" {
  count = local.gateway_enabled ? 1 : 0

  name       = "trust-manager"
  repository = "https://charts.jetstack.io"
  chart      = "trust-manager"
  version    = "v0.23.0"
  namespace  = "cert-manager"

  values = [
    yamlencode({
      app = {
        trust = {
          namespace = local.montecarlo_namespace
        }
      }
    })
  ]

  depends_on = [helm_release.cert_manager, time_sleep.aks_rbac_propagation]
}

# External Secrets Operator — syncs ClickHouse passwords from Key Vault into
# Kubernetes Secrets. Authenticates to Key Vault via Workload Identity: the SA is
# annotated with the ESO managed-identity client ID and the controller pods carry
# the azure.workload.identity/use label.
resource "helm_release" "external_secrets" {
  count = var.helm.install_external_secrets_operator ? 1 : 0

  name             = "external-secrets"
  repository       = "https://charts.external-secrets.io"
  chart            = "external-secrets"
  version          = "2.4.1"
  namespace        = "external-secrets"
  create_namespace = true

  values = [
    yamlencode({
      serviceAccount = {
        annotations = {
          "azure.workload.identity/client-id" = azurerm_user_assigned_identity.external_secrets[0].client_id
        }
      }
      podLabels = {
        "azure.workload.identity/use" = "true"
      }
    })
  ]

  depends_on = [time_sleep.aks_rbac_propagation]
}

# external-dns — watches Services for hostname annotations and manages Azure DNS
# records. Only installed when a DNS zone is supplied (otherwise hostnames are
# managed out-of-band, e.g. via Azure LB DNS labels). Azure provider config
# (azure.json) is mounted from a secret; auth is Workload Identity.
resource "kubernetes_namespace_v1" "external_dns" {
  count = local.workload_identity_external_dns_enabled ? 1 : 0
  metadata {
    name = "external-dns"
  }
  depends_on = [time_sleep.aks_rbac_propagation]
}

resource "kubernetes_secret_v1" "external_dns_azure" {
  count = local.workload_identity_external_dns_enabled ? 1 : 0
  metadata {
    name      = "external-dns-azure-config"
    namespace = kubernetes_namespace_v1.external_dns[0].metadata[0].name
  }
  data = {
    "azure.json" = jsonencode({
      tenantId                     = data.azurerm_client_config.current.tenant_id
      subscriptionId               = data.azurerm_client_config.current.subscription_id
      resourceGroup                = local.effective_dns_zone_resource_group_name
      useWorkloadIdentityExtension = true
    })
  }
}

resource "helm_release" "external_dns" {
  count = local.workload_identity_external_dns_enabled ? 1 : 0

  name             = "external-dns"
  repository       = "https://kubernetes-sigs.github.io/external-dns/"
  chart            = "external-dns"
  version          = "1.21.1"
  namespace        = kubernetes_namespace_v1.external_dns[0].metadata[0].name
  create_namespace = false

  values = [
    yamlencode({
      provider      = { name = "azure" }
      domainFilters = [data.azurerm_dns_zone.main[0].name]
      txtOwnerId    = local.effective_cluster_name
      # Public hostnames live on the chart's HTTPRoutes, so external-dns watches the Gateway
      # API source to publish them. The chart derives the matching RBAC (gateways/httproutes
      # read) from this source list.
      sources = ["gateway-httproute"]
      serviceAccount = {
        annotations = {
          "azure.workload.identity/client-id" = azurerm_user_assigned_identity.external_dns[0].client_id
        }
      }
      podLabels = {
        "azure.workload.identity/use" = "true"
      }
      # external-dns reads Azure config from /etc/kubernetes/azure.json by default.
      extraVolumes = [{
        name = "azure-config"
        secret = {
          secretName = kubernetes_secret_v1.external_dns_azure[0].metadata[0].name
        }
      }]
      extraVolumeMounts = [{
        name      = "azure-config"
        mountPath = "/etc/kubernetes"
        readOnly  = true
      }]
    })
  ]

  depends_on = [
    time_sleep.aks_rbac_propagation,
    time_sleep.rbac_propagation,
    kubernetes_secret_v1.external_dns_azure,
  ]
}

# -----------------------------------------------------------------------------
# ESO CRDs + ClusterSecretStore (applied via kubectl)
# -----------------------------------------------------------------------------
#
# ESO's CRDs are installed by the Helm release in this same apply; the
# kubernetes/kubectl Terraform providers cache API discovery at init and can't
# see them. So the ClusterSecretStore is applied with kubectl after waiting for
# the CRDs to register. az aks get-credentials + kubelogin convert-kubeconfig
# rewrite the operator's ~/.kube/config to the cluster's AAD context; the
# interpolated names are validated to a shell-inert charset so they cannot break
# out of the single quotes. Requires `az` + `kubelogin` on the apply machine.
resource "null_resource" "wait_for_eso_crds" {
  # Only when this module installs ESO. With install_external_secrets_operator=false the
  # operator (and its CRDs / ServiceAccount) is managed out-of-band, so this bootstrap —
  # and the ClusterSecretStore below — must not run (it would shell out every apply and
  # apply a store referencing an ESO SA this module doesn't own).
  count = var.helm.install_external_secrets_operator ? 1 : 0

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      ${local.kubeconfig_bootstrap}
      kubectl wait --for=condition=Established --timeout=120s \
        crd/clustersecretstores.external-secrets.io \
        crd/externalsecrets.external-secrets.io
    EOT
  }
  depends_on = [
    helm_release.external_secrets,
    data.kubernetes_namespace_v1.external_secrets,
    time_sleep.aks_rbac_propagation,
  ]
}

# ClusterSecretStore — routes ExternalSecrets to Key Vault via the ESO managed
# identity (Workload Identity). ExternalSecrets themselves are NOT created here —
# the ao-data-platform chart manages its own ExternalSecrets and the resulting
# K8s Secrets.
#
# Reconciliation caveat: this is a one-shot kubectl apply keyed on vault_url, so it
# only re-runs when vault_url changes. If the ClusterSecretStore is edited or deleted
# out-of-band, Terraform won't detect the drift — taint the resource
# (`terraform taint null_resource.eso_cluster_secret_store`) to force re-apply.
# The destroy-time provisioner deletes the object so `terraform destroy` doesn't
# orphan it (removing the ESO chart would also cascade-delete it via its CRDs, but
# destroy ordering isn't guaranteed, so we delete it explicitly first).
resource "null_resource" "eso_cluster_secret_store" {
  # Gated alongside wait_for_eso_crds: when ESO is managed out-of-band
  # (install_external_secrets_operator=false), the operator's owner provisions the
  # ServiceAccount and the ClusterSecretStore, not this module.
  count = var.helm.install_external_secrets_operator ? 1 : 0

  triggers = {
    vault_url           = azurerm_key_vault.main.vault_uri
    resource_group_name = local.effective_resource_group_name
    cluster_name        = local.effective_cluster_name
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      ${local.kubeconfig_bootstrap}
      kubectl apply -f - <<'YAML'
      ---
      apiVersion: external-secrets.io/v1
      kind: ClusterSecretStore
      metadata:
        name: azure-keyvault
      spec:
        provider:
          azurekv:
            authType: WorkloadIdentity
            vaultUrl: "${azurerm_key_vault.main.vault_uri}"
            serviceAccountRef:
              name: external-secrets
              namespace: external-secrets
      YAML
    EOT
  }

  # Best-effort cleanup so destroy doesn't orphan the cluster-scoped object. Uses
  # self.triggers (destroy provisioners can't reference other resources or vars).
  provisioner "local-exec" {
    when        = destroy
    on_failure  = continue
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      az aks get-credentials --resource-group '${self.triggers.resource_group_name}' --name '${self.triggers.cluster_name}' --overwrite-existing
      kubelogin convert-kubeconfig -l azurecli
      kubectl delete clustersecretstore azure-keyvault --ignore-not-found
    EOT
  }

  depends_on = [null_resource.wait_for_eso_crds]
}
