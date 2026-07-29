# -----------------------------------------------------------------------------
# Kubernetes namespaces
# -----------------------------------------------------------------------------
#
# The kubernetes provider is configured by the root module from this module's
# cluster outputs; resources here are deferred until the cluster exists. They
# also wait on the deployer's AKS RBAC grant (helm.tf) so the kubelogin-based
# provider can actually authorize against the azure_rbac-enabled cluster.

resource "kubernetes_namespace_v1" "montecarlo" {
  metadata {
    name = local.montecarlo_namespace
  }
  depends_on = [time_sleep.aks_rbac_propagation]
}

# Verify the cert-manager namespace exists when it is pre-installed
# (install_cert_manager = false).
data "kubernetes_namespace_v1" "cert_manager" {
  count = var.helm.install_cert_manager ? 0 : 1
  metadata {
    name = "cert-manager"
  }
  depends_on = [time_sleep.aks_rbac_propagation]
}

# Verify the external-secrets namespace exists when ESO is pre-installed
# (install_external_secrets_operator = false).
data "kubernetes_namespace_v1" "external_secrets" {
  count = var.helm.install_external_secrets_operator ? 0 : 1
  metadata {
    name = "external-secrets"
  }
  depends_on = [time_sleep.aks_rbac_propagation]
}
