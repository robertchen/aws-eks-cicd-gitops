# AWS Load Balancer Controller: turns Kubernetes Ingress objects into ALBs.
# No Envoy or NGINX ingress controller is needed.

# IAM role with the controller's policy, bound to its service account
# through EKS Pod Identity (no OIDC trust policy to manage).
module "lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name = "${var.cluster_name}-aws-lbc"

  attach_aws_lb_controller_policy = true

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

locals {
  # Settings every Ingress of class "alb" inherits through IngressClassParams.
  # Because they live here, the manifests in git carry no cluster-specific values
  # (no IP ranges, no certificate ARN): they only say `ingressClassName: alb`.
  alb_class_params = merge(
    {
      group        = { name = var.alb_group_name } # one shared ALB for the cluster
      scheme       = "internet-facing"
      targetType   = "ip" # ALB sends traffic straight to pod IPs
      inboundCIDRs = var.alb_inbound_cidrs
    },
    # With a certificate the controller defaults the listener to HTTPS:443.
    local.dns_enabled ? {
      certificateArn = [aws_acm_certificate_validation.apps[0].certificate_arn]
      sslPolicy      = "ELBSecurityPolicy-TLS13-1-2-2021-06"
    } : null,
  )
}

resource "helm_release" "aws_load_balancer_controller" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.lb_controller_chart_version

  values = [yamlencode({
    clusterName  = module.eks.cluster_name
    region       = var.region
    vpcId        = module.vpc.vpc_id
    replicaCount = 1 # lab size; use 2 for production
    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller"
    }
    # Only mutates Services of type LoadBalancer. Off, so a slow controller start
    # can never block other Helm releases from creating Services.
    enableServiceMutatorWebhook = false

    createIngressClassResource = true
    ingressClass               = "alb"
    ingressClassParams = {
      create = true
      name   = "alb"
      spec   = local.alb_class_params
    }
  })]

  lifecycle {
    precondition {
      condition     = length(var.alb_inbound_cidrs) > 0
      error_message = "Set alb_inbound_cidrs to your own IP, e.g. [\"203.0.113.7/32\"]. scripts/up.sh does this automatically. Prometheus and Alertmanager have no login, so the ALB must not be open to the whole internet."
    }
  }

  # Nodes and the Pod Identity association must exist before the controller starts.
  depends_on = [
    module.eks,
    module.lb_controller_pod_identity,
  ]
}
