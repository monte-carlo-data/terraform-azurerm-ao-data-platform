# -----------------------------------------------------------------------------
# Dedicated ClickHouse StorageClass — Azure Disk Premium SSD v2 (PremiumV2_LRS)
# -----------------------------------------------------------------------------
#
# Hardened for stateful ClickHouse data:
#   - reclaim_policy = Retain     — deleting the PVC leaves the managed disk
#     intact, so data survives an accidental claim deletion.
#   - WaitForFirstConsumer        — the disk is provisioned in the same zone as
#     the pod that mounts it, keeping it co-located with the zone-pinned
#     dedicated ClickHouse node pool (managed disks are zone-locked).
#   - PremiumV2_LRS, cachingMode=None (PremiumV2 disks don't support host caching);
#     IOPS/throughput are tunable via var.storage_class_clickhouse_premiumv2 (default the
#     free 3000 IOPS / 125 MB/s baseline). PremiumV2 availability varies by region/zone —
#     verify support in the target region.
#
# AKS already ships general-purpose classes (managed-csi / default), so the
# module creates only this dedicated one. ClickHouse requests it via
# var.clickhouse_storage_class (default "clickhouse-premium-v2").
#
# IMMUTABILITY: a live StatefulSet's volumeClaimTemplates.storageClassName cannot
# change — switching an existing ClickHouse StatefulSet to a different class is
# rejected by the Kubernetes API and fails the Helm upgrade. An existing
# deployment must keep the class it was first created with (set
# var.clickhouse_storage_class accordingly). See the variable docs / README.
#
# The kubernetes provider is configured by the root module from this module's
# cluster outputs, so this resource is automatically deferred until the cluster
# exists (single-pass apply) — no explicit depends_on required.

resource "kubernetes_storage_class_v1" "clickhouse_premium_v2" {
  metadata {
    name = "clickhouse-premium-v2"
  }
  storage_provisioner    = "disk.csi.azure.com"
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    skuName           = "PremiumV2_LRS"
    cachingMode       = "None"
    DiskIOPSReadWrite = tostring(var.storage_class_clickhouse_premiumv2.iops)
    DiskMBpsReadWrite = tostring(var.storage_class_clickhouse_premiumv2.throughput)
  }

  # Wait for the deployer's AKS RBAC grant to propagate before the kubelogin-based
  # provider creates in-cluster resources (azure_rbac-enabled cluster).
  depends_on = [time_sleep.aks_rbac_propagation]
}
