# Default StorageClass: encrypted gp3 through the EBS CSI driver.
# EKS no longer marks its old gp2 class as default, so without this a PVC
# without storageClassName would stay Pending.
#
# Every volume made from this class is tagged eks-cluster=<cluster_name>.
# scripts/destroy.sh uses that tag to find volumes this cluster left behind,
# without touching volumes that belong to anything else in the account.
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }

  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer" # volume is made in the pod's AZ
  allow_volume_expansion = true

  parameters = {
    type                 = "gp3"
    encrypted            = "true"
    "tagSpecification_1" = "eks-cluster=${var.cluster_name}"
  }

  depends_on = [module.eks]
}
