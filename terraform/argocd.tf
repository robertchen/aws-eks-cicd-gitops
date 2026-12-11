# Argo CD and the GitOps bootstrap.
#
# Split of responsibilities:
#   Terraform  -> AWS resources and the cluster "platform floor": VPC, EKS, IAM,
#                 AWS Load Balancer Controller, default StorageClass, Argo CD itself,
#                 and one root Application.
#   Argo CD    -> everything that runs ON the cluster after that: kube-prometheus-stack,
#                 nginx demo, Jenkins (see clusters/eks/ and apps/ in this repo).
#
# Argo CD is served on the shared ALB under /argocd, with TLS ending at the ALB.

locals {
  platform_host = local.dns_enabled ? "${var.platform_subdomain}.${var.domain_name}" : ""
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_chart_version
  wait             = true # CRDs and the API must be ready before the root Application

  values = [yamlencode({
    global = {
      # Only used for links Argo CD generates (SSO, notifications).
      domain = local.platform_host != "" ? local.platform_host : "argocd.lab.local"
    }
    configs = {
      params = {
        "server.insecure" = true # plain HTTP inside the cluster; the ALB does TLS
        "server.rootpath" = "/argocd"
        "server.basehref" = "/argocd"
      }
    }
    # Not needed for a single-admin lab; saves two pods.
    dex           = { enabled = false }
    notifications = { enabled = false }
    server = {
      ingress = { enabled = false } # created below, so it has no host rule
    }
  })]

  depends_on = [helm_release.aws_load_balancer_controller]
}

# Argo CD UI on the shared ALB: http://<alb>/argocd (or https://platform.<domain>/argocd).
# Kept in Terraform, not git, so the UI is reachable even if the GitOps repo is broken.
# It depends on the controller, so a plain `terraform destroy` removes this Ingress
# (and its ALB rule) before the controller goes away.
resource "kubernetes_ingress_v1" "argocd" {
  metadata {
    name      = "argocd-server"
    namespace = "argocd"
    annotations = merge(
      { "alb.ingress.kubernetes.io/healthcheck-path" = "/argocd/healthz" },
      # external-dns creates platform.<domain> -> ALB from this annotation.
      local.dns_enabled ? { "external-dns.alpha.kubernetes.io/hostname" = local.platform_host } : null,
    )
  }

  spec {
    ingress_class_name = "alb"

    rule {
      http {
        path {
          path      = "/argocd"
          path_type = "Prefix"

          backend {
            service {
              name = "argocd-server"
              port {
                number = 80
              }
            }
          }
        }
      }
    }
  }

  wait_for_load_balancer = false

  depends_on = [
    helm_release.argocd,
    helm_release.aws_load_balancer_controller,
  ]
}

# The root "app of apps". It syncs var.gitops_path, where each file is a child
# Application (monitoring, nginx, jenkins, ...).
#
# The resources finalizer makes deletion cascade: deleting this Application makes
# Argo CD delete the child Applications, and each child deletes its own Kubernetes
# objects (Ingresses -> ALB rules, PVCs -> EBS volumes). scripts/destroy.sh relies
# on that to clean up AWS resources Terraform never created.
resource "helm_release" "argocd_root_app" {
  count = var.enable_gitops ? 1 : 0

  name       = "argocd-root-app"
  namespace  = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-apps"
  version    = var.argocd_apps_chart_version

  values = [yamlencode({
    applications = {
      "root-app" = {
        namespace  = "argocd"
        finalizers = ["resources-finalizer.argocd.argoproj.io"]
        project    = "default"
        source = {
          repoURL        = var.gitops_repo_url
          targetRevision = var.gitops_revision
          path           = var.gitops_path
        }
        destination = {
          server    = "https://kubernetes.default.svc"
          namespace = "argocd"
        }
        syncPolicy = {
          automated = {
            prune    = true
            selfHeal = true
          }
        }
      }
    }
  })]

  depends_on = [
    helm_release.argocd,
    kubernetes_storage_class_v1.gp3, # Jenkins' PVC needs it
  ]
}
